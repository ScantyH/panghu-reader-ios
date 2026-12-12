import Foundation

/// 导入的书源（Legado / 阅读3 JSON）。两种执行方式：
/// - 带 `html`：WebView 源，在 App 内离屏 WKWebView 里跑书源 JS
/// - 只有 `searchUrl`/规则：规则源，在 WKWebView 里跑 rules-engine.js（CSS/XPath/JSON/正则/JS）
struct OfflineSource: Identifiable, Hashable {
    let bookSourceUrl: String
    let name: String
    let group: String
    let html: String
    let searchUrl: String
    let loginUrl: String
    let rawJSON: String
    let rewrites: [String]
    let fileID: String
    let fileName: String

    var id: String { bookSourceUrl }
    var isWebViewSource: Bool { !html.isEmpty }
    var isRuleSource: Bool { html.isEmpty && !searchUrl.isEmpty }
    var isExecutable: Bool { isWebViewSource || isRuleSource }

    var mediaType: Int {
        guard let data = rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
        if let number = dict["bookSourceType"] as? NSNumber { return number.intValue }
        if let text = dict["bookSourceType"] as? String { return Int(text) ?? 0 }
        return 0
    }

    /// 与后端 reader3 完全一致的“需要密钥”判定（本地独立执行，不请求服务端）：
    /// requiresKey = source._keyRequired === true
    ///   || /pyqdGetKey|qdEnsureKey|source/check|source/hotfix/i.test(source.html)
    var requiresKey: Bool {
        if rawJSON.contains("_keyRequired") {
            if let data = rawJSON.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let flag = dict["_keyRequired"] as? Bool, flag { return true }
                if let number = dict["_keyRequired"] as? NSNumber, number.boolValue { return true }
                if let text = dict["_keyRequired"] as? String,
                   text.lowercased() == "true" || text == "1" { return true }
            }
        }
        guard !html.isEmpty else { return false }
        return html.range(
            of: "pyqdGetKey|qdEnsureKey|source/check|source/hotfix",
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func == (lhs: OfflineSource, rhs: OfflineSource) -> Bool {
        lhs.bookSourceUrl == rhs.bookSourceUrl
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(bookSourceUrl)
    }
}

struct OfflineSearchBook: Identifiable, Hashable {
    let name: String
    let author: String
    let bookUrl: String
    let tocUrl: String
    let coverUrl: String
    let intro: String
    let kind: String
    let lastChapter: String
    let sourceID: String
    let sourceName: String
    let referer: String
    let mediaType: Int

    var id: String { sourceID + "|" + bookUrl }

    init(name: String, author: String, bookUrl: String, tocUrl: String, coverUrl: String,
         intro: String, kind: String, lastChapter: String, sourceID: String,
         sourceName: String, referer: String, mediaType: Int = 0) {
        self.name = name
        self.author = author
        self.bookUrl = bookUrl
        self.tocUrl = tocUrl
        self.coverUrl = coverUrl
        self.intro = intro
        self.kind = kind
        self.lastChapter = lastChapter
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.referer = referer
        self.mediaType = mediaType
    }
}

struct OfflineChapter: Identifiable, Hashable {
    let index: Int
    let title: String
    let url: String

