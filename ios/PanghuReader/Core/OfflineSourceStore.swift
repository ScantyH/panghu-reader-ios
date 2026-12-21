import Foundation
import CommonCrypto
import CryptoKit
import WebKit

/// 导入的书源。三种执行方式：
/// - 带 `html`：WebView 源，在 App 内离屏 WKWebView 里跑书源 JS
/// - 只有 `searchUrl`/规则：规则源，在 WKWebView 里跑 rules-engine.js（CSS/XPath/JSON/正则/JS）
/// - Cay Source v1（`cay://...`）：孤岛源，在 App 内用 `CaySourceEngine` 原生执行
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
    var isCaySource: Bool {
        bookSourceUrl.hasPrefix("cay://")
            || (rawDictionary?["sourceFormat"] as? String)?.lowercased() == "cay"
    }
    var isWebViewSource: Bool { !isCaySource && !html.isEmpty }
    var isRuleSource: Bool { !isCaySource && html.isEmpty && !searchUrl.isEmpty }
    var isExecutable: Bool { isCaySource || isWebViewSource || isRuleSource }

    var rawDictionary: [String: Any]? {
        guard let data = rawJSON.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Cay 源自带 `enabled`；旧两类源没有这个约定，仍按统一 enabledIDs 处理。
    var isEnabledByDefault: Bool {
        guard let dict = rawDictionary, let value = dict["enabled"] else { return true }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String {
            return !["false", "0", "no", "off"].contains(text.lowercased())
        }
        return true
    }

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
        if isCaySource { return false }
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
    /// 健康检查：JS 还活着且运行时对象就绪返回 true；挂死/僵尸返回 false，
    /// Store 取用时据此毒化重建，不把僵尸交出去。忙碌时 Store 跳过检查。
    func healthCheck() async -> Bool
    /// 双引擎同步脚本：纯脚本/解密类操作走 JavaScriptCore 同步桥
    /// （SyncScriptHost），`var x = cay.crypto.md5('...')`、
    /// `java.ajax(url)` 同步拿值，也可 async/await cay.http.*；
    /// 后台求值不堵主线程。DOM/CSS/XPath 与网页脚本不在此列，
    /// 仍走各自 WKWebView 的 search/info/chapters/content。
    /// bindings 注入为全局变量（result/src/key/page 等），baseUrl
    /// 缺省为书源地址。超时抛明确错误，同步宿主放弃该 JSContext
    /// 代际、下次求值自动重建（含 jsLib 重载），不毒化 WK lane
    /// （页面 JS 堆/段落映射不受同步脚本死循环牵连）。
    func evaluateSyncScript(
        _ script: String, bindings: [String: Any], timeoutSeconds: Double
    ) async throws -> Any?
    /// 本 runtime 连续超时次数（成功调用清零），供诊断与熔断参考。
    var consecutiveTimeouts: Int { get }
}

extension OfflineBookRuntime {
    var isPoisoned: Bool { false }
    var isBusy: Bool { false }
    var consecutiveTimeouts: Int { 0 }
    func refreshSharedState() async {}
    func markPoisoned() {}
    func healthCheck() async -> Bool { isReady && !isPoisoned }
    func evaluateSyncScript(
        _ script: String, bindings: [String: Any], timeoutSeconds: Double
    ) async throws -> Any? {
        throw LocalLibraryError.message("该运行时不支持同步脚本（双引擎同步桥未接入）")
    }
}

/// runtime 成功完成一次调用后广播（object 为 runtime 本身），Store 据此
/// 清该 lane 的连续超时熔断计数。成功才清、重建不算成功，防熔断被绕过。
extension Notification.Name {
    static let phSourceRuntimeCallSucceeded =
        Notification.Name("ph.sourceRuntimeCallSucceeded")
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

/// WK JS 求值超时错误：与普通 JS 异常区分，调用方据此毒化 lane
/// （页面 JS 疑似死循环），普通异常只降级不毒化。
struct OfflineWKTimeoutError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// WKWebView JS 求值真超时：evaluateJavaScript/callAsyncJavaScript
/// 本身无超时，页面死循环时永不返回。竞速超时立刻返回明确错误，
/// 底层 JS 继续在 Web 进程跑（不卡主线程/UI），调用方毒化 lane
/// 后 dispose 重建，用户无感。所有 prepare/refresh/health 求值
/// 都应走这里，不留无超时 await 点堵串行闸。
@MainActor
enum OfflineWKTimeout {
    static func evaluate(
        _ webView: WKWebView, _ script: String, seconds: Double
    ) async throws -> Any? {
        let outcome = OfflineRuntimeCallOutcome()
        let work = Task<Void, Never> { @MainActor in
            do {
                outcome.value = try await webView.evaluateJavaScript(script)
            } catch {
                outcome.error = error.localizedDescription
            }
        }
        let race = await OfflineRuntimeTimeout.race(seconds: seconds, work: work)
        if race.timedOut {
            throw OfflineWKTimeoutError(
                message: "页面脚本求值超时（\(Int(seconds)) 秒），疑似死循环，已隔离该书源运行时")
        }
        if let error = outcome.error {
            throw LocalLibraryError.message(error)
        }
        return outcome.value
    }

    static func callAsync(
        _ webView: WKWebView, _ script: String,
        arguments: [String: Any], seconds: Double
    ) async throws -> Any? {
        let outcome = OfflineRuntimeCallOutcome()
        let work = Task<Void, Never> { @MainActor in
            do {
                outcome.value = try await webView.callAsyncJavaScript(
                    script, arguments: arguments, in: nil, contentWorld: .page)
            } catch {
                outcome.error = error.localizedDescription
            }
        }
        let race = await OfflineRuntimeTimeout.race(seconds: seconds, work: work)
        if race.timedOut {
            throw OfflineWKTimeoutError(
                message: "页面脚本调用超时（\(Int(seconds)) 秒），疑似死循环，已隔离该书源运行时")
        }
        if let error = outcome.error {
            throw LocalLibraryError.message(error)
        }
        return outcome.value
    }
}

/// WK prompt 同步桥：页面 JS 调 prompt(魔术字, JSON 载荷) 时挂起，
/// 原生在后台线程经 SyncScriptHost.performSyncCall 同步分发
/// （crypto/变量/缓存/Cookie/同步网络），算完回主线程 completion
/// 把 JSON 信封交回 JS，JS 同步拿到值。主线程全程不堵、UI 不卡；
/// 页面 JS 挂起期间 lane 调用超时毒化/dispose 时 failPending 立刻
/// 以错误信封解挂，completion 保证只调一次（WebKit 硬要求）。
/// 非魔术 prompt/alert/confirm 由 runtime 直接回空，保持旧口径
/// 不弹 UI。单次同步调用看门狗 45 秒（同步网络本身封顶 30 秒），
/// 超时以错误信封解挂，迟到结果丢弃。
@MainActor
final class OfflineSyncPromptBridge {
    static let magic = "__PH_SYNC_HOST_V1__"

    private let host: SyncScriptHost
    private var pending: [Int: PromptGate] = [:]
    private var nextID = 0

    init(host: SyncScriptHost) {
        self.host = host
    }

    /// 处理一个 prompt 调用；是同步桥魔术字返回 true（completion
    /// 将被恰好调用一次），否则返回 false 交 runtime 回空。
    func handle(
        prompt: String, defaultText: String?,
        completion: @escaping (String?) -> Void
    ) -> Bool {
        guard prompt == Self.magic else { return false }
        guard let payload = defaultText,
              let data = payload.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = dict["name"] as? String else {
            completion(Self.envelope(error: "同步宿主载荷无效"))
            return true
        }
        let args = dict["args"] as? [Any] ?? []
        nextID += 1
        let id = nextID
        let gate = PromptGate(completion: completion)
        pending[id] = gate
        let host = self.host
        // 看门狗：后台分发 45 秒未回就以错误解挂 JS，不无限挂起页面。
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + 45
        ) { [weak self] in
            Task { @MainActor in
                guard let self, self.pending[id] === gate else { return }
                self.pending.removeValue(forKey: id)
                gate.complete(Self.envelope(
                    error: "同步宿主调用超时（45 秒）：\(name)"))
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = host.performSyncCall(name: name, args: args)
            let text = Self.envelope(result: result)
            Task { @MainActor [weak self] in
                guard let self, self.pending[id] === gate else {
                    // 已被毒化/dispose/看门狗解挂，迟到结果丢弃，
                    // completion 已恰好调用一次，不重复调。
                    return
                }
                self.pending.removeValue(forKey: id)
                gate.complete(text)
            }
        }
        return true
    }

