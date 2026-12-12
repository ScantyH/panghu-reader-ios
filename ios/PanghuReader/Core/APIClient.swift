import CryptoKit
import Foundation

/// /reader3 契约的薄客户端：所有响应都是 {isSuccess,errorMsg,data}。
struct APIClient {
    let baseURL: URL
    let token: String

    /// 只用 token 鉴权，禁用 cookie：服务端 auth 优先读 cookie，
    /// 一旦别的请求（例如注册新用户）写了会话 cookie，会把当前登录态顶掉。
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 40
        configuration.timeoutIntervalForResource = 180
        // PF-23：并发上限，避免并行化后的调用方无节制地挤占连接；
        // waitsForConnectivity 让短暂断网时等网络恢复而不是立刻报错。
        // 注意：这里改的是 APIClient 自建的 session，不是 URLSession.shared。
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration)
    }()

    /// 长耗时接口专用（checkSourceKeys 在服务端同步逐个测密钥，
    /// 单源最长 12 秒，源多时远超 40 秒默认超时；只给这类接口用）。
    private static let longSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 900
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration)
    }()

    /// PF-23：幂等读请求的 in-flight 去重表。key = 方法 + URL + body 哈希 + token
    /// 哈希（同一设备换账号登录后不能串用旧账号的在途结果）。
    /// 只去重幂等读请求；写请求永不进表。NSLock 保证“查表-建任务”原子完成。
    ///
    /// 孤岛口径（抢占）：共享任务按等待者引用计数。某个等待者被取消
    /// （如预加载被当前章抢占）只摘自己；最后一个等待者取消才 cancel
    /// 共享 Task，真把已发出的请求停掉。还有别的等待者（当前章也在等
    /// 同一请求）时绝不误杀。任务完成先标记 finished，后来者发新请求，
    /// 不加入已完成任务拿旧结果；旧等待者靠 entryID 校验不误摘新登记。
    private final class InflightBox: @unchecked Sendable {
        private final class Entry {
            let id = UUID()
            var task: Task<(Data, Int), Error>?
            var waiters: Set<UUID> = []
            var finished = false
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        /// 加入同 key 在途任务或新建。返回任务与本等待者凭证
        /// （entryID+waiterID），取消/收尾时凭凭证摘自己。
        func acquire(key: String,
                     operation: @escaping @Sendable () async throws -> (Data, Int))
            -> (task: Task<(Data, Int), Error>, entryID: UUID, waiterID: UUID)
        {
            lock.lock()
            defer { lock.unlock() }
            if let existing = entries[key], !existing.finished, let task = existing.task {
                let waiterID = UUID()
                existing.waiters.insert(waiterID)
                return (task, existing.id, waiterID)
            }
            let entry = Entry()
            let waiterID = UUID()
            entry.waiters.insert(waiterID)
            entries[key] = entry
            let entryID = entry.id
            // 完成标记由共享任务自己打（返回/抛错前），不依赖某个
            // 等待者收尾：创建者先取消时后来者也不会加入旧任务。
            let task = Task<(Data, Int), Error> { [weak self] in
                do {
                    let result = try await operation()
                    self?.markFinished(key: key, entryID: entryID)
                    return result
                } catch {
                    self?.markFinished(key: key, entryID: entryID)
                    throw error
                }
            }
            entry.task = task
            return (task, entryID, waiterID)
        }

        private func markFinished(key: String, entryID: UUID) {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key], entry.id == entryID else { return }
            entry.finished = true
            if entry.waiters.isEmpty { entries[key] = nil }
        }

        /// 等待者取消：只摘自己；摘完再无等待者且任务未完成时
        /// cancel 共享 Task 并摘登记，后来者发新请求。
        func cancelWaiter(key: String, entryID: UUID, waiterID: UUID) {
            lock.lock()
            guard let entry = entries[key], entry.id == entryID else {
                lock.unlock()
                return
            }
            entry.waiters.remove(waiterID)
            var taskToCancel: Task<(Data, Int), Error>?
            if entry.waiters.isEmpty {
                entries[key] = nil
                if !entry.finished { taskToCancel = entry.task }
            }
            lock.unlock()
            // cancel 放锁外：取消回调可能同步触达等待者收尾再进本表。
            taskToCancel?.cancel()
        }

        /// 等待者拿到结果/错误后摘自己（与 cancelWaiter 幂等互斥）。
        func releaseWaiter(key: String, entryID: UUID, waiterID: UUID) {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key], entry.id == entryID else { return }
            entry.waiters.remove(waiterID)
            if entry.waiters.isEmpty { entries[key] = nil }
        }
    }

    private static let inflight = InflightBox()

    /// PF-25：加书签去重用的书签列表内存缓存（见 saveBookmark）。
    /// 只存“bookUrl#chapterIndex”集合，不存整条书签；5 分钟 TTL。
    private actor BookmarkIndexCache {
        private var keys: Set<String>?
        private var fetchedAt: Date?

        func lookup(bookUrl: String, chapterIndex: Int) async -> Bool? {
            guard let keys, let fetchedAt,
                  Date().timeIntervalSince(fetchedAt) < 300 else { return nil }
            return keys.contains("\(bookUrl)#\(chapterIndex)")
        }

        func store(_ bookmarks: [Bookmark]) {
            keys = Set(bookmarks.map { "\($0.bookUrl)#\($0.chapterIndex)" })
            fetchedAt = Date()
        }

        func insert(bookUrl: String, chapterIndex: Int) {
            keys?.insert("\(bookUrl)#\(chapterIndex)")
        }

        func invalidate() {
            keys = nil
            fetchedAt = nil
        }
    }

    private static let bookmarkCache = BookmarkIndexCache()

    init(baseURL: URL, token: String) {
        self.baseURL = baseURL
        self.token = token
    }

    /// token 的稳定哈希（SHA256 十六进制）：NEED_LOGIN 广播只带哈希不带
    /// token 本身，Session 用同一函数比对当前 token，迟到的旧 token
    /// 通知据此忽略。APIClient 与 Session 必须共用这一份实现。
    static func tokenHash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 广播 NEED_LOGIN，userInfo 带本请求所用 token 的哈希，
    /// 供 Session 判断是不是当前 token 失效（还是迟到的旧通知）。
    private func postNeedsLogin() {
        NotificationCenter.default.post(
            name: .panghuNeedsLogin,
            object: nil,
            userInfo: ["tokenHash": Self.tokenHash(token)]
        )
    }

    /// 下载类接口没有信封解码：单独判断响应体是不是 NEED_LOGIN 信封。
    private static func isNeedLoginEnvelope(_ data: Data) -> Bool {
        // NEED_LOGIN 信封很小；大文件是正常导出内容，不整包解析。
        guard data.count <= 8192,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let success = object["isSuccess"] as? Bool, !success else { return false }
        return object["errorMsg"] as? String == "NEED_LOGIN"
    }

    // MARK: - 地址规范化（唯一实现）

    /// 后端地址的唯一规范化入口：允许用户只填域名或带端口，自动补 https、
    /// 去掉尾部斜杠；只接受 http/https 且带 host 的地址。
    /// http 仍被接受（自建后端可能用局域网 http 地址），带凭据的登录请求
    /// 在登录页另有明文风险提示（见 LoginView），不在此一刀切。
    /// Session.baseURL、Session.authenticate 都直接调用这里，不再各写一份。
    static func normalizeBase(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    // MARK: - 基础请求

    private func makeRequest(
        path: String,
        method: String,
        query: [String: String],
        body: Any?,
        timeout: TimeInterval? = nil
    ) throws -> URLRequest {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        ) else {
            throw APIError(message: "地址不合法")
        }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw APIError(message: "地址不合法") }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout ?? 40
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "x-auth-token")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    /// 信封解析（perform 与流式上传共用）：isSuccess=false 时按 errorMsg
    /// 抛错，NEED_LOGIN 照常发通知。
    private func decodeEnvelope<T: Decodable>(data: Data, response: URLResponse) throws -> T {
        guard let http = response as? HTTPURLResponse else {
            throw APIError(message: "没有收到 HTTP 响应")
        }
        if let envelope = try? JSONDecoder().decode(APIEnvelope<T>.self, from: data) {
            if envelope.isSuccess == false {
                if envelope.errorMsg == "NEED_LOGIN" {
                    postNeedsLogin()
                }
                throw APIError(message: envelope.errorMsg ?? "请求失败", statusCode: http.statusCode)
            }
            guard let value = envelope.data else {
                throw APIError(message: "服务端返回空数据（HTTP \(http.statusCode)）", statusCode: http.statusCode)
            }
            return value
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        throw APIError(message: "响应格式不对（HTTP \(http.statusCode)）\(text.prefix(80))", statusCode: http.statusCode)
    }

    /// PF-23：幂等读请求（GET 与标记为 idempotent 的 POST）走去重 + 重试；
    /// 写请求（idempotent == false）只发一次，永不重试、永不去重。
    /// 注：这里内联了一份信封解析（与上面的 decodeEnvelope 同义，取的是
    /// performData 返回的 statusCode 而非 URLResponse）；decodeEnvelope
    /// 仍由流式上传路径共用，合并时保留两份以避免改动重试/去重核心。
    private func perform<T: Decodable>(_ request: URLRequest, idempotent: Bool = false, attempts: Int = 3) async throws -> T {
        do {
            let (data, statusCode) = try await performData(request, idempotent: idempotent, attempts: attempts)
            if let envelope = try? JSONDecoder().decode(APIEnvelope<T>.self, from: data) {
                if envelope.isSuccess == false {
                    if envelope.errorMsg == "NEED_LOGIN" {
                        postNeedsLogin()
                    }
                    throw APIError(message: envelope.errorMsg ?? "请求失败", statusCode: statusCode)
                }
                guard let value = envelope.data else {
                    throw APIError(message: "服务端返回空数据（HTTP \(statusCode)）", statusCode: statusCode)
                }
                return value
            }
            let text = String(data: data, encoding: .utf8) ?? ""
            throw APIError(message: "响应格式不对（HTTP \(statusCode)）\(text.prefix(80))", statusCode: statusCode)
        } catch let error as APIError {
            logFailure(request, error.message)
            throw error
        } catch let error as DecodingError {
            logFailure(request, "解析失败：\(error.localizedDescription)")
            throw APIError(message: "解析失败：\(error.localizedDescription)")
        } catch {
            logFailure(request, error.localizedDescription)
            throw APIError(message: error.localizedDescription)
        }
    }

    /// PF-23：去重后的原始数据获取。幂等读请求共享同一在途 Task；
    /// 等待者取消只摘自己（引用计数），最后一个等待者取消才 cancel
    /// 共享任务——预加载被当前章抢占时已发出的请求真停，当前章还在
    /// 等同一请求时不误杀（孤岛抢占口径）。
    private func performData(_ request: URLRequest, idempotent: Bool, attempts: Int = 3) async throws -> (Data, Int) {
        guard idempotent, let key = dedupKey(for: request) else {
            return try await fetchDataWithRetry(request, attempts: 1)
        }
        // 1.9.171：交付路径单次尝试不重试叠加（段评/热评/面板传 1），
        // 外层已有双路竞速+退避补拉，API 层再乘 3 次是分钟级来源。
        let (task, entryID, waiterID) = APIClient.inflight.acquire(key: key) {
            try await self.fetchDataWithRetry(request, attempts: attempts)
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                APIClient.inflight.cancelWaiter(
                    key: key, entryID: entryID, waiterID: waiterID)
            }
            APIClient.inflight.releaseWaiter(
                key: key, entryID: entryID, waiterID: waiterID)
            return result
        } catch {
            APIClient.inflight.releaseWaiter(
                key: key, entryID: entryID, waiterID: waiterID)
            throw error
        }
    }

    private func dedupKey(for request: URLRequest) -> String? {
        guard let url = request.url?.absoluteString else { return nil }
        let method = request.httpMethod ?? "GET"
        let bodyHash: String
        if let body = request.httpBody {
            bodyHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        } else {
            bodyHash = "-"
        }
        let tokenHash = Self.tokenHash(token)
        return "\(method) \(url) \(bodyHash) \(tokenHash)"
    }

    /// PF-23：只重试幂等读请求。attempts == 1 时就是单次发送。
    /// 重试条件：网络层抖动（超时/断连/连不上）或服务端 5xx；4xx、业务
    /// isSuccess=false、取消一律不重试。退避 0.5s、1s。
    private func fetchDataWithRetry(_ request: URLRequest, attempts: Int) async throws -> (Data, Int) {
        var lastError: Error?
        for attempt in 0..<max(1, attempts) {
            if attempt > 0 {
                let delay: UInt64 = attempt == 1 ? 500_000_000 : 1_000_000_000
                try await Task.sleep(nanoseconds: delay)
            }
            do {
                let (data, response) = try await APIClient.session.data(for: request)
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (500...599).contains(statusCode) {
                    lastError = APIError(message: "服务端错误（HTTP \(statusCode)）", statusCode: statusCode)
                    continue
                }
                return (data, statusCode)
            } catch {
                if Task.isCancelled { throw error }
                if error is CancellationError { throw error }
                if (error as? URLError)?.code == .cancelled { throw error }
                lastError = error
                guard isRetryableTransportError(error), attempt + 1 < max(1, attempts) else { throw error }
            }
        }
        throw lastError ?? APIError(message: "请求失败")
    }

    private func isRetryableTransportError(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        switch code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private func logFailure(_ request: URLRequest, _ message: String) {
        let path = request.url?.path ?? "?"
        Diagnostics.shared.record("API", "\(request.httpMethod ?? "GET") \(path) → \(message)")
    }

    /// PF-24：GET 默认 15 秒（首屏读请求档）。慢速局域网 NAS 上 15 秒仍
    /// 不够时，幂等重试会再给一次机会；仍失败则报错，不再白等 40 秒。
    func get<T: Decodable>(_ path: String, query: [String: String] = [:], timeout: TimeInterval? = nil) async throws -> T {
        try await perform(try makeRequest(path: path, method: "GET", query: query, body: nil, timeout: timeout ?? 15), idempotent: true)
    }

    func post<T: Decodable>(_ path: String, body: [String: Any] = [:], timeout: TimeInterval? = nil, idempotent: Bool = false, attempts: Int = 3) async throws -> T {
        try await perform(try makeRequest(path: path, method: "POST", query: [:], body: body, timeout: timeout ?? 15), idempotent: idempotent, attempts: attempts)
    }

    @discardableResult
    func postIgnoringResult(_ path: String, body: Any = [:], timeout: TimeInterval? = nil) async throws -> Bool {
        let request = try makeRequest(path: path, method: "POST", query: [:], body: body, timeout: timeout)
        // 传了 timeout 的长耗时接口走 longSession：共享 session 的
        // timeoutIntervalForResource（180 秒）会先掐断请求。
        let session = timeout == nil ? APIClient.session : APIClient.longSession
        let (data, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let envelope = try? JSONDecoder().decode(APIEnvelope<EmptyPayload>.self, from: data),
           envelope.isSuccess == false {
            if envelope.errorMsg == "NEED_LOGIN" {
                postNeedsLogin()
            }
            let message = envelope.errorMsg ?? "请求失败"
            logFailure(request, message)
            throw APIError(message: message, statusCode: statusCode)
        }
        // 老后端对不存在的路由返回 404 + {"error":"not found"}（非信封体）：
        // 以前这里直接返回 true（静默成功），新端点的回退判断全靠这个状态码，
        // 必须抛出来，调用方才能按 isNotFound 走旧接口。
        if statusCode == 404 {
            let message = "接口不存在（HTTP 404）"
            logFailure(request, message)
            throw APIError(message: message, statusCode: 404)
        }
        if statusCode >= 400 {
            let message = "请求失败（HTTP \(statusCode)）"
            logFailure(request, message)
            throw APIError(message: message, statusCode: statusCode)
        }
        return true
    }

    /// 原始 JSON 版本：用于书源导入/导出这类需要原样透传结构的接口。
    private func performRaw(_ request: URLRequest) async throws -> Any {
        let (data, response) = try await APIClient.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError(message: "没有收到 HTTP 响应")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw APIError(message: "响应不是 JSON（HTTP \(http.statusCode)）\(text.prefix(80))", statusCode: http.statusCode)
        }
        if let success = object["isSuccess"] as? Bool, !success {
            if object["errorMsg"] as? String == "NEED_LOGIN" {
                postNeedsLogin()
            }
            throw APIError(message: object["errorMsg"] as? String ?? "请求失败", statusCode: http.statusCode)
        }
        return object["data"] ?? NSNull()
    }

    func rawGet(_ path: String, query: [String: String] = [:], timeout: TimeInterval? = nil) async throws -> Any {
        try await performRaw(try makeRequest(path: path, method: "GET", query: query, body: nil, timeout: timeout))
    }

    func rawPost(_ path: String, json: Any, timeout: TimeInterval? = nil) async throws -> Any {
        try await performRaw(try makeRequest(path: path, method: "POST", query: [:], body: json, timeout: timeout))
    }

    // MARK: - 认证

    func authMode() async throws -> AuthMode {
        try await get("reader3/getAuthMode")
    }

    func login(username: String, password: String) async throws -> LoginPayload {
        let payload: LoginPayload = try await post("reader3/login", body: ["username": username, "password": password])
        // 原登录实现有此校验：登录成功却没给 token 必须当失败，
        // 不能拿空 token 静默登入。统一走 APIClient 后校验保留在这里。
        guard !payload.token.isEmpty else {
            throw APIError(message: "登录响应缺少 token")
        }
        return payload
    }

    func userInfo() async throws -> UserInfo {
        try await get("reader3/getUserInfo")
    }

    func logout() async {
        try? await postIgnoringResult("reader3/logout")
    }

    // MARK: - 书架与阅读

    func bookshelf() async throws -> [Book] {
        try await get("reader3/getBookshelf")
    }

    /// 按 bookUrl 查单本书（新端点，2.0.16）：只返回这一本，不拉全量书架。
    /// 老后端（2.0.15）没有这个端点，会返回 404——调用方捕获
    /// `APIError.isNotFound` 后回退到 bookshelf() 全量再过滤。
    /// 幂等读：去重 + 重试。
    func bookByUrl(_ bookUrl: String) async throws -> Book {
        try await post("reader3/getBookByUrl", body: ["bookUrl": bookUrl], idempotent: true)
    }

    func groups() async throws -> [BookGroup] {
        try await get("reader3/getBookGroups")
    }

    /// CT-B05：后端 getChapterList 认 refresh，有缓存直接返回；以前 iOS 从不传，
    /// 书源端目录改名/增删章节后只能等“清除本书缓存”才能看到新目录。
    /// PF-24：正文/目录默认 15 秒（首屏档）。后台预加载调用方如需更宽松
    /// 可传 timeout: 30；目前预加载与首屏共用同一入口，先统一 15 秒，
    /// 慢速局域网 NAS 靠 PF-23 的幂等重试再给一次机会。
    func chapters(book: Book, refresh: Bool = false, timeout: TimeInterval? = nil) async throws -> [Chapter] {
        var body: [String: Any] = ["bookUrl": book.bookUrl]
        if !book.tocUrl.isEmpty { body["tocUrl"] = book.tocUrl }
        // 本地上传书没有对应书源：不把 origin 当 bookSourceUrl 发过去，
        // 否则后端目录缓存一空，就会拿 local:// 去建书源规则引擎取目录，必然失败。
        if !book.origin.isEmpty, !book.isLocalUpload { body["bookSourceUrl"] = book.origin }
        if refresh { body["refresh"] = true }
        return try await post("reader3/getChapterList", body: body, timeout: timeout, idempotent: true)
    }

    /// 让后端重新识别一本本地上传书的目录，返回新旧章节数。
    func reparseBookToc(bookUrl: String) async throws -> (oldCount: Int, newCount: Int) {
        let raw = try await rawPost("reader3/reparseBookToc", json: ["bookUrl": bookUrl])
        guard let dict = raw as? [String: Any] else {
            throw LocalLibraryError.message("后端没有返回目录识别结果")
        }
        let old = (dict["oldCount"] as? NSNumber)?.intValue ?? 0
        let new = (dict["newCount"] as? NSNumber)?.intValue ?? 0
        guard new > 0 else { throw LocalLibraryError.message("没有识别到章节") }
        return (old, new)
    }

    /// CT-B05：与 chapters 相同，后端 getBookContent 也认 refresh，强制重抓正文时用。
    func content(book: Book, index: Int, convert: String? = nil, refresh: Bool = false, timeout: TimeInterval? = nil) async throws -> String {
        var body: [String: Any] = ["bookUrl": book.bookUrl, "index": index]
        if let convert, !convert.isEmpty { body["convert"] = convert }
        if refresh { body["refresh"] = true }
        return try await post("reader3/getBookContent", body: body, timeout: timeout, idempotent: true)
    }

    func availableSources(name: String, author: String, origin: String, limit: Int = 10) async throws -> [SwitchCandidate] {
        struct Wrapper: Decodable { let books: [SwitchCandidate] }
        let wrapper: Wrapper = try await post("reader3/getAvailableBookSource", body: [
            "name": name,
            "author": author,
            "origin": origin,
            "resultLimit": limit,
        ], idempotent: true)
        return wrapper.books
    }

    func switchSource(bookUrl: String, newUrl: String, bookSourceUrl: String) async throws -> Book {
        try await post("reader3/setBookSource", body: [
            "bookUrl": bookUrl,
            "newUrl": newUrl,
            "bookSourceUrl": bookSourceUrl,
        ])
    }

    /// clientUpdatedAt 由调用方按 Lamport 时钟给（见 BackendReaderDataProvider）：
    /// 服务端只认“比已存时间更新”的写入，设备时钟比服务端慢时，
    /// 用设备时间发出的写入会被一直拒掉；不传时默认用设备当前时间。
    func saveProgress(book: Book, index: Int, position: Int, chapterTitle: String,
                      clientUpdatedAt: Int? = nil) async throws -> Progress {
        try await post("reader3/saveBookProgress", body: [
            "bookUrl": book.bookUrl,
            "index": index,
            "position": position,
            "chapterTitle": chapterTitle,
            "device": "app:ios",
            "clientUpdatedAt": clientUpdatedAt ?? Int(Date().timeIntervalSince1970 * 1000),
        ])
    }

    func bookProgress(book: Book) async throws -> Progress {
        try await get("reader3/getBookProgress", query: ["bookUrl": book.bookUrl])
    }

    func saveBook(_ book: Book) async throws -> Book {
        try await post("reader3/saveBook", body: bookDraft(book))
    }

    /// CT-B12：以前 N 本书发 N 个单删请求，中途抛错即中断、剩余的不删。
    /// 后端有现成的 reader3/deleteBooks 批量端点：body 直接传书数组
    ///（[{bookUrl}]），一次删完，返回 {deleted}。
    func deleteBooks(_ books: [Book]) async throws {
        guard !books.isEmpty else { return }
        try await postIgnoringResult("reader3/deleteBooks", body: books.map { ["bookUrl": $0.bookUrl] })
    }

    func bookInfo(url: String, origin: String) async throws -> Book {
        try await post("reader3/getBookInfo", body: ["url": url, "bookSourceUrl": origin], idempotent: true)
    }

    func saveBookGroupId(bookUrl: String, groupId: Int) async throws {
        try await postIgnoringResult("reader3/saveBookGroupId", body: ["bookUrl": bookUrl, "groupId": groupId])
    }

    /// 单请求批量移组（新端点，2.0.16）：一次移完，事务写完才返回
    /// {moved, notFound, groupId}；notFound 是书架上找不到的 bookUrl。
    /// 老后端（2.0.15）没有这个端点，会返回 404——调用方捕获
    /// `APIError.isNotFound` 后回退到逐个 saveBookGroupId。
    /// 必须用 typed post（不要用 postIgnoringResult），否则拿不到
    /// moved/notFound。
    func saveBookGroupIds(bookUrls: [String], groupId: Int) async throws -> SaveBookGroupIdsResult {
        try await post("reader3/saveBookGroupIds", body: ["bookUrls": bookUrls, "groupId": groupId])
    }

    func sourceBundles() async throws -> [SourceBundle] {
        try await get("reader3/getSourceBundles")
    }

    // DEAD 已删：search(key:)/search(key:bundle:) 两个 POST 搜索包装全仓零调用，
    // 搜索实际走 SSE（SearchStream）；删于 P2 契约/清理组。

    func stats() async throws -> ReadingStats {
        try await get("reader3/getReadingStats")
    }

    func bookmarks() async throws -> [Bookmark] {
        try await get("reader3/getBookmarks")
    }

    func saveBookmark(book: Book, index: Int, title: String, paragraph: Int = 0, excerpt: String = "") async throws {
        // CT-B04：老后端 saveBookmark 是纯 INSERT、无去重，同一章连点会存多条，
        // 所以先查已有列表，同一章已有书签就直接返回（幂等），不再重复发请求。
        // 列表拉不到时（断网等）仍按旧行为保存，避免离线加书签被静默吞掉。
        // 新后端（2.0.16）已按 bookUrl + chapterIndex 做 upsert，重复保存
        // 不会再产生多条；这层客户端预检留作保险（老后端仍需要它），
        // 调用方式不变，不用改。
        // PF-25：核对——审计称“加书签前先 GET 全量书架”，实际源码是先
        // GET 全量书签列表（bookmarks()），书架并不参与。改为内存缓存：
        // 同一会话内多次加书签共用一次拉取；命中缓存且已存在直接返回；
        // 缓存未命中才拉一次；POST 成功后把新书签记进缓存。
        if let known = await APIClient.bookmarkCache.lookup(bookUrl: book.bookUrl, chapterIndex: index) {
            if known { return }
        } else if let existing = try? await bookmarks() {
            await APIClient.bookmarkCache.store(existing)
            if existing.contains(where: { $0.bookUrl == book.bookUrl && $0.chapterIndex == index }) {
                return
            }
        }
        try await postIgnoringResult("reader3/saveBookmark", body: [
            "bookUrl": book.bookUrl,
            "chapterIndex": index,
            "chapterTitle": title,
            "paragraph": paragraph,
            "excerpt": excerpt,
        ])
        await APIClient.bookmarkCache.insert(bookUrl: book.bookUrl, chapterIndex: index)
    }

    func deleteBookmark(bookUrl: String, chapterIndex: Int) async throws {
        try await postIgnoringResult("reader3/deleteBookmark", body: [
            "bookUrl": bookUrl,
            "chapterIndex": chapterIndex,
        ])
        // PF-25：删书签后本地去重缓存失效，下次加书签重新拉取。
        await APIClient.bookmarkCache.invalidate()
    }

    func deleteBookmark(id: Int) async throws {
        try await postIgnoringResult("reader3/deleteBookmark", body: ["id": id])
        await APIClient.bookmarkCache.invalidate()
    }

    // MARK: - 书源

    func sourceList() async throws -> [BookSourceRow] {
        try await get("reader3/getBookSourceList")
    }

    /// 轻量书源详情（新端点，2.0.16）：只返回元数据（不含 html），
    /// 比 getBookSource 少传一个 html 字段，列表/详情页展示用它就够了；
    /// 编辑书源仍走旧 getBookSource 拿全文。
    /// 老后端（2.0.15）没有这个端点，会返回 404——调用方捕获
    /// `APIError.isNotFound` 后回退到 bookSourceRaw 再映射成 Lite。
    /// 幂等读：去重 + 重试。
    func bookSourceLite(url: String) async throws -> BookSourceLite {
        try await post("reader3/getBookSourceLite", body: ["bookSourceUrl": url], idempotent: true)
    }

    func setSourceEnabled(url: String, enabled: Bool) async throws {
        try await postIgnoringResult("reader3/setSourceEnabled", body: ["bookSourceUrl": url, "enabled": enabled])
    }

    func deleteSource(url: String) async throws {
        try await postIgnoringResult("reader3/deleteBookSource", body: ["bookSourceUrl": url])
    }

    func deleteInvalidSources() async throws {
        try await postIgnoringResult("reader3/deleteInvalidBookSources")
    }

    func setBundleEnabled(bundle: String, enabled: Bool) async throws {
        try await postIgnoringResult("reader3/setBundleEnabled", body: ["bundle": bundle, "enabled": enabled])
    }

    func importSources(json: Any) async throws {
        _ = try await rawPost("reader3/saveBookSources", json: json)
    }

    func readRemoteSources(url: String) async throws -> [Any] {
        let result = try await rawPost("reader3/readRemoteSourceFile", json: ["url": url])
        guard let list = result as? [String] else { return [] }
        return list.compactMap { text in
            guard let data = text.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
    }

    /// 给「阅读 3」客户端的订阅地址，带上 token 才能通过鉴权。
    var subscribeURL: String {
        var text = baseURL.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        var value = text + "/api/subscribe"
        if !token.isEmpty {
            let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
            value += "?token=" + encoded
        }
        return value
    }

    // MARK: - 替换规则

    func replaceRules() async throws -> [ReplaceRule] {
        try await get("reader3/getReplaceRules")
    }

    func saveReplaceRule(name: String, pattern: String, replacement: String, isRegex: Bool) async throws {
        try await postIgnoringResult("reader3/saveReplaceRule", body: [
            "name": name,
            "pattern": pattern,
            "replacement": replacement,
            "isRegex": isRegex,
        ])
    }

    func deleteReplaceRule(name: String) async throws {
        try await postIgnoringResult("reader3/deleteReplaceRule", body: ["name": name])
    }

    // MARK: - 阅读时长

    func saveReadingTime(bookUrl: String, seconds: Int, chapters: Int = 0) async throws {
        try await postIgnoringResult("reader3/saveReadingTime", body: [
            "bookUrl": bookUrl,
            "seconds": seconds,
            "chapters": chapters,
        ])
    }

    // MARK: - 用户与账号

    func userList() async throws -> [UserRow] {
        try await get("reader3/getUserList")
    }

    func setUserRole(username: String, role: String) async throws {
        try await postIgnoringResult("reader3/setUserRole", body: ["username": username, "role": role])
    }

    func setUserSettings(username: String, note: String, bookLimit: Int, sourceLimit: Int,
                         webdav: Bool, warehouse: Bool, editSources: Bool, editRss: Bool) async throws {
        try await postIgnoringResult("reader3/setUserSettings", body: [
            "username": username,
            "note": note,
            "bookLimit": bookLimit,
            "sourceLimit": sourceLimit,
            "allowWebdav": webdav,
            "allowWarehouse": warehouse,
            "allowEditSources": editSources,
            "allowEditRss": editRss,
        ])
    }

    func deleteUser(username: String) async throws {
        try await postIgnoringResult("reader3/deleteUser", body: ["username": username])
    }

    func copyUserLibrary(username: String) async throws {
        try await postIgnoringResult("reader3/copyUserLibrary", body: ["username": username])
    }

    func register(username: String, password: String) async throws -> LoginPayload {
        try await post("reader3/register", body: ["username": username, "password": password])
    }

    /// CT-B12：后端 setAvatar 只认 data:image/(png|jpeg|jpg|webp|gif);base64,
    /// 且限 600KB；以前超限要等服务端报错才知道。发送前先校验格式与解码后体积。
    /// 空串是“清除头像”（AccountView.removeAvatar 在用），放行。
    func setAvatar(dataURL: String) async throws -> String {
        if !dataURL.isEmpty {
            let pattern = #"^data:image/(png|jpe?g|webp|gif);base64,"#
            guard dataURL.range(of: pattern, options: .regularExpression) != nil else {
                throw APIError(message: "头像格式不支持，只支持 PNG/JPEG/WebP/GIF")
            }
            let base64 = String(dataURL.drop(while: { $0 != "," }).dropFirst())
            guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
                throw APIError(message: "头像数据无法解析")
            }
            guard data.count <= 600 * 1024 else {
                throw APIError(message: "头像超过 600KB，请换一张小一点的图片")
            }
        }
        struct Result: Decodable { let avatar: String }
        let result: Result = try await post("reader3/setAvatar", body: ["avatar": dataURL])
        return result.avatar
    }

    func changePassword(old: String, new: String) async throws {
        try await postIgnoringResult("reader3/changePassword", body: [
            "oldPassword": old,
            "newPassword": new,
        ])
    }

    func renameUser(username: String) async throws -> String {
        struct Result: Decodable { let username: String }
        let result: Result = try await post("reader3/renameUser", body: ["username": username])
        return result.username
    }

    // MARK: - 本地书与分组

    private func uploadFile<T: Decodable>(path: String, query: [String: String] = [:], fileURL: URL) async throws -> T {
        // PF-43 流式上传：以前整文件读进 Data 再拼 multipart body
        //（文件本身 + body 两份大内存）。现在 multipart 体先流式写到临时文件
        //（64KB 分块拷），再用 uploadTask(with:fromFile:) 从文件上传；
        // 临时文件用完即删，内存里不再留整文件。
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw APIError(message: "读取文件失败：文件不存在")
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber
        guard let size = fileSize?.int64Value, size > 0 else {
            throw APIError(message: "文件是空的")
        }

        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw APIError(message: "地址不合法") }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "x-auth-token") }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("panghu-upload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try Self.writeMultipartBody(to: tempURL, boundary: boundary, fileURL: fileURL)
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError(message: "读取文件失败：\(error.localizedDescription)")
        }

        // 与 perform 同款错误处理：APIError 记日志原样抛，其他错误
        //（含 URLError）记日志后包成 APIError，调用方行为与原来一致。
        do {
            let (data, response) = try await APIClient.session.upload(for: request, fromFile: tempURL)
            return try decodeEnvelope(data: data, response: response)
        } catch let error as APIError {
            logFailure(request, error.message)
            throw error
        } catch let error as DecodingError {
            logFailure(request, "解析失败：\(error.localizedDescription)")
            throw APIError(message: "解析失败：\(error.localizedDescription)")
        } catch {
            logFailure(request, error.localizedDescription)
            throw APIError(message: error.localizedDescription)
        }
    }

    /// multipart 体流式写临时文件：头 + 64KB 分块拷文件 + 尾，不进内存。
    private nonisolated static func writeMultipartBody(to tempURL: URL, boundary: String, fileURL: URL) throws {
        guard let output = OutputStream(url: tempURL, append: false) else {
            throw APIError(message: "创建临时文件失败")
        }
        output.open()
        defer { output.close() }
        func writeData(_ data: Data) throws {
            guard !data.isEmpty else { return }
            var offset = 0
            while offset < data.count {
                let written = data.withUnsafeBytes { ptr in
                    output.write(
                        ptr.baseAddress!.assumingMemoryBound(to: UInt8.self) + offset,
                        maxLength: data.count - offset
                    )
                }
                guard written > 0 else { throw APIError(message: "写临时文件失败") }
                offset += written
            }
        }
        func writeString(_ string: String) throws {
            guard let data = string.data(using: .utf8) else { return }
            try writeData(data)
        }
        try writeString("--\(boundary)\r\n")
        try writeString("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\n")
        try writeString("Content-Type: application/octet-stream\r\n\r\n")
        guard let input = InputStream(url: fileURL) else {
            throw APIError(message: "读取文件失败")
        }
        input.open()
        defer { input.close() }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while input.hasBytesAvailable {
            let read = input.read(&buffer, maxLength: buffer.count)
            guard read >= 0 else { throw APIError(message: "读取文件失败") }
            if read == 0 { break }
            try writeData(Data(buffer.prefix(read)))
        }
        try writeString("\r\n--\(boundary)--\r\n")
    }

    func uploadBook(fileURL: URL) async throws -> Book {
        let ext = fileURL.pathExtension.lowercased()
        let route: String
        switch ext {
        case "epub": route = "uploadEpubBook"
        case "docx": route = "uploadDocxBook"
        case "mobi", "azw3", "azw": route = "uploadMobiBook"
        case "pdf": route = "uploadPdfBook"
        default: route = "uploadTxtBook"
        }
        return try await uploadFile(path: "reader3/\(route)", fileURL: fileURL)
    }

    func saveBookGroup(groupId: Int?, name: String) async throws {
        var body: [String: Any] = ["groupName": name]
        if let groupId { body["groupId"] = groupId }
        try await postIgnoringResult("reader3/saveBookGroup", body: body)
    }

    func deleteBookGroup(groupId: Int) async throws {
        try await postIgnoringResult("reader3/deleteBookGroup", body: ["groupId": groupId])
    }

    /// 删分组后把组内书移回未分组：后端 deleteGroup 只删分组行、不改书的 group，
    /// 不补这一步组内书会成孤儿（在“全部”里可见，在“未分组”里看不到）。
    /// 返回移组失败的本数（0 表示全部成功）。
    func moveBooksToUngrouped(_ books: [Book]) async -> Int {
        guard !books.isEmpty else { return 0 }
        do {
            let result = try await saveBookGroupIds(
                bookUrls: books.map(\.bookUrl), groupId: 0
            )
            return books.count - result.moved
        } catch let error as APIError where error.isNotFound {
            // 老后端没有批量端点：逐个走旧接口。
            var failed = 0
            for book in books {
                do {
                    try await saveBookGroupId(bookUrl: book.bookUrl, groupId: 0)
                } catch {
                    failed += 1
                }
            }
            return failed
        } catch {
            return books.count
        }
    }

    // MARK: - RSS

    func rssSources() async throws -> [RssSource] {
        try await get("reader3/getRssSources")
    }

    func rssArticles(sourceUrl: String, refresh: Bool = false) async throws -> [RssArticle] {
        let feed: RssFeed = try await post("reader3/getRssArticles", body: [
            "sourceUrl": sourceUrl,
            "refresh": refresh,
        ], idempotent: true)
        return feed.first
    }

    func rssContent(link: String) async throws -> String {
        try await post("reader3/getRssContent", body: ["link": link], idempotent: true)
    }

    func saveRssSource(sourceUrl: String, name: String, group: String) async throws {
        var body: [String: Any] = ["sourceUrl": sourceUrl]
        if !name.isEmpty { body["sourceName"] = name }
        if !group.isEmpty { body["sourceGroup"] = group }
        try await postIgnoringResult("reader3/saveRssSource", body: body)
    }

    func deleteRssSource(sourceUrl: String) async throws {
        try await postIgnoringResult("reader3/deleteRssSource", body: ["sourceUrl": sourceUrl])
    }

    func refreshRss() async throws {
        try await postIgnoringResult("reader3/refreshRss")
    }

    // MARK: - WebDAV

    func webdavBackup(url: String, username: String, password: String) async throws -> WebdavBackupResult {
        try await post("reader3/webdavBackup", body: [
            "url": url,
            "username": username,
            "password": password,
        ])
    }

    func webdavRestore(url: String, username: String, password: String) async throws -> WebdavRestoreResult {
        try await post("reader3/webdavRestore", body: [
            "url": url,
            "username": username,
            "password": password,
        ])
    }

    // MARK: - 书仓

    func warehouse(path: String = "") async throws -> WarehouseListing {
        try await get("reader3/warehouse", query: path.isEmpty ? [:] : ["path": path])
    }

    func warehouseMkdir(path: String, name: String) async throws {
        try await postIgnoringResult("reader3/warehouse/mkdir", body: ["path": path, "name": name])
    }

    func warehouseImport(path: String) async throws -> Book {
        struct Wrapper: Decodable { let book: Book }
        let wrapper: Wrapper = try await post("reader3/warehouse/import", body: ["path": path])
        return wrapper.book
    }

    @discardableResult
    func warehouseUpload(path: String, fileURL: URL) async throws -> String {
        struct Result: Decodable { let uploaded: String }
        let result: Result = try await uploadFile(
            path: "reader3/warehouse/upload",
            query: path.isEmpty ? [:] : ["path": path],
            fileURL: fileURL
        )
        return result.uploaded
    }

    func warehouseDelete(path: String) async throws {
        try await postIgnoringResult("reader3/warehouse/delete", body: ["path": path])
    }

    // MARK: - 书源详情与调试

    func bookSourceRaw(url: String) async throws -> Any {
        try await rawPost("reader3/getBookSource", json: ["bookSourceUrl": url])
    }

    func saveBookSourceRaw(json: Any) async throws {
        _ = try await rawPost("reader3/saveBookSource", json: json)
    }

    func debugSource(url: String, stage: String, keyword: String, target: String) async throws -> [String: Any] {
        let result = try await rawPost("reader3/debugSource", json: [
            "bookSourceUrl": url,
            "stage": stage,
            "keyword": keyword,
            "url": target,
        ])
        return (result as? [String: Any]) ?? [:]
    }

    func testSource(url: String, keyword: String, markInvalid: Bool) async throws -> [String: Any] {
        let result = try await rawPost("reader3/testBookSources", json: [
            "bookSourceUrls": [url],
            "keyword": keyword,
            "markInvalid": markInvalid,
        ], timeout: 15)
        return (result as? [String: Any]) ?? [:]
    }

    func exploreKinds(bookSourceUrl: String) async throws -> [ExploreKind] {
        try await post("reader3/getExploreKinds", body: ["bookSourceUrl": bookSourceUrl], idempotent: true)
    }

    func exploreBooks(bookSourceUrl: String, categoryUrl: String, page: Int = 1) async throws -> [ExploreBook] {
        try await post("reader3/exploreBook", body: [
            "bookSourceUrl": bookSourceUrl,
            "url": categoryUrl,
            "page": page,
        ], idempotent: true)
    }

    /// 1.9.135：单次调用按孤岛 HTTP 口径 20 秒超时（原默认 15 秒）。
    func paragraphComments(book: Book, index: Int) async throws -> DpCommentsResult {
        try await post("reader3/getParagraphComments", body: [
            "bookUrl": book.bookUrl,
            "index": index,
        ], timeout: 8, idempotent: true, attempts: 1)
    }

    /// 1.9.135：按 bookSourceUrl 取一份完整书源的密钥（2.0.18 新端点）。
    /// 后端只回这一份书源的 key；App 拿到后存本地 OfflineSourceVars
    /// （本地模式同款机制），面板/热评按本地模式链路直拉。密钥永不进
    /// 日志、不进缓存文件，只进 UserDefaults 的书源变量表。
    func bookSourceKey(url: String) async throws -> BookSourceKeyResult {
        try await post("reader3/getBookSourceKey", body: [
            "bookSourceUrl": url,
        ], timeout: 10, idempotent: true)
    }

    /// 整章热评批量接口：一次请求带回全部段的热评首条。
    /// 老后端没有这个接口时抛错，调用方回退到逐段拉取。
    func chapterHotComments(
        book: Book,
        index: Int,
        paragraphs: [Int],
        limit: Int = 1
    ) async throws -> ChapterHotCommentsResult {
        // 整章热评后端逐段签名拉取较慢：请求超时恢复到 25 秒。
        // 交付层仍有 5 秒上限保首屏先上屏，本请求在后台跑完后落盘，
        // 不会因为等热评把正文交付拖住。
        try await post("reader3/getChapterHotComments", body: [
            "bookUrl": book.bookUrl,
            "index": index,
            "paragraphs": paragraphs,
            "limit": limit,
        ], timeout: 25, idempotent: true, attempts: 1)
    }

    func paragraphCommentPanel(
        book: Book,
        index: Int,
        paragraph: Int,
        offset: Int = 0,
        limit: Int = 10,
        tab: String = "all",
        sort: String = "default"
    ) async throws -> DpPanelResult {
        try await post("reader3/getParagraphCommentPanel", body: [
            "bookUrl": book.bookUrl,
            "index": index,
            "paragraph": paragraph,
            "offset": offset,
            "limit": limit,
            "tab": tab,
            "sort": sort,
        ], timeout: 5, idempotent: true, attempts: 1)
    }

    func commentReplies(
        book: Book,
        index: Int,
        paragraph: Int,
        rootReviewId: String,
        page: Int = 1,
        limit: Int = 6
    ) async throws -> DpRepliesResult {
        try await post("reader3/getCommentReplies", body: [
            "bookUrl": book.bookUrl,
            "index": index,
            "paragraph": paragraph,
            "rootReviewId": rootReviewId,
            "page": page,
            "limit": limit,
        ], idempotent: true)
    }

    /// 段评网页代理：后端把书源页面放同源 HTTPS 下，保留点赞、回复等全部交互。
    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        guard !panelURL.isEmpty,
              var components = URLComponents(
                url: baseURL.appendingPathComponent("reader3/dpPage"),
                resolvingAgainstBaseURL: false
              ) else { return nil }
        var items = [
            URLQueryItem(name: "url", value: panelURL),
            URLQueryItem(name: "theme", value: theme),
            URLQueryItem(name: "bg", value: background),
        ]
        if !token.isEmpty {
            items.append(URLQueryItem(name: "token", value: token))
        }
        components.queryItems = items
        return components.url
    }

    /// 正文卡片图 / 段评图片：返回带 token 的绝对地址，AsyncImage 不带请求头也能取。
    func mediaURL(_ src: String) -> URL? {
        guard !src.isEmpty else { return nil }
        if src.hasPrefix("data:") { return URL(string: src) }
        if let direct = URL(string: src), let scheme = direct.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return urlWithToken(direct)
        }
        guard let relative = URL(string: src, relativeTo: baseURL)?.absoluteURL else { return nil }
        return urlWithToken(relative)
    }

    private func urlWithToken(_ url: URL) -> URL {
        guard !token.isEmpty,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = components.queryItems ?? []
        if !items.contains(where: { $0.name == "token" }) {
            items.append(URLQueryItem(name: "token", value: token))
        }
        components.queryItems = items
        return components.url ?? url
    }


    func setSourceKey(url: String, key: String) async throws -> SourceKeyResult {
        try await post("reader3/setSourceKey", body: [
            "bookSourceUrl": url,
            "key": key,
        ])
    }

    func sourceVariables(url: String) async throws -> [String: String] {
        try await get("reader3/getSourceVariables", query: ["bookSourceUrl": url])
    }

    func setSourceVariable(url: String, name: String, value: String) async throws {
        let _: SimpleResult = try await post("reader3/setSourceVariable", body: [
            "bookSourceUrl": url,
            "name": name,
            "value": value,
        ])
    }

    func sourceLines(url: String) async throws -> SourceLinesResult {
        try await get("reader3/getSourceLines", query: ["bookSourceUrl": url])
    }

    func setSourceLine(url: String, lineURL: String) async throws {
        let _: SimpleResult = try await post("reader3/setSourceLine", body: [
            "bookSourceUrl": url,
            "url": lineURL,
        ])
    }

    func disableUnsearchableSources() async throws {
        let _: SimpleResult = try await post("reader3/disableUnsearchableSources", body: [:])
    }

    func chapterNotes(bookUrl: String) async throws -> [ChapterNote] {
        try await get("reader3/getChapterNotes", query: ["bookUrl": bookUrl])
    }

    /// CT-B06：后端 saveChapterNote 静默截断 quote 到 400 字、note 到 1000 字
    ///（text-convert.js），iOS 不预校验会让用户以为全文存下了。
    /// 这里先按同一上限截断再发，并由输入界面（AddNoteView）提前提示；
    /// 后端返回截断标志才是彻底修法。
    func saveChapterNote(bookUrl: String, chapterIndex: Int, quote: String, note: String) async throws -> ChapterNote {
        try await post("reader3/saveChapterNote", body: [
            "bookUrl": bookUrl,
            "chapterIndex": chapterIndex,
            "quote": String(quote.prefix(400)),
            "note": String(note.prefix(1000)),
        ])
    }

    func deleteChapterNote(bookUrl: String, id: String) async throws {
        try await postIgnoringResult("reader3/deleteChapterNote", body: ["bookUrl": bookUrl, "id": id])
    }

    func uploadCover(bookUrl: String, fileURL: URL) async throws -> Book {
        try await uploadFile(path: "reader3/uploadBookCover", query: ["bookUrl": bookUrl], fileURL: fileURL)
    }

    func resetCover(bookUrl: String) async throws -> Book {
        try await post("reader3/resetBookCover", body: ["bookUrl": bookUrl])
    }

    func exportBackupData() async throws -> Data {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("reader3/exportBackup"),
            resolvingAgainstBaseURL: false
        ) else { throw APIError(message: "地址不合法") }
        if !token.isEmpty {
            components.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        guard let url = components.url else { throw APIError(message: "地址不合法") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "x-auth-token") }
        // PF-43 流式下载：响应先落临时文件，不再整包进内存；返回的 Data
        // 仍是调用方要写盘的那一份（调用方随即写文件），峰值约减半。
        let (tempURL, response) = try await APIClient.session.download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let data = try? Data(contentsOf: tempURL) else {
            throw APIError(message: "导出失败（无法读取下载文件）", statusCode: statusCode)
        }
        // 受保护下载：token 失效时后端回 401 / NEED_LOGIN 信封，
        // 与普通请求一样广播，触发自动重登，而不是只报导出失败。
        if statusCode == 401 || Self.isNeedLoginEnvelope(data) {
            postNeedsLogin()
            throw APIError(message: "NEED_LOGIN", statusCode: statusCode)
        }
        guard (200..<300).contains(statusCode) else {
            throw APIError(message: "导出失败（HTTP \(statusCode)）", statusCode: statusCode)
        }
        return data
    }

    func startChapterUpdateCheck() async throws -> UpdateStarted {
        try await post("reader3/checkChapterUpdates", body: ["limit": 30])
    }

    func chapterUpdateStatus() async throws -> UpdateStatus {
        try await get("reader3/getChapterUpdateStatus")
    }

    func exportBookSourcesData() async throws -> Data {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("reader3/exportBookSources"),
            resolvingAgainstBaseURL: false
        ) else { throw APIError(message: "地址不合法") }
        if !token.isEmpty {
            components.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        guard let url = components.url else { throw APIError(message: "地址不合法") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "x-auth-token") }
        // PF-43 流式下载：同 exportBackupData。
        let (tempURL, response) = try await APIClient.session.download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let data = try? Data(contentsOf: tempURL) else {
            throw APIError(message: "导出书源失败（无法读取下载文件）", statusCode: statusCode)
        }
        // 受保护下载：同 exportBackupData，401 / NEED_LOGIN 广播自动重登。
        if statusCode == 401 || Self.isNeedLoginEnvelope(data) {
            postNeedsLogin()
            throw APIError(message: "NEED_LOGIN", statusCode: statusCode)
        }
        guard (200..<300).contains(statusCode) else {
            throw APIError(message: "导出书源失败（HTTP \(statusCode)）", statusCode: statusCode)
        }
        return data
    }

    // MARK: - 图片与网页地址

    /// 封面走服务端代理，token 放查询参数（<img> 不带自定义头）。
    func coverURL(for book: Book) -> URL? {
        if !book.customCoverUrl.isEmpty {
            if book.customCoverUrl.hasPrefix("http") {
                return URL(string: book.customCoverUrl)
            }
            guard let absolute = URL(string: book.customCoverUrl, relativeTo: baseURL)?.absoluteURL,
                  var components = URLComponents(url: absolute, resolvingAgainstBaseURL: false) else {
                return nil
            }
            // 后端本地上传的封面是 /reader3/bookCover/...，同样需要 token 才能取到；
            // 网页端用 withImageToken 补了 token，App 这里也必须补，否则 401 后只显示占位。
            if !token.isEmpty {
                var items = components.queryItems ?? []
                items.append(URLQueryItem(name: "token", value: token))
                components.queryItems = items
            }
            return components.url
        }
        guard !book.coverUrl.isEmpty else { return nil }
        return coverProxyURL(path: book.coverUrl)
    }

    func coverProxyURL(path: String) -> URL? {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("reader3/cover"),
            resolvingAgainstBaseURL: false
        ) else { return nil }
        var items = [URLQueryItem(name: "path", value: path)]
        if !token.isEmpty { items.append(URLQueryItem(name: "token", value: token)) }
        components.queryItems = items
        return components.url
    }

    /// 阅读器的网页版地址：换源、段评等高级功能暂时走网页。
    func readerWebURL(book: Book) -> URL? {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("read"),
            resolvingAgainstBaseURL: false
        ) else { return nil }
        var items = [URLQueryItem(name: "book", value: book.bookUrl)]
        if !token.isEmpty { items.append(URLQueryItem(name: "token", value: token)) }
        components.queryItems = items
        return components.url
    }

    /// 网页版入口（复杂管理页先用网页兜底，外层仍是原生导航）。
    func webURL(path: String) -> URL? {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        ) else { return nil }
        if !token.isEmpty {
            components.queryItems = [URLQueryItem(name: "token", value: token), URLQueryItem(name: "app", value: "1")]
        }
        return components.url
    }

    private func bookDraft(_ book: Book) -> [String: Any] {
        // CT-B09：以前漏发 originName/hasUpdate/newChapterCount，新书入库后来源名
        // 为空、更新标记丢失。后端 saveBook 是全字段合并存储，有值就补上。
        // Book 模型里没有 wordCount/type/charset，不编造值；后端如需默认值，
        // 应由 saveBook/toBook 侧补（见汇报“需后端配合”）。
        var draft: [String: Any] = [
            "bookUrl": book.bookUrl,
            "name": book.name,
            "author": book.author,
            "kind": book.kind,
            "intro": book.intro,
            "coverUrl": book.coverUrl,
            "customCoverUrl": book.customCoverUrl,
            "origin": book.origin,
            "tocUrl": book.tocUrl,
            "group": book.group,
            "totalChapterNum": book.totalChapterNum,
            "durChapterIndex": book.durChapterIndex,
            "durChapterPos": book.durChapterPos,
            "durChapterTime": book.durChapterTime,
            "durChapterTitle": book.durChapterTitle,
            "latestChapterTitle": book.latestChapterTitle,
            "hasUpdate": book.hasUpdate,
            "newChapterCount": book.newChapterCount,
        ]
        if !book.originName.isEmpty { draft["originName"] = book.originName }
        return draft
    }
}