    var id: Int { index }
}

/// qget/content 多 runtime 分组（孤岛口径）：每组一个独立 WKWebView，
/// 组间并行、组内串行；登录/Cookie/持久存储/响应缓存跨组共享，
/// JS 堆状态（如段落 key 映射）只活在各自组内、不跨组共享——
/// markers 组要靠自己跑 content() 在本组 JS 内建映射。
/// 按需创建：用到的 lane 才建，不随章节数增长（每源最多 6 个）。
enum OfflineRuntimeLane: String, CaseIterable, Sendable {
    /// 正文/目录/搜索等主链路。
    case content
    /// 段评标记：本组内跑 content() 解析段落标记。
    case markers
    /// 段评面板 qget。
    case panel
    /// 神评/热评 qget。
    case hot
    /// 本章说/作者说 qget。
    case author
    /// 邻章预加载，不抢当前章的组。
    case preload
}

@MainActor
protocol OfflineBookRuntime: AnyObject {
    var isReady: Bool { get }
    /// 超时僵尸标记：qget/content 超时后置 true，该 runtime 待隔离，
    /// 下次从 OfflineSourceStore 取时会被 dispose 并重建，不再还池复用。
    var isPoisoned: Bool { get }
    /// 是否有调用在途（含已超时、底层 JS 还没跑完的僵尸），供空闲回收避让。
    var isBusy: Bool { get }
    func prepare() async throws
    func search(_ keyword: String, page: Int) async throws -> [Any]
    func info(_ bookUrl: String) async throws -> Any?
    func chapters(tocUrl: String) async throws -> [OfflineChapter]
    func content(chapterUrl: String) async throws -> String
    /// 1.9.154 孤岛直拉：调用书源 JS 里的 qget() 带签名直连评论接口，
    /// 返回响应文本；书源没有 qget 时返回 nil，调用方回退后端。
    func qget(_ url: String) async throws -> String?
    /// 每次调用前从共享存储刷新 vars/cache 快照（Rule 源注入 JS vars，
    /// Web 源刷新原生快照），保证各 lane 看到其它 lane 刚写的 key/token。
    func refreshSharedState() async
    /// 标记待隔离（超时僵尸）。调用方自己给 qget/content 套了更短超时时，
    /// 超时后也应调这个，下次取 runtime 时自动 dispose 重建。
    func markPoisoned()
    func dispose()
}

extension OfflineBookRuntime {
    var isPoisoned: Bool { false }
    var isBusy: Bool { false }
    func refreshSharedState() async {}
    func markPoisoned() {}
}

/// 单个 runtime 内的串行闸：组内调用排队串行，组间互不阻塞。
/// 超时毒化时 invalidate() 唤醒全部排队者（它们醒后查 isPoisoned 直接失败），
/// 僵尸底层 JS 跑完后 release(旧 token) 是空操作，不会误放新持有者。
@MainActor
final class OfflineRuntimeSerialGate {
    private var ownerToken: Int?
    private var nextToken = 0
    private var waiters: [(token: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// 排队取闸，返回持有 token；醒后调用方必须再查 isPoisoned/isReady。
    func acquire() async -> Int {
        nextToken += 1
        let token = nextToken
        if ownerToken == nil {
            ownerToken = token
            return token
        }
        await withCheckedContinuation { continuation in
            waiters.append((token: token, continuation: continuation))
        }
        return token
    }

    func release(_ token: Int) {
        guard ownerToken == token else { return }
        if waiters.isEmpty {
            ownerToken = nil
        } else {
            // 所有权直接转交队首，闸保持占用，避免新来者插队。
            let next = waiters.removeFirst()
            ownerToken = next.token
            next.continuation.resume()
        }
    }

    /// 毒化/dispose 时调用：清持有者并唤醒全部排队者，让它们查状态后失败退出，
    /// 不在僵尸后面无限排队。被唤醒者 release(自己的 token) 均为空操作。
    func invalidate() {
        ownerToken = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume()
        }
    }
}

/// JS 调用结果盒子：返回值是 Any?（非 Sendable），不能作为 Task 的 Success，
/// 用主线程隔离的盒子在 work 任务与调用方之间传递。
@MainActor
final class OfflineRuntimeCallOutcome {
    var value: Any?
    var error: String?
}


/// 真竞速原语（1.9.171）：不用 withTaskGroup——组作用域必须等全部
/// 子任务结束，子任务 await 非结构化 Task.value / 不响应取消的 JS 时，
/// 名义超时形同虚设（开屏一分钟根因）。这里各操作起非结构化任务，
/// 第一个可接受结果胜出并取消其余；超时/调用方取消立刻返回，
/// 迟到结果只进 settled 被 finished 挡掉，绝不写状态。
@MainActor
enum TrueRace {
    struct Outcome<T> {
        var winner: T?
        var settled: [Result<T, Error>]
        var timedOut: Bool
    }

    @MainActor
    private final class Coordinator<T> {
        var remaining: Int
        var settled: [Result<T, Error>] = []
        var finished = false
        var tasks: [Task<Void, Never>] = []
        var timer: Task<Void, Never>?
        var continuation: CheckedContinuation<Outcome<T>, Error>?
        init(remaining: Int) { self.remaining = remaining }

        func settle(_ result: Result<T, Error>, acceptable: Bool) {
            guard !finished else { return }
            settled.append(result)
            remaining -= 1
            if acceptable, case .success(let value) = result {
                finish(winner: value, timedOut: false)
            } else if remaining <= 0 {
                finish(winner: nil, timedOut: false)
            }
        }
        func timeout() {
            guard !finished else { return }
            finish(winner: nil, timedOut: true)
        }
        func cancel() {
            guard !finished else { return }
            finished = true
            tasks.forEach { $0.cancel() }
            timer?.cancel()
            continuation?.resume(throwing: CancellationError())
            continuation = nil
        }
        private func finish(winner: T?, timedOut: Bool) {
            finished = true
            tasks.forEach { $0.cancel() }
            timer?.cancel()
            continuation?.resume(returning: Outcome(
                winner: winner, settled: settled, timedOut: timedOut))
            continuation = nil
        }
    }

    static func firstAcceptable<T>(
        seconds: Double? = nil,
        operations: [@MainActor () async throws -> T],
        isAcceptable: @escaping @MainActor (T) -> Bool = { _ in true }
    ) async throws -> Outcome<T> {
        if operations.isEmpty {
            return Outcome(winner: nil, settled: [], timedOut: false)
        }
        let coordinator = Coordinator<T>(remaining: operations.count)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                coordinator.continuation = continuation
                for operation in operations {
                    let task = Task { @MainActor in
                        do {
                            let value = try await operation()
                            coordinator.settle(.success(value),
                                               acceptable: isAcceptable(value))
                        } catch {
                            coordinator.settle(.failure(error), acceptable: false)
                        }
                    }
                    coordinator.tasks.append(task)
                }
                if let seconds {
                    coordinator.timer = Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        coordinator.timeout()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in coordinator.cancel() }
        }
    }