    /// lane 毒化/dispose 时解挂全部在途同步调用（错误信封），
    /// 页面 JS 立刻抛错退出，不挂在 prompt 上等网络/看门狗。
    func failPending(reason: String) {
        let gates = Array(pending.values)
        pending.removeAll()
        let text = Self.envelope(error: reason)
        for gate in gates {
            gate.complete(text)
        }
    }

    var pendingCount: Int { pending.count }

    /// completion 只调一次的闸（毒化/看门狗/正常完成竞速）。
    private final class PromptGate {
        private var completion: ((String?) -> Void)?
        private let gateLock = NSLock()
        init(completion: @escaping (String?) -> Void) {
            self.completion = completion
        }
        func complete(_ text: String?) {
            gateLock.lock()
            let pending = completion
            completion = nil
            gateLock.unlock()
            // WebKit completion 要求主线程调用。
            if Thread.isMainThread {
                pending?(text)
            } else {
                DispatchQueue.main.async { pending?(text) }
            }
        }
    }

    /// 结果信封：{"ok":true,"value":…} / {"ok":false,"error":…}。
    /// performSyncCall 的 ["__error": …] 口径在这里转成 error 信封，
    /// JS shim 同步 throw，脚本 try/catch 可接。
    private nonisolated static func envelope(result: Any?) -> String {
        if let dict = result as? [String: Any],
           let error = dict["__error"] as? String {
            return envelope(error: error)
        }
        let value: Any = result ?? NSNull()
        let payload: [String: Any] = ["ok": true, "value": value]
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return envelope(error: "同步宿主返回值不可序列化")
    }

    private nonisolated static func envelope(error: String) -> String {
        let payload: [String: Any] = ["ok": false, "error": error]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "{\"ok\":false,\"error\":\"同步宿主调用失败\"}"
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
    /// 连续超时熔断（目标7）：同一 lane 连续毒化达阈值且中间无成功调用，
    /// 熔断打开一段时间拒绝重建（防僵尸风暴+无谓耗电）；成功调用清零。
    /// 与 poisonRebuilds 的时间窗防抖互补：熔断看“连续”，防抖看“密集”。
    private var laneConsecutivePoisons: [String: Int] = [:]
    private var laneCircuitOpenUntil: [String: Date] = [:]
    private static let circuitPoisonThreshold = 3
    private static let circuitOpenSeconds: Double = 60
    /// 健康检查在途集合：同 lane 并发取用只探活一次，其余乐观复用。
    private var healthCheckingKeys: Set<String> = []
    /// 健康检查节流：同 lane 30 秒内只探活一次，避免每次取用都加 JS 往返。
    private var lastHealthCheckAt: [String: Date] = [:]
    /// runtime 身份 → 池键：成功广播靠 object 身份定位 lane 清熔断。
    private var runtimeKeys: [ObjectIdentifier: String] = [:]
    /// 密钥重拉单飞与冷却（目标10）：同源并发只拉一次，失败后冷却防刷后端。
    private var keyRefreshTasks: [String: Task<Bool, Never>] = [:]
    private var keyRefreshLastAttempt: [String: Date] = [:]
    private static let keyRefreshCooldownSeconds: Double = 60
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
        // 成功调用清熔断；登录成功刷新各 lane 共享状态；
        // 密钥失效广播触发重拉（markKeyInvalid 的调用方不用自己拉）。
        let center = NotificationCenter.default
        center.addObserver(forName: .phSourceRuntimeCallSucceeded, object: nil, queue: .main) { [weak self] note in
            guard let runtime = note.object as? AnyObject else { return }
            let identity = ObjectIdentifier(runtime)
            Task { @MainActor in
                guard let self, let key = self.runtimeKeys[identity] else { return }
                self.laneConsecutivePoisons[key] = 0
                self.laneCircuitOpenUntil.removeValue(forKey: key)
            }
        }
        center.addObserver(forName: .phSourceLoginSucceeded, object: nil, queue: .main) { [weak self] note in
            guard let self, let sourceURL = note.userInfo?["sourceURL"] as? String else { return }
            Task { @MainActor in
                for lane in OfflineRuntimeLane.allCases {
                    if let runtime = self.runtimes[self.poolKey(sourceURL, lane)],
                       runtime.isReady, !runtime.isPoisoned {
                        await runtime.refreshSharedState()
                    }
                }
            }
        }
        center.addObserver(forName: .phSourceKeyNeedsRefresh, object: nil, queue: .main) { [weak self] note in
            guard let self, let sourceURL = note.userInfo?["sourceURL"] as? String else { return }
            Task { @MainActor in _ = await self.refreshSourceKey(sourceURL: sourceURL) }
        }
    }

    /// 密钥轮换重拉（目标10）：为空/过期/被标记失效时从后端
    /// getBookSourceKey 重拉一份存本地（Keychain）。本地模式或没填
    /// 后端地址直接返回 false（本地源密钥靠用户手填，不假装能拉）。
    /// 单飞+60 秒冷却；拿到新钥且与旧钥不同才重置该源全部 lane
    /// （JS 里的旧签名状态作废），同值只清失效标记不打扰在途调用。
    @discardableResult
    func refreshSourceKey(sourceURL: String, force: Bool = false) async -> Bool {
        if let inFlight = keyRefreshTasks[sourceURL] {
            return await inFlight.value
        }
        if !force, !OfflineSourceVars.keyNeedsRefresh(sourceURL: sourceURL) {
            return false
        }
        if let last = keyRefreshLastAttempt[sourceURL],
           Date().timeIntervalSince(last) < Self.keyRefreshCooldownSeconds,
           !OfflineSourceVars.key(for: sourceURL).isEmpty {
            return false
        }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "localMode"),
              let instance = defaults.string(forKey: "instance"),
              let baseURL = APIClient.normalizeBase(instance) else { return false }
        keyRefreshLastAttempt[sourceURL] = Date()
        let oldKey = OfflineSourceVars.key(for: sourceURL)
        let task = Task<Bool, Never> { @MainActor in
            // 现取共享 token 的客户端（与 Session.client 同口径），
            // 长驻持有也不会冻住旧 token；构造时 token 只是占位。
            let client = APIClient(baseURL: baseURL, token: "", useSharedToken: true)
            guard let result = try? await client.bookSourceKey(url: sourceURL),
                  result.hasKey, !result.key.isEmpty else { return false }
            OfflineSourceVars.update(sourceURL: sourceURL) { vars in
                vars["密钥"] = result.key
                vars["key"] = result.key
            }
            OfflineSourceVars.noteKeyRefreshed(sourceURL: sourceURL)
            if result.key != oldKey {
                self.resetRuntime(sourceURL)
                Diagnostics.shared.record("SOURCE", "书源密钥已轮换更新，运行时已重置")
            }
            return true
        }
        keyRefreshTasks[sourceURL] = task
        let attempt = keyRefreshLastAttempt[sourceURL]
        let refreshed = await task.value
        // 只清自己这一份：等待期间若已有更新的一轮开始，不误删它的单飞条目。
        if keyRefreshLastAttempt[sourceURL] == attempt {
            keyRefreshTasks.removeValue(forKey: sourceURL)
        }
        return refreshed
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
        // 本地 Cay 源把开关写回 .cay 文件，并刷新孤岛页的 CaySourceStore；
        // 后端同步的 Cay 行若本地碰巧有同 ID 文件，也保持同一状态。
        if source.isCaySource, let cid = source.rawDictionary?["id"] as? String, !cid.isEmpty {
            let before = CaySourceFiles.source(id: cid)?.enabled
            if before != nil, before != enabled {
                CaySourceFiles.setEnabled(enabled, id: cid)
                CaySourceStore.shared.reload()
            }
        }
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
        // 显式重置视为人工干预，清掉毒化防抖与熔断计数，不让它们挡住手动恢复。
        for lane in OfflineRuntimeLane.allCases {
            poisonRebuilds.removeValue(forKey: poolKey(sourceID, lane))
            laneConsecutivePoisons.removeValue(forKey: poolKey(sourceID, lane))
            laneCircuitOpenUntil.removeValue(forKey: poolKey(sourceID, lane))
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
        laneConsecutivePoisons.removeAll()
        laneCircuitOpenUntil.removeAll()
        runtimeKeys.removeAll()
        load()
        let ids = Set(sources.map(\.id))
        invalidIDs = invalidIDs.filter { ids.contains($0) }
        UserDefaults.standard.set(Array(invalidIDs), forKey: invalidKey)
    }

