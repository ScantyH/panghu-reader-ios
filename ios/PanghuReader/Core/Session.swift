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

        // PF-42：启动只读一次 Keychain（readAll 一次 IPC），token/安装标识/
        // 旧凭据都在这次读到的字典里查；清掉残留后字典同步清空，不复活旧 token。
        var keychainValues = Keychain.readAll()

        // UserDefaults 被清除（重装/清数据）时，Keychain 仍可能保留旧 token 和密码。
        // 没有本次安装标识就一律当作旧安装的残留清掉。
        if let existing = defaults.string(forKey: Self.installIDKey), !existing.isEmpty {
            installID = existing
            if let owner = keychainValues[Self.keychainOwnerKey], owner != existing {
                Self.purgeKeychainCredentials()
                keychainValues.removeAll()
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
            keychainValues.removeAll()
            let fresh = UUID().uuidString
            installID = fresh
            defaults.set(fresh, forKey: Self.installIDKey)
        }

        // 旧版本把账号密码明文存在 UserDefaults：Keychain 缺失时迁入 Keychain，
        // 迁完删掉 UserDefaults 旧值；全新安装时两边都是空的，不会误迁。
        Self.migrateLegacyCredential(keychainKey: "password", defaultsKey: "savedPassword", from: defaults, keychainValues: keychainValues)
        Self.migrateLegacyCredential(keychainKey: "savedUsername", defaultsKey: "savedUsername", from: defaults, keychainValues: keychainValues)

        instance = storedInstance
        keepSignedIn = keep
        rememberPassword = remember
        localMode = local
        token = keep ? (keychainValues["token"] ?? "") : ""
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

    /// 旧版本把账号密码明文存在 UserDefaults；Keychain 缺失时迁入，迁完删旧值。
    /// Keychain 已有值时直接删旧值；迁入失败则保留旧值，下次启动再试。
    /// PF-42：值从启动时一次读全的字典里查，不再单独发一次 IPC。
    private static func migrateLegacyCredential(keychainKey: String, defaultsKey: String, from defaults: UserDefaults, keychainValues: [String: String]) {
        if keychainValues[keychainKey] != nil {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        guard let legacy = defaults.string(forKey: defaultsKey), !legacy.isEmpty else {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        if Keychain.save(legacy, for: keychainKey) {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    var baseURL: URL? {
        APIClient.normalizeBase(instance)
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

    /// 记住的账号密码只写 Keychain，不再写 UserDefaults 明文。
    /// 返回 Keychain 保存是否成功；rememberPassword 关掉时只清理并返回 true。
    @discardableResult
    func persistCredentials(password: String) -> Bool {
        guard rememberPassword else {
            Keychain.delete("password")
            Keychain.delete("savedUsername")
            UserDefaults.standard.removeObject(forKey: "savedPassword")
            UserDefaults.standard.removeObject(forKey: "savedUsername")
            return true
        }
        tagKeychain()
        let usernameSaved = Keychain.save(username, for: "savedUsername")
        let passwordSaved = Keychain.save(password, for: "password")
        return usernameSaved && passwordSaved
    }

    func signOut() {
        token = ""
        username = ""
        signedIn = false
        authEnabled = nil
        localMode = false
        // 只清登录态；勾了“记住账号密码”时保留凭据，后端重启后登录页直接回填。
        Keychain.delete("token")
    }

    /// 登录：先探测实例是否开启账号体系；单用户实例直接进入。
    func authenticate(instance rawInstance: String, username name: String, password: String) async throws {
        guard let url = APIClient.normalizeBase(rawInstance) else {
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

    /// PF-42：userInfo 节流——成功后 5 分钟内不再重复请求（回前台、启动
    /// .task 都会调这里）；进行中的请求直接复用，不重复发。失败不记时间，
    /// 下次回前台可重试；token 服务端吊销仍由书架请求的 NEED_LOGIN 发现，
    /// 与原来一致。
    private var lastUserInfoSuccessAt: Date?
    private var userInfoInFlight: Task<Void, Never>?

    func refreshUserInfo() async {
        guard let client else { return }
        if userInfoInFlight != nil { return }
        if let last = lastUserInfoSuccessAt, Date().timeIntervalSince(last) < 300 { return }
        let task = Task {
            defer { userInfoInFlight = nil }
            if let info = try? await client.userInfo() {
                if !info.username.isEmpty { username = info.username }
                authEnabled = info.authEnabled
                lastUserInfoSuccessAt = Date()
            }
        }
        userInfoInFlight = task
        await task.value
    }

    func signOutRemotely() async {
        await client?.logout()
        signOut()
    }
}