    /// 单操作 deadline：超时返回 nil（操作任务被取消，底层不响应
    /// 取消的 JS 继续后台跑但结果被丢弃），操作抛错原样抛。
    static func deadline<T>(
        seconds: Double,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T? {
        let outcome = try await firstAcceptable(
            seconds: seconds, operations: [operation])
        if let winner = outcome.winner { return winner }
        if outcome.timedOut { return nil }
        for result in outcome.settled {
            if case .failure(let error) = result { throw error }
        }
        return nil
    }
}

/// 超时竞速：work 是独立 Task，超时只让调用方先返回，底层 JS 继续跑完
/// （僵尸由调用方 markPoisoned 隔离、串行闸继续被它持有到跑完为止）。
/// 不用 withTaskGroup：组作用域会等全部子任务结束，JS 不响应取消时超时形同虚设。
@MainActor
enum OfflineRuntimeTimeout {
    static func race<T: Sendable>(
        seconds: Double,
        work: Task<T, Never>
    ) async -> (timedOut: Bool, value: T?) {
        await withCheckedContinuation { continuation in
            let box = RaceBox(continuation: continuation)
            Task { @MainActor in
                let value = await work.value
                box.resume(timedOut: false, value: value)
            }
            box.timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0.1, seconds) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                box.resume(timedOut: true, value: nil)
            }
        }
    }

    /// 竞速结果只交付一次；全部在主线程访问，无需额外锁。
    @MainActor
    private final class RaceBox<T> {
        private var continuation: CheckedContinuation<(timedOut: Bool, value: T?), Never>?
        var timer: Task<Void, Never>?

        init(continuation: CheckedContinuation<(timedOut: Bool, value: T?), Never>) {
            self.continuation = continuation
        }

        func resume(timedOut: Bool, value: T?) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            timer = nil
            continuation.resume(returning: (timedOut: timedOut, value: value))
        }
    }
}

@MainActor
final class OfflineSourceStore: ObservableObject {
    static let shared = OfflineSourceStore()

    @Published private(set) var sources: [OfflineSource] = []
    @Published private(set) var enabledIDs: Set<String> = []
    @Published private(set) var invalidIDs: Set<String> = []

    /// runtime 池：键为 "sourceID|lane"，每源最多 6 个（lane 数封顶），
    /// 按需创建、不随章节增长；组间并行（不同 WKWebView），组内串行（runtime 内串行闸）。
    private var runtimes: [String: any OfflineBookRuntime] = [:]
    /// prepare 在途去重：同 sourceID|lane 并发只建一个，其余等同一任务。
    /// 用盒子包一层是为了能按身份（===）判断条目是不是自己那次 prepare，
    /// 避免迟到的等待者误删后来新建的 prepare 条目。
    private final class PrepareBox {
        let generation: Int
        let task: Task<any OfflineBookRuntime, Error>
        init(generation: Int, task: Task<any OfflineBookRuntime, Error>) {
            self.generation = generation
            self.task = task
        }
    }
    private var prepareTasks: [String: PrepareBox] = [:]
    /// 每键 generation：reset/reload 时递增，旧 prepare 完成后发现代次已变
    /// 就 dispose 自己、不写回池子，避免重置后被僵尸 prepare 复活。
    private var generations: [String: Int] = [:]
    /// LRU：最近取用时间（单调计数，不受系统时钟影响），全局封顶时先淘汰最久未用的。
    private var runtimeLastUsed: [String: Int] = [:]
    private var useCounter = 0
    /// 毒化重建防抖：记录每键近期的毒化重建时刻，短时反复超时就先报错、不再建新 WebView。
    private var poisonRebuilds: [String: [Date]] = [:]
    /// 全局 runtime 上限：搜索并发 8 源（content 组）+ 阅读 6 组仍有余量；
    /// 超限按 LRU 淘汰空闲者（忙/在途 prepare/刚取用的不淘汰）。
    private static let maxPooledRuntimes = 18
    /// 毒化防抖窗口与上限：60 秒内同一 lane 毒化重建超过 3 次先拒绝重建。
    private static let poisonWindowSeconds: Double = 60
    private static let poisonRebuildLimit = 3
    private var searchTask: Task<Void, Never>?
    private let enabledKey = "offline.enabledSources"
    private let healthKey = "offline.sourceHealth"
    private let orderKey = "offline.sourceOrder"
    private let invalidKey = "offline.invalidSources"

    private struct Health: Codable {
        var ok = 0
        var fail = 0
        var lastOk: Double = 0
        var lastFail: Double = 0
    }

    private init() {
        invalidIDs = Set(UserDefaults.standard.stringArray(forKey: invalidKey) ?? [])
        load()
    }

    var enabledSources: [OfflineSource] {
        sources.filter { enabledIDs.contains($0.id) }
    }

    var executableSources: [OfflineSource] {
        enabledSources.filter(\.isExecutable)
    }

    func isEnabled(_ source: OfflineSource) -> Bool {
        enabledIDs.contains(source.id)
    }