    private func load() {
        var found: [String: OfflineSource] = [:]
        var localCayIDs = Set<String>()
        func ingest(_ dict: [String: Any], fileID: String, fileName: String) {
            let sourceUrl = Self.string(dict["bookSourceUrl"])
            guard !sourceUrl.isEmpty else { return }
            let raw = (try? JSONSerialization.data(withJSONObject: dict))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let runtime = dict["_runtime"] as? [String: Any]
            let rewriteList = (runtime?["rewrites"] as? [[String: Any]] ?? []).compactMap { item -> String? in
                let from = Self.string(item["from"])
                let to = Self.string(item["to"])
                return from.isEmpty || to.isEmpty ? nil : "\(from)=>\(to)"
            }
            found[sourceUrl] = OfflineSource(
                bookSourceUrl: sourceUrl,
                name: Self.string(dict["bookSourceName"]).isEmpty ? "未命名书源" : Self.string(dict["bookSourceName"]),
                group: Self.string(dict["bookSourceGroup"]),
                html: Self.string(dict["html"]),
                searchUrl: Self.string(dict["searchUrl"]),
                loginUrl: Self.string(dict["loginUrl"]),
                rawJSON: raw,
                rewrites: rewriteList,
                fileID: fileID,
                fileName: fileName
            )
        }
        for file in LocalSourcesStore.shared.files {
            let url = LocalSourcesStore.shared.fileURL(for: file)
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            for object in Self.flatten(json) {
                guard let dict = object as? [String: Any] else { continue }
                ingest(dict, fileID: file.id, fileName: file.name)
            }
        }
        // Cay 孤岛源始终并入统一执行池（本地模式、后端模式都识别），
        // 与孤岛页 CaySourceFiles 共用同一份 .cay 与启用状态。
        for source in CaySourceFiles.loadAll() {
            let url = CaySourceFiles.fileURL(for: source.id)
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { continue }
            let candidates: [[String: Any]]
            if let dict = json as? [String: Any] {
                if let list = dict["sources"] as? [[String: Any]] { candidates = list } else { candidates = [dict] }
            } else if let list = json as? [[String: Any]] { candidates = list } else { continue }
            guard var raw = candidates.first(where: { Self.string($0["id"]) == source.id }) ?? candidates.first else { continue }
            let key = CayOfflineURLCodec.sourceURL(source.id)
            raw["bookSourceUrl"] = key
            raw["bookSourceName"] = source.name
            raw["bookSourceGroup"] = source.group
            raw["sourceFormat"] = "cay"
            if raw["enabled"] == nil { raw["enabled"] = source.enabled }
            ingest(raw, fileID: "cay-local", fileName: "Cay 孤岛书源")
            localCayIDs.insert(key)
        }
        // 后端模式全本地直连：后端拉下来落盘的书源批次只在后端模式
        // 合并（同 URL 后端批次优先，执行的就是后端那份）；本地模式
        // 不混入，本地导入的书源不被后端批次覆盖。
        if !UserDefaults.standard.bool(forKey: "localMode"),
           let data = try? Data(contentsOf: BackendSourceSync.shared.sourcesFile),
           let json = try? JSONSerialization.jsonObject(with: data) {
            for object in Self.flatten(json) {
                guard let dict = object as? [String: Any] else { continue }
                ingest(dict, fileID: "backend-sync", fileName: "后端同步书源")
                let key = Self.string(dict["bookSourceUrl"])
                if !key.isEmpty, (Self.string(dict["sourceFormat"]) == "cay" || key.hasPrefix("cay://")) {
                    localCayIDs.remove(key)
                }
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
        // 只有本地文件（没被后端批次覆盖）的 Cay 源以文件 enabled 为准。
        for source in sources where localCayIDs.contains(source.id) {
            if source.isEnabledByDefault { enabledIDs.insert(source.id) }
            else { enabledIDs.remove(source.id) }
        }
        // 新导入的书源自动启用；用户手动关掉的不会被重新打开
        let seenKey = "offline.seenSources"
        var seen = Set(UserDefaults.standard.array(forKey: seenKey) as? [String] ?? [])
        for source in sources where source.isExecutable && !seen.contains(source.id) {
            if !source.isCaySource || source.isEnabledByDefault {
                enabledIDs.insert(source.id)
            }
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

    /// 单源本地直连搜索（书源测试/调试用，不看启用状态）。
    func searchSingle(_ source: OfflineSource, keyword: String) async
        -> (books: [OfflineSearchBook], error: String?) {
        let outcome = await searchOneTimed(source, word: keyword, seconds: 30)
        return (outcome.books, outcome.error)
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
        // 密钥为空/过期/失效先重拉再建运行时（目标10）；重拉失败不阻塞，
        // 按旧钥/无钥继续走原有提示口径。本地模式 refreshSourceKey 直接返回。
        if source.requiresKey, OfflineSourceVars.keyNeedsRefresh(sourceURL: source.bookSourceUrl) {
            _ = await refreshSourceKey(sourceURL: source.bookSourceUrl)
        }
        if let existing = runtimes[key] {
            if existing.isReady, !existing.isPoisoned {
                // 健康检查（目标7）：空闲时探活 JS，挂死但没被调用超时的
                // 僵尸在这里被发现并毒化重建，不交出去堵串行闸。
                // 忙碌（有调用在途）或已有并发探活时跳过，不打扰在途调用。
                let healthDue = lastHealthCheckAt[key].map {
                    Date().timeIntervalSince($0) > 30
                } ?? true
                if healthDue, !existing.isBusy, !healthCheckingKeys.contains(key) {
                    healthCheckingKeys.insert(key)
                    lastHealthCheckAt[key] = Date()
                    let healthy = await existing.healthCheck()
                    healthCheckingKeys.remove(key)
                    if !healthy {
                        existing.markPoisoned()
                    }
                }
                if existing.isReady, !existing.isPoisoned {
                    touch(key)
                    return existing
                }
                // 探活失败落到下面毒化重建路径（existing 仍在池中）。
            }
            // 僵尸/失效 runtime 不还池：移出并 dispose，下面走重建。
            // 重建前 await Cookie 同步（目标7）：登录 Cookie 先落原生存储，
            // 新 lane prepare 再灌回 WK，销毁旧 WebView 不丢登录态。
            let wasPoisoned = existing.isPoisoned
            runtimes.removeValue(forKey: key)
            runtimeLastUsed.removeValue(forKey: key)
            runtimeKeys.removeValue(forKey: ObjectIdentifier(existing))
            generations[key, default: 0] += 1
            if wasPoisoned {
                await withCheckedContinuation { continuation in
                    CookieSync.syncAll { continuation.resume() }
                }
            }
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
        if source.isCaySource {
            guard let data = source.rawJSON.data(using: .utf8),
                  let cay = try? CayBookSource.decode(CayJSON.parse(data)) else {
                throw LocalLibraryError.message("Cay 书源定义格式无效，请重新导入")
            }
            runtime = CayOfflineRuntime(source: cay)
        } else if source.isWebViewSource {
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
            runtimeKeys[ObjectIdentifier(prepared)] = key
            lastHealthCheckAt[key] = Date()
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
        if circuitOpen(key: key) {
            throw LocalLibraryError.message(
                "书源 \(lane.rawValue) 组连续超时已熔断，请稍后重试")
        }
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
        // 连续超时熔断：无成功调用夹在中间的连续毒化达阈值就打开熔断，
        // 冷却期内拒绝重建；成功广播或显式 resetRuntime 清零关闭。
        let consecutive = (laneConsecutivePoisons[key] ?? 0) + 1
        laneConsecutivePoisons[key] = consecutive
        if consecutive >= Self.circuitPoisonThreshold {
            laneCircuitOpenUntil[key] = now.addingTimeInterval(Self.circuitOpenSeconds)
            Diagnostics.shared.record(
                "SOURCE",
                "书源 \(key) 连续超时 \(consecutive) 次，熔断 \(Int(Self.circuitOpenSeconds)) 秒")
        }
        return recent
    }

    /// 熔断是否打开（未到恢复时间）。
    private func circuitOpen(key: String) -> Bool {
        guard let until = laneCircuitOpenUntil[key] else { return false }
        if Date() < until { return true }
        laneCircuitOpenUntil.removeValue(forKey: key)
        // 熔断到期放行一次试探重建：连续计数清零，再毒化重新累计。
        laneConsecutivePoisons[key] = 0
        return false
    }

    /// 毒化防抖冷却：超限后 15 秒内拒绝新建 runtime，之后放行一次试探重建；
    /// 若又毒化，checkPoisonRebuildBudget 会再次触发冷却。
    private func enforcePoisonCooldown(
        key: String,
        lane: OfflineRuntimeLane
    ) throws {
        if circuitOpen(key: key) {
            throw LocalLibraryError.message(
                "书源 \(lane.rawValue) 组连续超时已熔断，请稍后重试")
        }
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

    /// 双引擎同步脚本入口：取对应 lane 的 runtime 后走其
    /// JavaScriptCore 同步桥求值（纯脚本/解密/@js 片段同步拿值，
    /// java.ajax 同步网络在后台线程信号量等待）。规则引擎内部
    /// @js 片段与页面脚本的宿主调用经 prompt 同步桥同样同步拿值
    /// （见 OfflineScriptHostShim）。超时由同步宿主放弃代际自愈，
    /// 不毒化 WK lane，页面状态不被同步脚本死循环牵连。
    func evaluateSyncScript(
        for source: OfflineSource,
        lane: OfflineRuntimeLane = .content,
        script: String,
        bindings: [String: Any] = [:],
        timeoutSeconds: Double = 30
    ) async throws -> Any? {
        let runtime = try await runtime(for: source, lane: lane)
        return try await runtime.evaluateSyncScript(
            script, bindings: bindings, timeoutSeconds: timeoutSeconds)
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
        if raw.hasPrefix("cay://") { return raw }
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

// MARK: - 脚本宿主工具（目标8，对齐孤岛 Cay 宿主 API 命名）

/// 书源 JS 宿主解密面：命名与孤岛 SOURCE_CONVERSION.md 14.6 一致——
/// cay.crypto.md5/sha1/sha256/hmac、cay.crypto.aesEncrypt/aesDecrypt、
/// cay.crypto.tripleDesEncrypt/tripleDesDecrypt、cay.encoding.*，
/// 以及 Legado 兼容 java.md5Encode/java.base64Encode/java.tripleDES* 等。
/// 孤岛文档明确没有单 DES/RSA/压缩宿主 API，这里同样不虚构。
///
/// 双引擎口径：WKWebView 里原生桥只能异步回 Promise，WK 内脚本
/// 需 await（见 OfflineScriptHostShim）；同步写法走 JavaScriptCore
/// 同步桥 SyncScriptHost（同一份 handle 分发，var x =
/// cay.crypto.md5('...') 直接拿值）。算法本身用
/// CommonCrypto（AES/3DES/HMAC）与 CryptoKit（摘要/AES-GCM），
/// 参数口径（mode/padding/编码/ivPrefix/16 字节 3DES 密钥补齐）
/// 与孤岛文档一致。
enum OfflineScriptCrypto {
    /// 处理桥接调用；不是宿主工具名返回 nil 交回调用方原有逻辑，
    /// 失败返回 ["__error": …] 让 JS Promise reject（与 http 桥同口径）。
    static func handle(name: String, args: [Any]) -> Any? {
        switch name {
        case "crypto.md5", "java.md5Encode":
            return digestHex("md5", text(args.first))
        case "java.md5Encode16":
            return String(digestHex("md5", text(args.first)).dropFirst(8).prefix(16))
        case "crypto.sha1":
            return digestHex("sha1", text(args.first))
        case "crypto.sha256":
            return digestHex("sha256", text(args.first))
        case "crypto.sha512":
            return digestHex("sha512", text(args.first))
        case "crypto.hmac":
            // cay.crypto.hmac(algorithm, key, text)：key/text 均 UTF-8。
            let algorithm = text(args.first).lowercased()
            let key = text(args.dropFirst().first)
            let message = text(args.dropFirst(2).first)
            if let mac = hmacHex(algorithm: algorithm, key: Data(key.utf8), message: Data(message.utf8)) {
                return mac
            }
            return ["__error": "不支持的 HMAC 算法：\(algorithm)"]
        case "crypto.aesEncrypt":
            return crypt(opts: dict(args.first), algorithm: .aes, encrypt: true)
        case "crypto.aesDecrypt":
            return crypt(opts: dict(args.first), algorithm: .aes, encrypt: false)
        case "crypto.tripleDesEncrypt":
            return crypt(opts: dict(args.first), algorithm: .tripleDes, encrypt: true)
        case "crypto.tripleDesDecrypt":
            return crypt(opts: dict(args.first), algorithm: .tripleDes, encrypt: false)
        case "java.tripleDESEncodeBase64Str":
            return legadoTripleDES(args: args, encrypt: true, argsBase64: false)
        case "java.tripleDESDecodeStr":
            return legadoTripleDES(args: args, encrypt: false, argsBase64: false)
        case "java.tripleDESEncodeArgsBase64Str":
            return legadoTripleDES(args: args, encrypt: true, argsBase64: true)
        case "java.tripleDESDecodeArgsBase64Str":
            return legadoTripleDES(args: args, encrypt: false, argsBase64: true)
        case "encoding.base64Encode", "java.base64Encode":
            return Data(text(args.first).utf8).base64EncodedString()
        case "encoding.base64Decode", "java.base64Decode":
            guard let data = decodeBase64(text(args.first)),
                  let decoded = String(data: data, encoding: .utf8) else {
                return ["__error": "Base64 解码失败"]
            }
            return decoded
        case "encoding.hexEncode":
            return hexEncode(Data(text(args.first).utf8))
        case "encoding.hexDecode", "java.hexDecodeToString":
            guard let data = decodeHex(text(args.first)),
                  let decoded = String(data: data, encoding: .utf8) else {
                return ["__error": "Hex 解码失败"]
            }
            return decoded
        case "encoding.urlEncode", "java.encodeURI":
            return text(args.first).addingPercentEncoding(
                withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))) ?? ""
        default:
            return nil
        }
    }

    // MARK: 参数工具

    private static func text(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return String(describing: value)
    }

    private static func dict(_ value: Any?) -> [String: Any] {
        value as? [String: Any] ?? [:]
    }

    private static func decodeBytes(_ raw: String, encoding: String) -> Data? {
        switch encoding.lowercased() {
        case "hex": return decodeHex(raw)
        case "base64": return decodeBase64(raw)
        case "auto":
            let compact = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if compact.count % 2 == 0, !compact.isEmpty,
               compact.allSatisfy({ $0.isHexDigit }) {
                return decodeHex(compact)
            }
            return decodeBase64(compact)
        default: return Data(raw.utf8)
        }
    }

    private static func encodeBytes(_ data: Data, encoding: String) -> String? {
        switch encoding.lowercased() {
        case "hex": return hexEncode(data)
        case "base64": return data.base64EncodedString()
        default: return String(data: data, encoding: .utf8)
        }
    }

    static func decodeBase64(_ raw: String) -> Data? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = text.count % 4
        if remainder > 0 {
            text += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: text)
    }

    static func decodeHex(_ raw: String) -> Data? {
        let compact = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
        guard compact.count % 2 == 0 else { return nil }
        var data = Data(capacity: compact.count / 2)
        var index = compact.startIndex
        while index < compact.endIndex {
            let next = compact.index(index, offsetBy: 2)
            guard let byte = UInt8(compact[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 摘要 / HMAC

    private static func digestHex(_ algorithm: String, _ message: String) -> String {
        let data = Data(message.utf8)
        switch algorithm {
        case "md5":
            return hexEncode(Data(Insecure.MD5.hash(data: data)))
        case "sha1":
            return hexEncode(Data(Insecure.SHA1.hash(data: data)))
        case "sha512":
            return hexEncode(Data(SHA512.hash(data: data)))
        default:
            return hexEncode(Data(SHA256.hash(data: data)))
        }
    }

    private static func hmacHex(algorithm: String, key: Data, message: Data) -> String? {
        let ccAlgorithm: CCHmacAlgorithm
        let length: Int
        switch algorithm {
        case "md5": ccAlgorithm = CCHmacAlgorithm(kCCHmacAlgMD5); length = Int(CC_MD5_DIGEST_LENGTH)
        case "sha1": ccAlgorithm = CCHmacAlgorithm(kCCHmacAlgSHA1); length = Int(CC_SHA1_DIGEST_LENGTH)
        case "sha256": ccAlgorithm = CCHmacAlgorithm(kCCHmacAlgSHA256); length = Int(CC_SHA256_DIGEST_LENGTH)
        case "sha512": ccAlgorithm = CCHmacAlgorithm(kCCHmacAlgSHA512); length = Int(CC_SHA512_DIGEST_LENGTH)
        default: return nil
        }
        var mac = Data(count: length)
        mac.withUnsafeMutableBytes { macBytes in
            key.withUnsafeBytes { keyBytes in
                message.withUnsafeBytes { messageBytes in
                    CCHmac(ccAlgorithm,
                           keyBytes.baseAddress, key.count,
                           messageBytes.baseAddress, message.count,
                           macBytes.baseAddress)
                }
            }
        }
        return hexEncode(mac)
    }

    // MARK: AES / 3DES

    private enum Algorithm {
        case aes
        case tripleDes
        var blockSize: Int { self == .aes ? kCCBlockSizeAES128 : kCCBlockSize3DES }
        var ccAlgorithm: CCAlgorithm {
            CCAlgorithm(self == .aes ? kCCAlgorithmAES : kCCAlgorithm3DES)
        }
    }

    /// cay.crypto.aesEncrypt(opts) 口径：mode cbc(默认)/ecb/gcm（3DES 只有
    /// cbc/ecb）；keyEncoding/ivEncoding utf8(默认)/hex/base64；
    /// inputEncoding 加密默认 utf8、解密默认 base64（可 hex/auto）；
    /// outputEncoding 加密默认 base64、解密默认 utf8（可 hex）；
    /// padding pkcs7(默认，pkcs5 同义)/zero/none；ivPrefix 解密时取
    /// 密文前 16 字节为 IV（仅 AES，与孤岛一致）。
    private static func crypt(opts: [String: Any], algorithm: Algorithm, encrypt: Bool) -> Any {
        let mode = text(opts["mode"]).lowercased().isEmpty ? "cbc" : text(opts["mode"]).lowercased()
        guard var key = decodeBytes(text(opts["key"]), encoding: text(opts["keyEncoding"])),
              var input = decodeBytes(
                text(opts["input"]),
                encoding: text(opts["inputEncoding"]).isEmpty
                    ? (encrypt ? "utf8" : "base64") : text(opts["inputEncoding"])) else {
            return ["__error": "密钥或输入解码失败"]
        }
        var iv = decodeBytes(text(opts["iv"]), encoding: text(opts["ivEncoding"])) ?? Data()
        let outputEncoding = text(opts["outputEncoding"]).isEmpty
            ? (encrypt ? "base64" : "utf8") : text(opts["outputEncoding"])
        let padding = text(opts["padding"]).lowercased()

        // 密钥长度校验/补齐：AES 16/24/32；3DES 24，16 时按 K1K2K1 补齐。
        switch algorithm {
        case .aes:
            guard [16, 24, 32].contains(key.count) else {
                return ["__error": "AES 密钥须为 16/24/32 字节，实际 \(key.count)"]
            }
        case .tripleDes:
            if key.count == 16 { key += key.prefix(8) }
            guard key.count == 24 else {
                return ["__error": "3DES 密钥须为 16/24 字节，实际 \(key.count)"]
            }
        }

        if mode == "gcm" {
            guard algorithm == .aes else { return ["__error": "3DES 不支持 GCM"] }
            return aesGCM(key: key, nonce: iv, input: input, encrypt: encrypt,
                          outputEncoding: outputEncoding)
        }
        guard mode == "cbc" || mode == "ecb" else {
            return ["__error": "不支持的 mode：\(mode)"]
        }

        let blockSize = algorithm.blockSize
        if !encrypt, algorithm == .aes,
           (opts["ivPrefix"] as? Bool) == true || text(opts["ivPrefix"]) == "true" {
            guard input.count > 16 else { return ["__error": "ivPrefix 密文过短"] }
            iv = input.prefix(16)
            input = input.dropFirst(16)
        }
        // CBC 的 IV 不足分组长度时零填充、过长截断（孤岛同为零 IV 回退，
        // 正确书源应明确给满 IV，这里只保证不崩）。
        if mode == "cbc" {
            if iv.count < blockSize { iv += Data(count: blockSize - iv.count) }
            if iv.count > blockSize { iv = iv.prefix(blockSize) }
        }

        let usePKCS7 = !(padding == "zero" || padding == "zeropadding"
                         || padding == "none" || padding == "nopadding")
        var work = input
        if encrypt, !usePKCS7 {
            if padding == "zero" || padding == "zeropadding" {
                let remainder = work.count % blockSize
                if remainder != 0 { work += Data(count: blockSize - remainder) }
            } else if work.count % blockSize != 0 {
                return ["__error": "NoPadding 时输入须为分组长度整数倍"]
            }
        }
        if !encrypt, work.count % blockSize != 0 {
            return ["__error": "密文长度不是分组长度整数倍"]
        }

        var options = CCOptions(0)
        if mode == "ecb" { options |= CCOptions(kCCOptionECBMode) }
        if usePKCS7 { options |= CCOptions(kCCOptionPKCS7Padding) }

        let outCapacity = work.count + blockSize
        var out = Data(count: outCapacity)
        var moved = 0
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBytes in
            work.withUnsafeBytes { workBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                            algorithm.ccAlgorithm,
                            options,
                            keyBytes.baseAddress, key.count,
                            mode == "ecb" ? nil : ivBytes.baseAddress,
                            workBytes.baseAddress, work.count,
                            outBytes.baseAddress, outCapacity,
                            &moved)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else {
            return ["__error": "加解密失败（CCCrypt \(status)），请核对 mode/padding/key/iv"]
        }
        var result = out.prefix(moved)
        if !encrypt, padding == "zero" || padding == "zeropadding" {
            while result.last == 0 { result = result.dropLast() }
        }
        guard let encoded = encodeBytes(Data(result), encoding: outputEncoding) else {
            return ["__error": "结果不是合法 UTF-8，请改用 hex/base64 输出"]
        }
        return encoded
    }

    /// AES-GCM：密文布局 ciphertext+16 字节 tag，nonce 由 iv 单独提供，
    /// 无 AAD（与孤岛一致）。
    private static func aesGCM(
        key: Data, nonce: Data, input: Data, encrypt: Bool, outputEncoding: String
    ) -> Any {
        do {
            let symmetricKey = SymmetricKey(data: key)
            let gcmNonce = try AES.GCM.Nonce(data: nonce)
            if encrypt {
                let sealed = try AES.GCM.seal(input, using: symmetricKey, nonce: gcmNonce)
                let combined = sealed.ciphertext + sealed.tag
                guard let encoded = encodeBytes(combined, encoding: outputEncoding) else {
                    return ["__error": "结果编码失败"]
                }
                return encoded
            }
            guard input.count > 16 else { return ["__error": "GCM 密文过短"] }
            let box = try AES.GCM.SealedBox(
                nonce: gcmNonce,
                ciphertext: input.dropLast(16),
                tag: input.suffix(16))
            let opened = try AES.GCM.open(box, using: symmetricKey)
            guard let encoded = encodeBytes(opened, encoding: outputEncoding) else {
                return ["__error": "结果不是合法 UTF-8，请改用 hex/base64 输出"]
            }
            return encoded
        } catch {
            return ["__error": "AES-GCM 失败：\(error.localizedDescription)"]
        }
    }

    /// Legado 写法 java.tripleDESEncodeBase64Str(data,key,mode,padding,iv)：
    /// key/iv 为 UTF-8 文字（Args 版为 Base64），mode 如 CBC/ECB，
    /// padding 如 PKCS5Padding/ZeroPadding/NoPadding；解密密文自动
    /// 识别 Hex/Base64，返回 UTF-8 文字。
    private static func legadoTripleDES(args: [Any], encrypt: Bool, argsBase64: Bool) -> Any {
        let data = text(args.first)
        let key = text(args.dropFirst().first)
        let mode = text(args.dropFirst(2).first).lowercased()
        let paddingRaw = text(args.dropFirst(3).first).lowercased()
        let iv = text(args.dropFirst(4).first)
        let padding: String
        if paddingRaw.contains("zero") { padding = "zero" }
        else if paddingRaw.contains("no") { padding = "none" }
        else { padding = "pkcs7" }
        return crypt(opts: [
            "mode": mode.isEmpty ? "cbc" : mode,
            "key": key,
            "keyEncoding": argsBase64 ? "base64" : "utf8",
            "iv": iv,
            "ivEncoding": argsBase64 ? "base64" : "utf8",
            "input": data,
            "inputEncoding": encrypt ? "utf8" : "auto",
            "outputEncoding": encrypt ? "base64" : "utf8",
            "padding": padding,
        ], algorithm: .tripleDes, encrypt: encrypt)
    }
}

/// JS 侧宿主 shim（WK 同步版）：两类 runtime 共用，注入在书源脚本/
/// 规则引擎之前。cay/java/cookie/source/cache/request 经 prompt
/// 同步桥（OfflineSyncPromptBridge）分发到 SyncScriptHost 同步
/// 拿值，@js 片段与页面脚本的同步写法直接成立；await 原始值同样
/// 成立，对象返回值挂非枚举 then 兼容 .then。cay.http/fetch 保留
/// Promise 形状但底层同步取数（已填值 thenable/已 resolved），
/// 同步读 body 与 await 都成立。flutter_inappwebview.callHandler
/// 保持 Promise 口径（引擎 http 走它）。引擎/页面赋值
/// window.java/cay 等时合并钩子保留同步面、采纳引擎额外成员
/// （如真 java.getString）。prompt 桥不可用时降级异步桥 Promise，
/// 不报错。java.put/get 是页面生命周期临时变量，跨 @js 片段可见；
/// 跨操作状态用 source.setVariable / cay.store（共享存储）。
enum OfflineScriptHostShim {
    static let js = """
    (function () {
      if (window.__phHostInstalled) {
        if (typeof window.__phReassertHost === 'function') window.__phReassertHost();
        return;
      }
      window.__phHostInstalled = true;
      var MAGIC = '__PH_SYNC_HOST_V1__';

      // 异步桥（flutter_inappwebview.callHandler，Promise 口径保留）：
      // prompt 同步桥不可用时降级走这里，await/.then 写法不受影响。
      function asyncCall(name, args) {
        return window.flutter_inappwebview.callHandler.apply(null, [name].concat(args));
      }

      // 对象返回值挂非枚举 then/catch/finally：同步读字段、await、.then
      // 三种写法都成立；JSON.stringify/Object.keys/展开不受污染。
      // 字符串/数字/布尔返回原始值，=== 与空串 falsy 语义与同步宿主一致，
      // await 原始值同样成立（只有 .then 链式调用需改 await）。
      function decorate(value) {
        if (value && typeof value === 'object') {
          try {
            Object.defineProperty(value, 'then', {
              enumerable: false, configurable: true,
              value: function (onFulfilled, onRejected) {
                var plain = Array.isArray(value)
                  ? value.slice() : Object.assign({}, value);
                return Promise.resolve(plain).then(onFulfilled, onRejected);
              }
            });
            Object.defineProperty(value, 'catch', {
              enumerable: false, configurable: true,
              value: function (onRejected) {
                return Promise.resolve(value).catch(onRejected);
              }
            });
            Object.defineProperty(value, 'finally', {
              enumerable: false, configurable: true,
              value: function (onFinally) {
                return Promise.resolve(value).finally(onFinally);
              }
            });
          } catch (e) {}
        }
        return value;
      }

      // 同步分发：prompt() 挂起页面 JS，原生后台算完 completion 回值，
      // 主线程不堵、UI 不卡。prompt 被系统抑制/桥未接时返回 null，
      // 降级异步桥 Promise（旧行为），不报错。
      function syncCall(name) {
        var args = Array.prototype.slice.call(arguments, 1);
        var payload;
        try {
          payload = JSON.stringify({ name: name, args: args });
        } catch (e) {
          throw new Error('同步宿主参数不可序列化：' + name);
        }
        var raw = null;
        try { raw = window.prompt(MAGIC, payload); } catch (e) { raw = null; }
        if (raw == null) return asyncCall(name, args);
        var envelope;
        try { envelope = JSON.parse(raw); } catch (e) { return asyncCall(name, args); }
        if (!envelope || envelope.ok !== true) {
          throw new Error((envelope && envelope.error) || ('同步宿主调用失败：' + name));
        }
        return decorate(envelope.value);
      }

      function httpSync(opts) {
        return syncCall('httpSync', opts || {});
      }
      function parseAjaxSpec(spec) {
        var text = String(spec);
        var url = text, opts = {};
        var cut = text.indexOf(',{');
        if (cut > 0) {
          try { opts = JSON.parse(text.slice(cut + 1)); url = text.slice(0, cut); } catch (e) {}
        }
        opts.url = url;
        if (!opts.method) opts.method = (opts.body != null) ? 'POST' : 'GET';
        if (opts.body != null && typeof opts.body !== 'string') {
          opts.body = JSON.stringify(opts.body);
        }
        return opts;
      }
      // 规则引擎 vars 镜像：source.setVariable 同步写共享存储的同时
      // 更新 __ruleRuntime.vars，引擎在同一次操作内直读 vars 不落后；
      // getVariable 优先读引擎 vars（本次操作内引擎刚改的值最新），
      // 引擎没有该键时读共享存储（其它 lane 刚写的值）。
      function ruleVars() {
        try {
          var rt = window.__ruleRuntime;
          if (rt && rt.vars && typeof rt.vars === 'object') return rt.vars;
        } catch (e) {}
        return null;
      }
      function mirrorSetVariable(key, value) {
        var vars = ruleVars();
        if (!vars) return;
        if (value == null) delete vars[key];
        else vars[key] = value;
      }
      function readVariable(key) {
        var vars = ruleVars();
        if (vars && Object.prototype.hasOwnProperty.call(vars, key)) {
          return decorate(vars[key]);
        }
        return syncCall('getVariable', key);
      }
      function writeVariable(key, value) {
        var result = syncCall('setVariable', key, value == null ? null : value);
        mirrorSetVariable(key, value);
        return result;
      }

      var tempVars = {};
      var hostJava = {
        put: function (k, v) { tempVars[String(k)] = v; },
        get: function (k) { return tempVars[String(k)]; },
        md5Encode: function (t) { return syncCall('java.md5Encode', String(t)); },
        md5Encode16: function (t) { return syncCall('java.md5Encode16', String(t)); },
        base64Encode: function (t) { return syncCall('java.base64Encode', String(t)); },
        base64Decode: function (t) { return syncCall('java.base64Decode', String(t)); },
        hexDecodeToString: function (t) { return syncCall('java.hexDecodeToString', String(t)); },
        encodeURI: function (t) { return syncCall('java.encodeURI', String(t)); },
        tripleDESEncodeBase64Str: function (d, k, m, p, iv) { return syncCall('java.tripleDESEncodeBase64Str', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        tripleDESDecodeStr: function (d, k, m, p, iv) { return syncCall('java.tripleDESDecodeStr', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        tripleDESEncodeArgsBase64Str: function (d, k, m, p, iv) { return syncCall('java.tripleDESEncodeArgsBase64Str', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        tripleDESDecodeArgsBase64Str: function (d, k, m, p, iv) { return syncCall('java.tripleDESDecodeArgsBase64Str', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        getWebViewUA: function () { return syncCall('getWebViewUA'); },
        log: function () { return syncCall('log', Array.prototype.join.call(arguments, ' ')); },
        logD: function () { return syncCall('log', Array.prototype.join.call(arguments, ' ')); },
        toast: function (m) { return syncCall('showToast', String(m)); },
        longToast: function (m) { return syncCall('showLongToast', String(m)); },
        showToast: function (m) { return syncCall('showToast', String(m)); },
        ajax: function (spec) {
          var res = httpSync(parseAjaxSpec(spec));
          if (res && typeof res.then === 'function' && res.body === undefined) {
            return res.then(function (r) { return r.body; });
          }
          return res.body;
        },
        connect: function (url, opts) {
          var o = opts || {}; o.url = String(url);
          if (!o.method) o.method = 'GET';
          var res = httpSync(o);
          if (res && typeof res.then === 'function' && res.body === undefined) {
            return res.then(function (r) {
              return {
                statusCode: r.status, url: r.url, headers: r.headers,
                body: function () { return r.body; }, data: r.body, text: r.body
              };
            });
          }
          return decorate({
            statusCode: res.status, url: res.url, headers: res.headers,
            body: function () { return res.body; }, data: res.body, text: res.body
          });
        },
        // 规则求值垫片：引擎自带真实现时合并钩子会保留真实现覆盖这里。
        getString: function () { return syncCall('java.getString'); },
        getStringList: function () { return syncCall('java.getStringList'); },
        getElements: function () { return syncCall('java.getElements'); },
        refreshTocUrl: function () { return ''; },
        reGetBook: function () { return ''; },
        refreshContent: function () { return syncCall('refreshContent'); },
        refreshExplore: function () { return syncCall('refreshExplore'); },
        sleep: function (ms) { return syncCall('sleep', Number(ms) || 0); },
        webview: function (u, t) { return syncCall('startBrowser', String(u), String(t || '')); },
        startBrowser: function (u, t, h) {
          return syncCall('startBrowser', String(u), String(t || ''), String(h || ''));
        },
        startBrowserWithShouldOverrideUrlLoading: function (u, t, h) {
          return syncCall('startBrowserWithShouldOverrideUrlLoading',
            String(u), String(t || ''), String(h || ''));
        }
      };

      // cay.http：Promise 形状保留，底层同步取数后返回已填值的
      // thenable——同步读 .body/.status 拿到真值，await/.then 同样成立；
      // 网络失败按 Promise 口径 reject，不同步 throw 打断链式调用。
      function cayHttp(opts) {
        try {
          return httpSync(opts);
        } catch (error) {
          return Promise.reject(error);
        }
      }
      var hostCay = {
        crypto: {
          md5: function (t) { return syncCall('crypto.md5', String(t)); },
          sha1: function (t) { return syncCall('crypto.sha1', String(t)); },
          sha256: function (t) { return syncCall('crypto.sha256', String(t)); },
          sha512: function (t) { return syncCall('crypto.sha512', String(t)); },
          hmac: function (a, k, t) { return syncCall('crypto.hmac', String(a), String(k), String(t)); },
          aesEncrypt: function (o) { return syncCall('crypto.aesEncrypt', o || {}); },
          aesDecrypt: function (o) { return syncCall('crypto.aesDecrypt', o || {}); },
          tripleDesEncrypt: function (o) { return syncCall('crypto.tripleDesEncrypt', o || {}); },
          tripleDesDecrypt: function (o) { return syncCall('crypto.tripleDesDecrypt', o || {}); }
        },
        encoding: {
          base64Encode: function (t) { return syncCall('encoding.base64Encode', String(t)); },
          base64Decode: function (t) { return syncCall('encoding.base64Decode', String(t)); },
          hexEncode: function (t) { return syncCall('encoding.hexEncode', String(t)); },
          hexDecode: function (t) { return syncCall('encoding.hexDecode', String(t)); },
          urlEncode: function (t) { return syncCall('encoding.urlEncode', String(t)); }
        },
        store: {
          get: function (k) {
            var value = readVariable(String(k));
            return (value === '') ? null : value;
          },
          set: function (k, v) { return writeVariable(String(k), v == null ? null : v); },
          remove: function (k) { return writeVariable(String(k), null); }
        },
        cookies: {
          get: function (u) { return syncCall('cookie.get', String(u)); },
          set: function (u, c) { return syncCall('cookie.set', String(u), String(c)); },
          remove: function (u) { return syncCall('cookie.remove', String(u)); }
        },
        log: function () { return syncCall('log', Array.prototype.join.call(arguments, ' ')); },
        toast: function (m) { return syncCall('showToast', String(m)); },
        source: {},
        webview: {
          open: function (u, t) { return syncCall('startBrowser', String(u), String(t || '')); },
          ajax: function (u, b, h) {
            return syncCall('webviewajax', String(u), '', String(b || ''), String(h || ''));
          }
        },
        http: {
          request: function (opts) {
            var o = (typeof opts === 'string') ? { url: opts } : (opts || {});
            return cayHttp(o);
          },
          get: function (url, opts) {
            var o = opts || {}; o.url = String(url); o.method = 'GET';
            return cayHttp(o);
          },
          post: function (url, body, opts) {
            var o = opts || {}; o.url = String(url); o.method = 'POST';
            o.body = (body == null || typeof body === 'string')
              ? (body || '') : JSON.stringify(body);
            return cayHttp(o);
          },
          json: function (url, opts) {
            var o = opts || {}; o.url = String(url);
            if (!o.method) o.method = 'GET';
            var res = cayHttp(o);
            if (res && typeof res.then === 'function' && res.body === undefined) {
              return res.then(function (r) { return JSON.parse(r.body); });
            }
            try {
              return decorate(JSON.parse(res.body));
            } catch (error) {
              return Promise.reject(error);
            }
          }
        }
      };
      // cay.source.id/url 懒取，避免 documentStart 阶段就发同步桥。
      var caySourceCache = null;
      function caySourceURL() {
        if (caySourceCache == null) caySourceCache = syncCall('getsourceurl');
        return caySourceCache;
      }
      Object.defineProperty(hostCay.source, 'id', {
        enumerable: true, get: function () { return caySourceURL(); }
      });
      Object.defineProperty(hostCay.source, 'url', {
        enumerable: true, get: function () { return caySourceURL(); }
      });
      hostCay.env = {};
      Object.defineProperty(hostCay.env, 'platform', {
        enumerable: true, get: function () { return 'ios'; }
      });
      Object.defineProperty(hostCay.env, 'version', {
        enumerable: true, get: function () { return syncCall('version'); }
      });
      Object.defineProperty(hostCay.env, 'deviceId', {
        enumerable: true, get: function () { return syncCall('id'); }
      });

      var hostCookie = {
        getCookie: function (u, k) {
          var all = syncCall('cookie.get', String(u));
          if (all && typeof all.then === 'function') {
            return all.then(function (text) { return pickCookie(text, k); });
          }
          return pickCookie(all, k);
        },
        setCookie: function (u, v) { return syncCall('cookie.set', String(u), String(v)); },
        removeCookie: function (u) { return syncCall('cookie.remove', String(u)); }
      };
      function pickCookie(all, k) {
        if (!k) return all;
        var parts = String(all || '').split(';');
        for (var i = 0; i < parts.length; i++) {
          var pair = parts[i].split('=');
          if (pair[0] && pair[0].trim() === String(k)) {
            return pair.slice(1).join('=').trim();
          }
        }
        return '';
      }
      hostCookie.get = hostCookie.getCookie;
      hostCookie.set = hostCookie.setCookie;
      hostCookie.remove = hostCookie.removeCookie;

      var hostCache = {
        put: function (k, v) { return syncCall('cache.set', String(k), v == null ? null : v); },
        get: function (k) { return syncCall('cache.get', String(k)); },
        remove: function (k) { return syncCall('cache.remove', String(k)); }
      };
      hostCache.putMemory = hostCache.put;
      hostCache.getFromMemory = hostCache.get;
      hostCache.delete = hostCache.remove;

      var hostSource = {
        getVariable: function (k) {
          if (k == null || k === '') {
            var all = syncCall('getVariableAll');
            var vars = ruleVars();
            if (vars && typeof all === 'string') {
              try {
                var merged = JSON.parse(all || '{}');
                for (var key in vars) merged[key] = vars[key];
                return JSON.stringify(merged);
              } catch (e) {}
            }
            return all;
          }
          return readVariable(String(k));
        },
        setVariable: function (k, v) {
          return writeVariable(String(k), v == null ? null : v);
        },
        getLoginHeader: function (k) {
          return readVariable(k ? '__login.' + String(k) : '__loginHeader');
        },
        putLoginHeader: function (a, b) {
          if (b === undefined) return writeVariable('__loginHeader', String(a));
          return writeVariable('__login.' + String(a), String(b));
        },
        getLoginInfo: function (k) {
          return readVariable(k ? '__login.' + String(k) : '__loginHeader');
        },
        putLoginInfo: function (k, v) {
          return writeVariable('__login.' + String(k), String(v));
        },
        getLoginInfoMap: function () {
          var all = {};
          try { all = JSON.parse(syncCall('getVariableAll') || '{}'); } catch (e) {}
          var out = {};
          for (var key in all) {
            if (key.indexOf('__login.') === 0) out[key.slice(8)] = all[key];
          }
          return decorate(out);
        },
        getKey: function () { return syncCall('getsourceurl'); },
        getBookVariable: function (k) { return readVariable('__book.' + String(k)); },
        putBookVariable: function (k, v) {
          return writeVariable('__book.' + String(k), v == null ? null : v);
        },
        getChapterVariable: function (k) { return readVariable('__chapter.' + String(k)); },
        putChapterVariable: function (k, v) {
          return writeVariable('__chapter.' + String(k), v == null ? null : v);
        }
      };

      function hostRequest(url, opts) {
        var o = opts || {}; o.url = String(url);
        if (!o.method) o.method = 'GET';
        if (o.body != null && typeof o.body !== 'string') {
          o.body = JSON.stringify(o.body);
        }
        var res = httpSync(o);
        if (res && typeof res.then === 'function' && res.body === undefined) {
          return res.then(function (r) { return r.body; });
        }
        return res.body;
      }

      // fetch 垫片：同步取数后返回已 resolved 的 Response 形状 Promise，
      // await/.then 标准写法成立，跨域与原生 Cookie 由同步桥承接；
      // FormData/Blob 等不支持的 body 回落原生 fetch。
      var nativeFetch = (typeof window.fetch === 'function') ? window.fetch : null;
      function hostFetch(url, init) {
        var o = init || {};
        var body = o.body;
        if (body != null && typeof body !== 'string') {
          if (nativeFetch) return nativeFetch(url, init);
          return Promise.reject(new Error('fetch body 类型不支持同步垫片'));
        }
        var headers = {};
        try {
          if (o.headers && typeof o.headers.forEach === 'function') {
            o.headers.forEach(function (value, key) { headers[key] = value; });
          } else if (o.headers && typeof o.headers === 'object') {
            headers = o.headers;
          }
        } catch (e) {}
        var res;
        try {
          res = httpSync({
            url: String(url),
            method: String(o.method || 'GET').toUpperCase(),
            headers: headers,
            body: body == null ? '' : String(body)
          });
        } catch (error) {
          return Promise.reject(error);
        }
        function toResponse(r) {
          var binary = '';
          try { binary = atob(r.bodyBase64 || ''); } catch (e) {}
          var bytes = new Uint8Array(binary.length);
          for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
          return {
            ok: r.status >= 200 && r.status < 300,
            status: r.status,
            statusText: '',
            url: r.url,
            headers: {
              get: function (name) {
                var map = r.headers || {};
                if (map[name] != null) return map[name];
                var lower = String(name).toLowerCase();
                for (var key in map) {
                  if (key.toLowerCase() === lower) return map[key];
                }
                return null;
              }
            },
            text: function () { return Promise.resolve(r.body); },
            json: function () { return Promise.resolve(JSON.parse(r.body)); },
            arrayBuffer: function () { return Promise.resolve(bytes.buffer); },
            clone: function () { return toResponse(r); }
          };
        }
        if (res && typeof res.then === 'function' && res.body === undefined) {
          return res.then(toResponse);
        }
        return Promise.resolve(toResponse(res));
      }

      // 同步宿主钩子：引擎/页面脚本赋值 window.java/cay/cookie/cache/
      // source 时合并——宿主同步函数保留，引擎自带额外成员（如真
      // java.getString）采纳，避免引擎异步版覆盖同步面导致 @js 同步
      // 写法又拿到 Promise。getString 类垫片键允许引擎真实现覆盖。
      var javaKeep = {};
      Object.keys(hostJava).forEach(function (k) { javaKeep[k] = true; });
      delete javaKeep.getString;
      delete javaKeep.getStringList;
      delete javaKeep.getElements;
      delete javaKeep.refreshTocUrl;
      delete javaKeep.reGetBook;
      var cayKeep = {
        crypto: true, encoding: true, store: true, cookies: true,
        http: true, source: true, webview: true, log: true, toast: true,
        env: true
      };
      var cayNestedKeep = {
        crypto: Object.keys(hostCay.crypto),
        encoding: Object.keys(hostCay.encoding),
        store: Object.keys(hostCay.store),
        cookies: Object.keys(hostCay.cookies),
        http: Object.keys(hostCay.http),
        webview: Object.keys(hostCay.webview)
      };
      function mergeInto(host, incoming, keep) {
        if (!incoming || typeof incoming !== 'object') return;
        Object.keys(incoming).forEach(function (key) {
          if (keep && keep[key]) return;
          try { host[key] = incoming[key]; } catch (e) {}
        });
      }
      function mergeCay(incoming) {
        if (!incoming || typeof incoming !== 'object') return;
        Object.keys(cayNestedKeep).forEach(function (section) {
          var keep = {};
          cayNestedKeep[section].forEach(function (k) { keep[k] = true; });
          mergeInto(hostCay[section], incoming[section], keep);
        });
        mergeInto(hostCay, incoming, cayKeep);
      }
      function installAccessor(name, host, keep, mergeFn) {
        var existing = null;
        try { existing = window[name]; } catch (e) {}
        if (existing && existing !== host) {
          if (mergeFn) mergeFn(existing);
          else mergeInto(host, existing, keep);
        }
        try {
          Object.defineProperty(window, name, {
            configurable: true, enumerable: true,
            get: function () { return host; },
            set: function (value) {
              if (value && typeof value === 'object' && value !== host) {
                if (mergeFn) mergeFn(value);
                else mergeInto(host, value, keep);
              }
            }
          });
        } catch (e) {
          try { window[name] = host; } catch (e2) {}
        }
      }
      function installAll() {
        installAccessor('java', hostJava, javaKeep, null);
        installAccessor('cay', hostCay, cayKeep, mergeCay);
        installAccessor('cookie', hostCookie,
          { getCookie: true, setCookie: true, removeCookie: true,
            get: true, set: true, remove: true }, null);
        installAccessor('cache', hostCache,
          { put: true, get: true, remove: true, putMemory: true,
            getFromMemory: true, delete: true }, null);
        installAccessor('source', hostSource,
          { getVariable: true, setVariable: true, getLoginHeader: true,
            putLoginHeader: true, getLoginInfo: true, putLoginInfo: true,
            getLoginInfoMap: true, getKey: true, getBookVariable: true,
            putBookVariable: true, getChapterVariable: true,
            putChapterVariable: true }, null);
        try {
          Object.defineProperty(window, 'request', {
            configurable: true, enumerable: true,
            get: function () { return hostRequest; },
            set: function () {}
          });
        } catch (e) {
          try { window.request = hostRequest; } catch (e2) {}
        }
      }
      installAll();
      try { window.fetch = hostFetch; } catch (e) {}
      window.__phNativeFetch = nativeFetch;
      window.__phReassertHost = function () { installAll(); };
      window.__phSyncCall = syncCall;
    })();
    """
}