struct EmptyPayload: Decodable {}

struct SourceBundle: Identifiable, Decodable, Hashable {
    let name: String
    let count: Int
    let enabledCount: Int
    var id: String { name }

    enum CodingKeys: String, CodingKey { case name, count, enabledCount }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? ""
        count = container.flexInt(.count) ?? 0
        enabledCount = container.flexInt(.enabledCount) ?? 0
    }
}

struct Bookmark: Identifiable, Decodable, Hashable {
    let bookmarkId: Int?
    let bookUrl: String
    let chapterIndex: Int
    let chapterTitle: String
    /// 段落位置（章内段落下标，本地模式早已存；后端原样存 body JSON，见 PG-A21）。
    let paragraph: Int
    /// 当时段落的前 48 字摘录，供书签页展示。
    let excerpt: String
    var id: String { bookmarkId.map(String.init) ?? "\(bookUrl)#\(chapterIndex)" }

    enum CodingKeys: String, CodingKey {
        case bookmarkId = "id"
        case bookUrl, chapterIndex, chapterTitle, paragraph, excerpt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookmarkId = container.flexInt(.bookmarkId)
        bookUrl = container.flexString(.bookUrl) ?? ""
        chapterIndex = container.flexInt(.chapterIndex) ?? 0
        chapterTitle = container.flexString(.chapterTitle) ?? ""
        // 老书签没有这两个字段，缺省为章首、无摘录。
        paragraph = container.flexInt(.paragraph) ?? 0
        excerpt = container.flexString(.excerpt) ?? ""
    }
}

extension APIError {
    /// 是否登录失效（后端 NEED_LOGIN 或 HTTP 401），供上层与普通失败区分，
    /// 例如决定走自动重登/回登录页而不是只弹错误提示。
    var isNeedLogin: Bool {
        message == "NEED_LOGIN" || statusCode == 401
    }
}