    func setEnabled(_ source: OfflineSource, enabled: Bool) {
        if enabled {
            enabledIDs.insert(source.id)
        } else {
            enabledIDs.remove(source.id)
        }
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    func enableAllExecutable() {
        for source in sources where source.isExecutable {
            enabledIDs.insert(source.id)
        }
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    func enable(urls: [String]) {
        let valid = Set(sources.map(\.id))
        for url in urls where valid.contains(url) {
            enabledIDs.insert(url)
        }
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    /// 池键：sourceID|lane（sourceID 本身含 "|" 时靠最后一个 "|" 切 lane，见 lane(ofKey:)）。
    private func poolKey(_ sourceID: String, _ lane: OfflineRuntimeLane) -> String {
        "\(sourceID)|\(lane.rawValue)"
    }

    private func lane(ofKey key: String) -> OfflineRuntimeLane? {
        guard let separator = key.lastIndex(of: "|") else { return nil }
        return OfflineRuntimeLane(rawValue: String(key[key.index(after: separator)...]))
    }

    private func touch(_ key: String) {
        useCounter += 1
        runtimeLastUsed[key] = useCounter
    }

    /// 重置该源全部 lane（换线路/密钥提示/登录态变化时用）。
    /// 在途 prepare 不取消（JS 加载取消不可靠），靠 generation 让它完成后自毁、不写回。
    func resetRuntime(_ sourceID: String) {
        for lane in OfflineRuntimeLane.allCases {
            resetRuntime(sourceID, lane: lane)
        }
        // 显式重置视为人工干预，清掉毒化防抖计数，不让防抖挡住手动恢复。
        for lane in OfflineRuntimeLane.allCases {
            poisonRebuilds.removeValue(forKey: poolKey(sourceID, lane))
        }
    }

    /// 只重置单个 lane，其它组不受影响（组间隔离）。
    func resetRuntime(_ sourceID: String, lane: OfflineRuntimeLane) {
        let key = poolKey(sourceID, lane)
        generations[key, default: 0] += 1
        prepareTasks.removeValue(forKey: key)
        runtimeLastUsed.removeValue(forKey: key)
        if let runtime = runtimes.removeValue(forKey: key) {
            runtime.dispose()
        }
    }

    /// 空闲回收：dispose 不在 keeping 里的 lane（默认只保留 content 组），
    /// 毒化的连 keeping 里的一并回收（僵尸不留池）；忙碌或 prepare 在途的跳过，
    /// 等下次回收。回收后仍超全局上限时再按 LRU 淘汰最久未用的空闲者，
    /// 但最近取用的那个 content（当前章）保留。
    func disposeIdleRuntimes(keeping: Set<OfflineRuntimeLane> = [.content]) {
        for (key, runtime) in Array(runtimes) {
            let lane = lane(ofKey: key)
            let shouldDispose = runtime.isPoisoned || !(lane.map { keeping.contains($0) } ?? false)
            guard shouldDispose else { continue }
            guard prepareTasks[key] == nil else { continue }
            // 毒化僵尸即使忙也直接隔离；正常忙碌的等它跑完、下次再回收。
            guard runtime.isPoisoned || !runtime.isBusy else { continue }
            generations[key, default: 0] += 1
            runtimes.removeValue(forKey: key)
            runtimeLastUsed.removeValue(forKey: key)
            // 毒化回收也计入防抖，避免靠 disposeIdle 绕过重建上限。
            if runtime.isPoisoned { recordPoisonDisposal(key: key) }
            runtime.dispose()
        }
        enforceGlobalCap(protecting: nil)
    }

    /// 全局封顶：超限时按 LRU 淘汰空闲 runtime，先非 content 组、后 content 组；
    /// protecting（刚建好的）与忙碌/prepare 在途的不淘汰，宁可暂时超限也不误杀在途调用。
    private func enforceGlobalCap(protecting protectedKey: String?) {
        guard runtimes.count > Self.maxPooledRuntimes else { return }
        let candidates = runtimes.keys
            .filter { key in
                key != protectedKey
                    && prepareTasks[key] == nil
                    && !(runtimes[key]?.isBusy ?? false)
            }
            .sorted { lhs, rhs in
                let lhsContent = lane(ofKey: lhs) == .content
                let rhsContent = lane(ofKey: rhs) == .content
                if lhsContent != rhsContent { return !lhsContent }
                return (runtimeLastUsed[lhs] ?? 0) < (runtimeLastUsed[rhs] ?? 0)
            }
        for key in candidates {
            guard runtimes.count > Self.maxPooledRuntimes else { break }
            generations[key, default: 0] += 1
            if let runtime = runtimes.removeValue(forKey: key) {
                runtimeLastUsed.removeValue(forKey: key)
                if runtime.isPoisoned { recordPoisonDisposal(key: key) }
                runtime.dispose()
            }
        }
    }

    func reload() {
        // 全部键递增 generation：在途 prepare 完成后自毁、不写回新池子。
        for key in Set(runtimes.keys).union(prepareTasks.keys) {
            generations[key, default: 0] += 1
        }
        runtimes.values.forEach { $0.dispose() }
        runtimes.removeAll()
        prepareTasks.removeAll()
        runtimeLastUsed.removeAll()
        poisonRebuilds.removeAll()
        load()
        let ids = Set(sources.map(\.id))
        invalidIDs = invalidIDs.filter { ids.contains($0) }
        UserDefaults.standard.set(Array(invalidIDs), forKey: invalidKey)
    }

    private func load() {
        var found: [String: OfflineSource] = [:]
        for file in LocalSourcesStore.shared.files {
            let url = LocalSourcesStore.shared.fileURL(for: file)
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            for object in Self.flatten(json) {
                guard let dict = object as? [String: Any] else { continue }
                let sourceUrl = Self.string(dict["bookSourceUrl"])
                guard !sourceUrl.isEmpty else { continue }
                let raw = (try? JSONSerialization.data(withJSONObject: dict))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let runtime = dict["_runtime"] as? [String: Any]
                let rewriteList = (runtime?["rewrites"] as? [[String: Any]] ?? []).compactMap { item -> String? in
                    let from = Self.string(item["from"])
                    let to = Self.string(item["to"])
                    return from.isEmpty || to.isEmpty ? nil : "\(from)=>\(to)"
                }
                let source = OfflineSource(
                    bookSourceUrl: sourceUrl,
                    name: Self.string(dict["bookSourceName"]).isEmpty ? "未命名书源" : Self.string(dict["bookSourceName"]),
                    group: Self.string(dict["bookSourceGroup"]),
                    html: Self.string(dict["html"]),
                    searchUrl: Self.string(dict["searchUrl"]),
                    loginUrl: Self.string(dict["loginUrl"]),
                    rawJSON: raw,
                    rewrites: rewriteList,
                    fileID: file.id,
                    fileName: file.name
                )
                found[source.bookSourceUrl] = source
            }
        }
        sources = found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if let stored = UserDefaults.standard.array(forKey: enabledKey) as? [String] {
            enabledIDs = Set(stored)
        } else {
            enabledIDs = Set(sources.filter(\.isExecutable).map(\.id))
        }
        // 老版本可能留下空的 enabledIDs；有可执行书源时至少恢复全部，避免搜索永远 0 结果。
        if enabledIDs.isEmpty {
            enabledIDs = Set(sources.filter(\.isExecutable).map(\.id))
        }
        // 新导入的书源自动启用；用户手动关掉的不会被重新打开
        let seenKey = "offline.seenSources"
        var seen = Set(UserDefaults.standard.array(forKey: seenKey) as? [String] ?? [])
        for source in sources where source.isExecutable && !seen.contains(source.id) {
            enabledIDs.insert(source.id)
            seen.insert(source.id)
        }
        UserDefaults.standard.set(Array(seen), forKey: seenKey)
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    private static func flatten(_ json: Any) -> [Any] {
        if let array = json as? [Any] { return array }
        if let dict = json as? [String: Any] {
            if let sources = dict["sources"] as? [Any] { return sources }
            if dict["bookSourceUrl"] != nil { return [dict] }
        }
        return []
    }

    static func string(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    // MARK: - 搜索

    private struct SearchOutcome {
        let source: OfflineSource
        let books: [OfflineSearchBook]
        let error: String?
    }

    /// 并行搜索：最多 concurrency 个书源同时跑，谁先出结果谁先回调。
    func searchStreaming(
        _ keyword: String,
        group: String? = nil,
        sourceID: String? = nil,
        sourceIDs: [String] = [],
        concurrency: Int = 8,
        timeoutSeconds: Double = 30,
        onBooks: @escaping ([OfflineSearchBook]) -> Void,
        onError: @escaping (String) -> Void,
        onEnd: @escaping () -> Void
    ) {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let sources = executableSources.filter { source in
            // 需要密钥但没填的源直接跳过，不阻塞其它源。
            if source.requiresKey, OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
                return false
            }
            if !sourceIDs.isEmpty {
                return sourceIDs.contains(source.bookSourceUrl)
            }
            if let sourceID, !sourceID.isEmpty {
                return source.bookSourceUrl == sourceID
            }
            guard let group, !group.isEmpty else { return true }
            if group == "__none__" { return source.group.isEmpty }
            return source.group == group
        }
        guard !word.isEmpty else {
            onEnd()
            return
        }
        let ordered = sources.sorted { healthScore($0) > healthScore($1) }
        guard !ordered.isEmpty else {
            // 和后端一致：需要密钥又没填的源不弹窗打断搜索，只在真的搜不了时提示一次。
            if executableSources.contains(where: {
                $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
            }) {
                onError("选中的书源需要密钥，已自动跳过；到「书源管理」填写密钥后即可搜索")
            } else {
                onError("没有已启用的可执行书源，请到「书源与订阅」启用书源")
            }
            onEnd()
            return
        }
        // 与后端 SSE 一致：没有显式范围时最多 300 个源；显式批次/分组/书源时不截断。
        let explicitScope = !sourceIDs.isEmpty || !(sourceID ?? "").isEmpty || !(group ?? "").isEmpty
        let limited = explicitScope ? ordered : Array(ordered.prefix(300))
        searchTask?.cancel()
        searchTask = Task { @MainActor in
            await withTaskGroup(of: SearchOutcome.self) { group in
                var next = 0
                let workers = max(1, min(concurrency, limited.count))
                for _ in 0..<workers {
                    let source = limited[next]
                    next += 1
                    group.addTask { @MainActor in
                        await self.searchOneTimed(source, word: word, seconds: timeoutSeconds)
                    }
                }
                while let outcome = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if !outcome.books.isEmpty { onBooks(outcome.books) }
                    if let error = outcome.error { onError(error) }
                    recordHealth(outcome.source, success: outcome.error == nil && !outcome.books.isEmpty)
                    if next < limited.count {
                        let source = limited[next]
                        next += 1
                        group.addTask { @MainActor in
                            await self.searchOne(source, word: word)
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            onEnd()
        }
    }

    /// 手动停止本地多源搜索；已出的结果由界面保留。
    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
    }

    func savedOrderIndex(_ id: String) -> Int {
        let list = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        return list.firstIndex(of: id) ?? Int.max
    }

    func saveOrder(_ urls: [String]) {
        UserDefaults.standard.set(urls, forKey: orderKey)
    }

    func orderedSources(in list: [OfflineSource]) -> [OfflineSource] {
        let order = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        let index = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return list.sorted {
            let lhs = index[$0.id] ?? Int.max
            let rhs = index[$1.id] ?? Int.max
            if lhs != rhs { return lhs < rhs }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func healthMap() -> [String: Health] {
        guard let data = UserDefaults.standard.data(forKey: healthKey),
              let map = try? JSONDecoder().decode([String: Health].self, from: data) else { return [:] }
        return map
    }

    private func saveHealth(_ map: [String: Health]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: healthKey)
        }
    }

    private func recordHealth(_ source: OfflineSource, success: Bool) {
        var map = healthMap()
        var item = map[source.id] ?? Health()
        if success {
            item.ok += 1
            item.lastOk = Date().timeIntervalSince1970
        } else {
            item.fail += 1
            item.lastFail = Date().timeIntervalSince1970
        }
        map[source.id] = item
        saveHealth(map)
    }

    private func healthScore(_ source: OfflineSource) -> Double {
        let item = healthMap()[source.id] ?? Health()
        let recent = item.lastOk > 0 ? max(0, 7 * 86400 - (Date().timeIntervalSince1970 - item.lastOk)) / 86400 : 0
        return Double(item.ok) * 2 - Double(item.fail) * 3 + recent
    }

    /// 单源超时，和服务端 SSE 的 30 秒/源一致。
    private func searchOneTimed(_ source: OfflineSource, word: String, seconds: Double) async -> SearchOutcome {
        await withTaskGroup(of: SearchOutcome?.self) { group in
            group.addTask { await self.searchOne(source, word: word) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(3, seconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? SearchOutcome(
                source: source,
                books: [],
                error: "\(source.name)：搜索超时（\(Int(seconds)) 秒）"
            )
        }
    }

    /// 曾经失败、从未成功过的源，供“清理失效书源”使用。
    /// 与后端一致：只返回被“检测并标记失效”的书源。
    func invalidSources() -> [OfflineSource] {
        sources.filter { invalidIDs.contains($0.id) }
    }

    private func searchOne(_ source: OfflineSource, word: String) async -> SearchOutcome {
        if source.requiresKey,
           OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
            return SearchOutcome(
                source: source,
                books: [],
                error: "\(source.name)：需要先填写书源密钥"
            )
        }
        do {
            // JSON API 规则源走原生 HTTP，比每次启动 WKWebView 快很多；HTML/@js 仍回落 WebView。
            if source.isRuleSource,
               let nativeBooks = await NativeRuleSearch.search(source: source, keyword: word),
               !nativeBooks.isEmpty {
                return SearchOutcome(source: source, books: await SourceModuleEngine.transformBookList(books: nativeBooks, operation: .search, sourceID: source.id), error: nil)
            }
            if source.isRuleSource,
               let htmlBooks = await NativeHTMLSearch.search(source: source, keyword: word),
               !htmlBooks.isEmpty {
                return SearchOutcome(source: source, books: await SourceModuleEngine.transformBookList(books: htmlBooks, operation: .search, sourceID: source.id), error: nil)
            }
            let runtime = try await runtime(for: source)
            let value = try await runtime.search(word, page: 1)
            let books = value.compactMap { makeBook($0, source: source) }
            return SearchOutcome(source: source, books: await SourceModuleEngine.transformBookList(books: books, operation: .search, sourceID: source.id), error: nil)
        } catch {
            var message = error.localizedDescription
            if message.contains("暂不支持") || message.contains("需要同步网络") {
                message += "（本地引擎暂不支持该能力，可改用后端模式）"
            }
            return SearchOutcome(
                source: source,
                books: [],
                error: "\(source.name)：\(message)"
            )
        }
    }

    /// 单源检测：返回结果数量或错误。
    func isInvalid(_ source: OfflineSource) -> Bool { invalidIDs.contains(source.id) }

    func setInvalid(_ source: OfflineSource, _ value: Bool) {
        if value { invalidIDs.insert(source.id) } else { invalidIDs.remove(source.id) }
        UserDefaults.standard.set(Array(invalidIDs), forKey: invalidKey)
    }

    func testSource(_ source: OfflineSource, keyword: String, markInvalid: Bool = false) async -> (count: Int, error: String?) {
        if source.requiresKey, OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
            return (0, "需要先填写书源密钥")
        }
        do {
            if source.isRuleSource,
               let native = await NativeRuleSearch.search(source: source, keyword: keyword),
               !native.isEmpty {
                return (native.count, nil)
            }
            let runtime = try await runtime(for: source)
            let value = try await runtime.search(keyword, page: 1)
            recordHealth(source, success: !value.isEmpty)
            if markInvalid { setInvalid(source, false) }
            return (value.count, nil)
        } catch {
            if markInvalid { setInvalid(source, true) }
            return (0, error.localizedDescription)
        }
    }

    func search(_ keyword: String) async -> (results: [OfflineSearchBook], errors: [String]) {
        var results: [OfflineSearchBook] = []
        var errors: [String] = []
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return ([], []) }

        for source in executableSources {
            if source.requiresKey,
               OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
                errors.append("\(source.name)：需要先填写书源密钥")
                continue
            }
            do {
                let runtime = try await runtime(for: source)
                let value = try await runtime.search(word, page: 1)
                for object in value {
                    if let book = makeBook(object, source: source) {
                        results.append(book)
                    }
                }
            } catch {
                errors.append("\(source.name)：\(error.localizedDescription)")
            }
        }
        return (results, errors)
    }

    /// 按组取 runtime：同 lane 复用同一个（组内串行），不同 lane 各建一个
    /// （组间并行）；共享登录/Cookie/vars/cache，JS 堆状态不跨组共享。
    /// 毒化（超时僵尸）或已被外部 dispose 的不还池：先 dispose 再重建，
    /// 短时反复毒化触发防抖报错，避免 WKWebView 建了又僵的风暴。
    func runtime(
        for source: OfflineSource,
        lane: OfflineRuntimeLane = .content
    ) async throws -> any OfflineBookRuntime {
        let key = poolKey(source.id, lane)
        if let existing = runtimes[key] {
            if existing.isReady, !existing.isPoisoned {
                touch(key)
                return existing
            }
            // 僵尸/失效 runtime 不还池：移出并 dispose，下面走重建。
            let wasPoisoned = existing.isPoisoned
            runtimes.removeValue(forKey: key)
            runtimeLastUsed.removeValue(forKey: key)
            generations[key, default: 0] += 1
            existing.dispose()
            if wasPoisoned {
                try checkPoisonRebuildBudget(key: key, source: source, lane: lane)
            }
        }
        // prepare 在途去重：同 lane 并发只建一个，后来者等同一任务的结果。
        if let inFlight = prepareTasks[key] {
            let runtime = try await inFlight.task.value
            // 等待期间被 reset 过：旧 prepare 已自毁，这里拿到的是失效品，报错让调用方重取。
            guard generations[key, default: 0] == inFlight.generation,
                  runtime.isReady, !runtime.isPoisoned else {
                throw LocalLibraryError.message("书源运行时已被重置，请重试")
            }
            touch(key)
            return runtime
        }
        // 毒化防抖冷却期内不新建（防抖报错后立刻重试也挡住，窗口滑过自动恢复）。
        try enforcePoisonCooldown(key: key, lane: lane)
        let runtime: any OfflineBookRuntime
        if source.isWebViewSource {
            runtime = try WebSourceRuntime(source: source)
        } else if source.isRuleSource {
            runtime = try RuleSourceRuntime(source: source)
        } else {
            throw LocalLibraryError.message("这个书源既没有 html 也没有 searchUrl，无法执行")
        }
        let generation = generations[key, default: 0]
        let box = PrepareBox(
            generation: generation,
            task: Task<any OfflineBookRuntime, Error> { @MainActor in
                try await runtime.prepare()
                return runtime
            }
        )
        prepareTasks[key] = box
        do {
            let prepared = try await box.task.value
            if prepareTasks[key] === box {
                prepareTasks.removeValue(forKey: key)
            }
            // reset/reload 后旧 prepare 写回防护：代次已变就 dispose、不入池，
            // 并报错让调用方按新代次重取，不把失效 runtime 交出去。
            guard generations[key, default: 0] == generation else {
                prepared.dispose()
                throw LocalLibraryError.message("书源运行时已被重置，请重试")
            }
            runtimes[key] = prepared
            touch(key)
            enforceGlobalCap(protecting: key)
            return prepared
        } catch {
            if prepareTasks[key] === box {
                prepareTasks.removeValue(forKey: key)
            }
            // prepare 失败不缓存坏 runtime；已 dispose 的重复 dispose 无害。
            runtime.dispose()
            throw error
        }
    }

    /// 毒化重建防抖：窗口内重建次数超限就报错（调用方回退后端/稍后重试），
    /// 窗口滑过后自动恢复；resetRuntime 显式重置会清计数。
    private func checkPoisonRebuildBudget(
        key: String,
        source: OfflineSource,
        lane: OfflineRuntimeLane
    ) throws {
        let recent = recordPoisonDisposal(key: key)
        if recent.count > Self.poisonRebuildLimit {
            Diagnostics.shared.record(
                "SOURCE",
                "书源 \(source.name) \(lane.rawValue) 组反复超时僵尸，暂停重建防抖"
            )
            throw LocalLibraryError.message(
                "书源 \(lane.rawValue) 组反复超时，已暂停重建，请稍后重试"
            )
        }
    }

    /// 记录一次毒化隔离（取用时重建/disposeIdle 回收/超限淘汰都算），返回窗口内次数。
    @discardableResult
    private func recordPoisonDisposal(key: String) -> [Date] {
        let now = Date()
        var recent = (poisonRebuilds[key] ?? []).filter {
            now.timeIntervalSince($0) < Self.poisonWindowSeconds
        }
        recent.append(now)
        poisonRebuilds[key] = recent
        return recent
    }

    /// 毒化防抖冷却：超限后 15 秒内拒绝新建 runtime，之后放行一次试探重建；
    /// 若又毒化，checkPoisonRebuildBudget 会再次触发冷却。
    private func enforcePoisonCooldown(
        key: String,
        lane: OfflineRuntimeLane
    ) throws {
        let now = Date()
        let recent = (poisonRebuilds[key] ?? []).filter {
            now.timeIntervalSince($0) < Self.poisonWindowSeconds
        }
        guard recent.count > Self.poisonRebuildLimit,
              let last = recent.last,
              now.timeIntervalSince(last) < 15 else { return }
        throw LocalLibraryError.message(
            "书源 \(lane.rawValue) 组反复超时，已暂停重建，请稍后重试"
        )
    }

    func runtime(
        forBook book: OfflineSearchBook,
        lane: OfflineRuntimeLane = .content
    ) async throws -> any OfflineBookRuntime {
        guard let source = sources.first(where: { $0.id == book.sourceID }) else {
            throw LocalLibraryError.message("书源已不存在，请重新导入")
        }
        return try await runtime(for: source, lane: lane)
    }

    func chapters(for book: OfflineSearchBook, runtime: any OfflineBookRuntime) async throws -> [OfflineChapter] {
        var tocUrl = book.tocUrl
        if tocUrl.isEmpty {
            let info = try? await runtime.info(book.bookUrl)
            if let dict = info as? [String: Any] {
                tocUrl = Self.string(dict["tocUrl"])
            }
        }
        if tocUrl.isEmpty { tocUrl = book.bookUrl }
        return try await runtime.chapters(tocUrl: tocUrl)
    }

    private func makeBook(_ value: Any, source: OfflineSource) -> OfflineSearchBook? {
        guard let dict = value as? [String: Any] else { return nil }
        let name = firstString(dict, ["name", "bookName", "title"])
        let rawURL = firstString(dict, ["bookUrl", "url", "bookurl"])
        guard !name.isEmpty, !rawURL.isEmpty else { return nil }
        let bookURL = resolve(rawURL, base: source.bookSourceUrl)
        return OfflineSearchBook(
            name: name,
            author: firstString(dict, ["author", "authorName"]),
            bookUrl: bookURL,
            tocUrl: resolve(firstString(dict, ["tocUrl", "toc"]), base: source.bookSourceUrl),
            coverUrl: resolve(firstString(dict, ["coverUrl", "cover", "img"]), base: source.bookSourceUrl),
            intro: firstString(dict, ["intro", "desc", "description"]),
            kind: firstString(dict, ["kind", "category", "class"]),
            lastChapter: firstString(dict, ["lastChapter", "latestChapter", "latestChapterTitle", "lastChapterName"]),
            sourceID: source.id,
            sourceName: source.name,
            referer: Self.referer(for: source),
            mediaType: source.mediaType
        )
    }

    private static func referer(for source: OfflineSource) -> String {
        guard let url = URL(string: source.bookSourceUrl),
              let scheme = url.scheme,
              let host = url.host else { return "" }
        return "\(scheme)://\(host)/"
    }

    private func firstString(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }

    func resolve(_ raw: String, base: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        if raw.hasPrefix("//") { return "https:" + raw }
        guard let baseURL = URL(string: base) else { return raw }
        return URL(string: raw, relativeTo: baseURL)?.absoluteString ?? raw
    }

    /// 把 JS 返回的目录数组统一成 OfflineChapter。
    static func mapChapters(_ value: Any?, base: String) -> [OfflineChapter] {
        var list: [Any] = []
        if let array = value as? [Any] {
            list = array
        } else if let text = value as? String,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            list = json
        }
        return list.enumerated().compactMap { offset, item in
            guard let dict = item as? [String: Any] else { return nil }
            let title = Self.string(dict["name"]).isEmpty
                ? (Self.string(dict["title"]).isEmpty ? "第 \(offset + 1) 章" : Self.string(dict["title"]))
                : Self.string(dict["name"])
            let raw = Self.string(dict["url"]).isEmpty
                ? (Self.string(dict["chapterUrl"]).isEmpty ? Self.string(dict["chapterId"]) : Self.string(dict["chapterUrl"]))
                : Self.string(dict["url"])
            guard !raw.isEmpty else { return nil }
            let index = (dict["index"] as? Int) ?? offset
            let resolved = raw.hasPrefix("http") ? raw : (URL(string: raw, relativeTo: URL(string: base))?.absoluteString ?? raw)
            return OfflineChapter(index: index, title: title, url: resolved)
        }
    }

    /// 把 JS 返回的搜索结果统一成数组。
    static func mapResults(_ value: Any?) -> [Any] {
        if let array = value as? [Any] { return array }
        if let dict = value as? [String: Any] {
            for key in ["list", "books", "data"] {
                if let array = dict[key] as? [Any] { return array }
            }
        }
        if let text = value as? String,
           let data = text.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            return Self.mapResults(json)
        }
        return []
    }
}
