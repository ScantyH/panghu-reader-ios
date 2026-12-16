import Foundation
import Combine

extension Notification.Name {
    /// 自动重登成功（已换新 token、保持 signedIn）后广播，
    /// 供上层刷新书架/重拉刚才因 NEED_LOGIN 失败的数据。
    static let panghuDidRelogin = Notification.Name("panghu.didRelogin")
}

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
            // 同步到 APIClient 共享存储：所有会话客户端（含阅读页长驻
            // provider 冻住的旧实例）下一次请求现取的就是这个最新值，
            // 自动重登换 token 后不用重建任何客户端。
            APIClient.updateSharedToken(token)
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
        // init 内赋值不触发 didSet，手动把恢复出的 token 同步到共享存储。
        APIClient.updateSharedToken(token)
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
        // 会话客户端：每次请求现取共享最新 token，构造时传的 token
        // 只是占位，实例被长驻持有也不会冻住旧 token。
        return APIClient(baseURL: baseURL, token: token, useSharedToken: true)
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
        // token didSet 已同步共享存储，这里再显式同步一次，
        // 保证 signIn 返回时所有会话客户端看到的都是新 token。
        APIClient.updateSharedToken(token)
        signedIn = true
        // 登录后把书源+密钥同步到本地，后续全本地直连。
        if let client {
            Task { await BackendSourceSync.shared.sync(client: client) }
        }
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
        // 回读校验：写完立刻读回比对，确认自动重登将来能取到这份凭据；
        // 只记成败与哪一步不一致，绝不记账号密码原文。
        let saved = Keychain.readAll()
        let readBackMatches = saved["savedUsername"] == username && saved["password"] == password
        let verified = usernameSaved && passwordSaved && readBackMatches
        Diagnostics.shared.record(
            "AUTH",
            verified
                ? "凭据已写入 Keychain 并回读校验通过"
                : "凭据写入校验失败（用户名保存=\(usernameSaved) 密码保存=\(passwordSaved) 回读一致=\(readBackMatches)）"
        )
        return verified
    }

    func signOut() {
        Diagnostics.shared.record("AUTH", "signOut：清登录态（记住密码时保留凭据供回填）")
        token = ""
        // 同 signIn：显式清共享 token，等重登的请求据此立刻放弃等待。
        APIClient.updateSharedToken("")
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

        // 探测/登录客户端固定空 token、绝不读共享 token：
        // 登录请求不能带旧会话 token，失败也不触发自动重登递归。
        let probe = APIClient(baseURL: url, token: "", useSharedToken: false)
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
        // 凭据写入挪进登录成功路径：手动登录与自动重登都走这里，
        // 不再依赖登录页记得调 persistCredentials（重复写无妨）。
        // 记住密码且密码非空才写；写入失败只记日志（persist 内已记），
        // 不推翻已成功的登录。
        if rememberPassword, !password.isEmpty {
            _ = persistCredentials(password: password)
        }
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
                // 启动/回前台顺带同步书源+密钥到本地（内部节流）。
                await BackendSourceSync.shared.sync(client: client)
            }
        }
        userInfoInFlight = task
        await task.value
    }

    // MARK: - 会话失效（禁止静默自动重登）

    /// 处理 NEED_LOGIN 广播（主人定案）：不静默自动重登，
    /// 直接 signOut 回登录页，记住的账号密码只预填，
    /// 用户手动点登录。每条分支都记 AUTH 日志
    /// （只记原因，不记账号密码/token 原文），方便真机排查。
    /// - Parameter tokenHash: 广播时失效 token 的哈希（APIClient.tokenHash），
    ///   与当前 token 哈希不符说明是迟到的旧通知（已换过 token），直接忽略；
    ///   nil 为旧广播兼容，按当前 token 处理。
    func handleNeedsLogin(tokenHash: String?) {
        let currentHash = APIClient.tokenHash(token)
        if let tokenHash, tokenHash != currentHash {
            Diagnostics.shared.record("AUTH", "忽略迟到的 NEED_LOGIN（失效 token 已被换掉）")
            return
        }
        // 本地模式/未登录收到失效通知与后端会话无关，直接忽略不踢出。
        guard signedIn, !localMode else {
            Diagnostics.shared.record("AUTH", "未登录或本地模式收到 NEED_LOGIN，忽略")
            return
        }
        // 主人定案：后端重启/更新/设备重启后 token 失效，
        // 必须掉登录手动重登，禁止静默自动重登；记住密码
        // 只在登录页预填（signOut 保留 Keychain 凭据）。
        // noteReloginFailure 必须先于 signOut，在途请求
        // 立刻放弃等待抛 NEED_LOGIN，不白等。
        Diagnostics.shared.record("AUTH", "会话失效，掉登录手动重登（不自动重登）")
        APIClient.noteReloginFailure()
        signOut()
    }

    func signOutRemotely() async {
        await client?.logout()
        signOut()
    }
}
