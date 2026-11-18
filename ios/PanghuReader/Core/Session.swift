import Foundation
import Combine

/// 登录态与全局连接信息。token 进 Keychain，其余进 UserDefaults。
@MainActor
final class Session: ObservableObject {
    static let defaultInstance = "https://phyd.179613.xyz:16666"

    @Published var instance: String {
        didSet { UserDefaults.standard.set(instance, forKey: "instance") }
    }
    @Published var token: String {
        didSet { Keychain.save(token, for: "token") }
    }
    @Published var username: String {
        didSet { UserDefaults.standard.set(username, forKey: "username") }
    }
    @Published var signedIn: Bool {
        didSet { UserDefaults.standard.set(signedIn, forKey: "signedIn") }
    }
    @Published var authEnabled: Bool?

    init() {
        let storedInstance = UserDefaults.standard.string(forKey: "instance") ?? ""
        instance = storedInstance.isEmpty ? Session.defaultInstance : storedInstance
        token = Keychain.read("token") ?? ""
        username = UserDefaults.standard.string(forKey: "username") ?? ""
        signedIn = UserDefaults.standard.bool(forKey: "signedIn")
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
        guard let baseURL else { return nil }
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

    func signOut() {
        token = ""
        username = ""
        signedIn = false
        authEnabled = nil
    }

    /// 登录：先探测实例是否开启账号体系；单用户实例直接进入。
    func authenticate(instance rawInstance: String, username name: String, password: String) async throws {
        var text = rawInstance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.host != nil else {
            throw APIError(message: "实例地址不合法，例如 https://phyd.179613.xyz:16666")
        }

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
