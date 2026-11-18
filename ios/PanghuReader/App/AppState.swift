import Foundation
import Combine

/// 外壳的全局状态：实例地址、会话 token、当前账号。
/// 只做轻量持久化（地址/账号进 UserDefaults，token 进 Keychain）。
final class AppState: ObservableObject {
    static let defaultInstance = "https://phyd.179613.xyz:16666"

    @Published var instanceURL: String {
        didSet { UserDefaults.standard.set(instanceURL, forKey: "instanceURL") }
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
    @Published var settingsPresented = false
    @Published var webError: String?
    @Published var reloadID = UUID()

    init() {
        let storedURL = UserDefaults.standard.string(forKey: "instanceURL") ?? ""
        instanceURL = storedURL.isEmpty ? AppState.defaultInstance : storedURL
        token = Keychain.read("token") ?? ""
        username = UserDefaults.standard.string(forKey: "username") ?? ""
        signedIn = UserDefaults.standard.bool(forKey: "signedIn")
    }

    var isLoggedIn: Bool { signedIn }

    var baseURL: URL? { BackendClient.normalizeBase(instanceURL) }

    func signIn(instance: String, username name: String, token value: String) {
        instanceURL = instance
        username = name
        token = value
        signedIn = true
        webError = nil
        reloadID = UUID()
    }

    func logout() {
        token = ""
        username = ""
        signedIn = false
        webError = nil
        reloadID = UUID()
    }

    func reload() {
        webError = nil
        reloadID = UUID()
    }
}
