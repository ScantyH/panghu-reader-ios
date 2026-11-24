import Foundation
import Combine

/// 登录态与全局连接信息。token 进 Keychain，其余进 UserDefaults。
/// 无后端时 `localMode` 为真，`client` 返回 nil，界面走本地书库。
@MainActor
final class Session: ObservableObject {
    /// 不内置任何人的后端地址：首次安装只显示模板，由用户自己填写。
    static let defaultInstance = ""
    static let instancePlaceholder = "服务器地址"
    private static let installIDKey = "install.id"
    private static let keychainOwnerKey = "credential.install"

    /// 本次安装的随机标识。iOS 删除 App 不会清 Keychain，用它判断 Keychain 里的
    /// token/密码是不是本次安装写入的，避免重装后开屏带出上一次的账号密码。
    private let installID: String

    @Published var instance: String {
        didSet { UserDefaults.standard.set(instance, forKey: "instance") }
    }
    @Published var token: String {
        didSet {
            if keepSignedIn, !token.isEmpty {
                tagKeychain()
                Keychain.save(token, for: "token")
            } else {
                Keychain.delete("token")
            }
        }
    }
    @Published var username: String {
        didSet { UserDefaults.standard.set(username, forKey: "username") }
    }
    @Published var signedIn: Bool {
        didSet { UserDefaults.standard.set(keepSignedIn ? signedIn : false, forKey: "signedIn") }
    }
    @Published var keepSignedIn: Bool {
        didSet {
            UserDefaults.standard.set(keepSignedIn, forKey: "keepSignedIn")
            UserDefaults.standard.set(keepSignedIn ? signedIn : false, forKey: "signedIn")
            if !keepSignedIn { Keychain.delete("token") }
        }
    }
    @Published var rememberPassword: Bool {
        didSet {
            UserDefaults.standard.set(rememberPassword, forKey: "rememberPassword")
            if !rememberPassword {
                Keychain.delete("password")
                Keychain.delete("savedUsername")
                UserDefaults.standard.removeObject(forKey: "savedPassword")
                UserDefaults.standard.removeObject(forKey: "savedUsername")
            }
        }
    }
    @Published var localMode: Bool {
        didSet { UserDefaults.standard.set(localMode, forKey: "localMode") }
    }
    @Published var authEnabled: Bool?

    init() {
        let defaults = UserDefaults.standard
        let storedInstance = defaults.string(forKey: "instance") ?? ""
        let keep = defaults.object(forKey: "keepSignedIn") as? Bool ?? true
        let remember = defaults.object(forKey: "rememberPassword") as? Bool ?? true
        let local = defaults.bool(forKey: "localMode")

        // UserDefaults 被清除（重装/清数据）时，Keychain 仍可能保留旧 token 和密码。
        // 没有本次安装标识就一律当作旧安装的残留清掉。
        if let existing = defaults.string(forKey: Self.installIDKey), !existing.isEmpty {
            installID = existing
            if let owner = Keychain.read(Self.keychainOwnerKey), owner != existing {
                Self.purgeKeychainCredentials()
            }
        } else if defaults.string(forKey: "instance") != nil
                    || defaults.string(forKey: "username") != nil
                    || defaults.object(forKey: "signedIn") != nil {
            // 从旧版本升级：本机已有数据，只是还没有安装标识，接管旧 Keychain。
            let adopted = UUID().uuidString
            installID = adopted
            defaults.set(adopted, forKey: Self.installIDKey)
            Keychain.save(adopted, for: Self.keychainOwnerKey)
        } else {
            // 全新安装/数据被清除：旧 Keychain 是上一次安装的残留，一律清掉。
            Self.purgeKeychainCredentials()
            let fresh = UUID().uuidString
            installID = fresh
            defaults.set(fresh, forKey: Self.installIDKey)
        }

        instance = storedInstance
        keepSignedIn = keep
        rememberPassword = remember
        localMode = local
        token = keep ? (Keychain.read("token") ?? "") : ""
        username = defaults.string(forKey: "username") ?? ""
        signedIn = keep && defaults.bool(forKey: "signedIn")
        if local {
            signedIn = true
            username = "本地用户"
        }
    }

    private func tagKeychain() {
        Keychain.save(installID, for: Self.keychainOwnerKey)
    }

    private static func purgeKeychainCredentials() {
        Keychain.delete("token")
        Keychain.delete("password")
        Keychain.delete("savedUsername")
        Keychain.delete(keychainOwnerKey)
    }

    var baseURL: URL? {
        var text = instance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }

    var client: APIClient? {
        guard !localMode, let baseURL else { return nil }
        return APIClient(baseURL: baseURL, token: token)
    }

    /// 实例地址规范化后写回，返回是否合法。
    @discardableResult
    func normalizeInstance() -> Bool {
        guard let url = baseURL else { return false }
        instance = url.absoluteString
        return true
    }

    func signIn(instance rawInstance: String, username name: String, token value: String) {
        instance = rawInstance
        username = name
        token = value
        signedIn = true
    }

    /// 进入无后端模式：本地书库 + 本地导入的书源/订阅。
    func enterLocalMode() {
        localMode = true
        token = ""
        username = "本地用户"
        signedIn = true
        authEnabled = nil
    }

    func exitLocalMode() {
        localMode = false
        token = ""
        username = ""
        signedIn = false
        authEnabled = nil
    }

    func persistCredentials(password: String) {
        guard rememberPassword else {
            Keychain.delete("password")
            Keychain.delete("savedUsername")
            UserDefaults.standard.removeObject(forKey: "savedPassword")
            UserDefaults.standard.removeObject(forKey: "savedUsername")
            return
        }
        // 账号密码保存在本机 UserDefaults：覆盖安装/重签后仍在，删除 App 后随容器一起清掉。
        // 这样既不会把凭据打进 IPA，也不会像 Keychain 那样在卸载重装后被带回来。
        UserDefaults.standard.set(username, forKey: "savedUsername")
        UserDefaults.standard.set(password, forKey: "savedPassword")
        tagKeychain()
        Keychain.save(username, for: "savedUsername")
        Keychain.save(password, for: "password")
    }

    func signOut() {
        token = ""
        username = ""
        signedIn = false
        authEnabled = nil
        localMode = false
        UserDefaults.standard.removeObject(forKey: "savedPassword")
        UserDefaults.standard.removeObject(forKey: "savedUsername")
        Self.purgeKeychainCredentials()
    }

    /// 登录：先探测实例是否开启账号体系；单用户实例直接进入。
    func authenticate(instance rawInstance: String, username name: String, password: String) async throws {
        var text = rawInstance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.host != nil else {
            throw APIError(message: "实例地址不合法，请填写完整的服务器地址")
        }
        localMode = false

        let probe = APIClient(baseURL: url, token: "")
        let mode = try await probe.authMode()
        authEnabled = mode.enabled

        if !mode.enabled {
            signIn(instance: url.absoluteString, username: name.isEmpty ? "本地用户" : name, token: "")
            return
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !password.isEmpty else {
            throw APIError(message: "请填写账号和密码")
        }
        let payload = try await probe.login(username: trimmedName, password: password)
        signIn(instance: url.absoluteString, username: payload.username, token: payload.token)
    }

    func refreshUserInfo() async {
        guard let client else { return }
        if let info = try? await client.userInfo() {
            if !info.username.isEmpty { username = info.username }
            authEnabled = info.authEnabled
        }
    }

    func signOutRemotely() async {
        await client?.logout()
        signOut()
    }
}
