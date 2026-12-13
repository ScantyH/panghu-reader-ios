import Foundation
import JavaScriptCore
import UIKit

/// 脚本同步宿主（双引擎的 JavaScriptCore 一侧 + WK 同步桥的原生分发）。
///
/// 背景：WKWebView 原生桥（postMessage）只能异步回 Promise，孤岛
/// QuickJS 宿主与 Legado 的同步写法（`var x = cay.crypto.md5('...')`、
/// `java.ajax(url)` 直接拿值）在 WK 里原本拿不到值。双引擎分工：
/// - 纯脚本/解密类操作（@js 片段、jsLib、签名/解密、变量/缓存/Cookie
///   读写、同步 ajax）走本类：JSContext 同步注入宿主工具，直接返回值。
/// - 规则引擎本体（rules-engine.js）强依赖 DOMParser/querySelector 做
///   CSS/XPath 解析，JavaScriptCore 没有 DOM，整套搬不过来，仍在
///   RuleSourceRuntime 的 WKWebView 里跑；网页源（html+jQuery/DOM）
///   同样保留 WebSourceRuntime 的 WKWebView。WK 内的宿主工具经
///   prompt 同步桥（OfflineSyncPromptBridge）分发到本类的
///   performSyncCall，@js 片段/页面脚本里的 cay.crypto/java.*/
///   cookie.*/cache.*/source.* 同步拿值，与本宿主同名同口径；
///   flutter_inappwebview.callHandler 与 cay.http 的 Promise 形状保留
///   （cay.http 底层同步取数、返回已填值的 thenable，同步读 body 与
///   await/.then 都成立）。
///
/// 线程与死循环隔离（目标2）：每个 JSContext 代际独占一条串行队列，
/// 求值只在代际队列上跑，不占全局线程池、不上主线程。看门狗到时：
/// 任务已开始执行（疑似死循环）就放弃整个代际（context+队列一起
/// 丢弃，挂死线程回收不了但不再被引用、不堵 lane），调用方立刻
/// 拿到明确超时错误，下一次求值自动建新代际并重载 jsLib，用户无感；
/// 任务还没开始（排在别的任务后面）只取消该任务、不误杀在跑任务，
/// 被放弃代际上排队的任务自动在新代际重试一次（未执行、无副作用）。
/// 连续 3 次执行超时熔断 20 秒，防反复死循环烧线程；成功一次清零。
/// JavaScriptCore 公开 API 没有执行中断，挂死线程本身无法回收，
/// 这是硬边界——隔离保证它不卡 UI、不占 lane、不影响后续调用。
/// 同步网络（java.ajax/request/fetch 底层）用信号量等待 URLSession，
/// 只在代际队列/后台线程执行；evaluate/loadLibrary 同步版禁止主线程
/// 调用（直接抛错指明异步版），不假同步卡死 UI。
///
/// 已知边界（不虚构能力）：
/// - 无真实 DOM（document 是垫片：cookie/location 可用，
///   querySelector 返回 null、createElement 返回空元素桩；真 DOM
///   解析走 WK）。URL/URLSearchParams/TextEncoder/TextDecoder/
///   setTimeout/setInterval/XMLHttpRequest（同步）/localStorage
///   为垫片实现，口径见 shim 注释。
/// - cay.http.* 返回 Promise（孤岛口径），但底层是同步请求：await
///   它不会让出到事件循环，请求期间代际队列被占、同代际其它同步
///   脚本排队；不需要 await 的场景优先 java.ajax/request。
/// - java.startBrowser/cay.webview.open 同步返回目标页 HTML 并做
///   登录 Cookie 检测（与 WK 桥同口径），不弹真实浏览器 UI。
/// - cay.login/cay.options 没有数据源，不提供（typeof 为 undefined），
///   不拿空对象冒充已登录/已配置。
/// - java.getString/getElements 等规则求值依赖规则引擎，JSContext
///   侧返回空垫片不报错；WK 内引擎自带实现时由 shim 合并保留真实现。
final class SyncScriptHost {
    /// 同步脚本错误：JS 异常、Promise 未决、超时隔离、熔断等统一走
    /// 这里，message 即 JS 侧 Error 文案，调用方原样上抛。
    struct ScriptError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 任务排队时所在代际被放弃（未执行、无副作用），内部重试信号。
    private struct GenerationAbandonedError: Error {}

    let sourceURL: String
    private let userAgent: String
    private let requiresKey: Bool
    /// 屏幕尺寸在 init 时缓存（runtime 在主线程构造），后台分发
    /// getWidth/getHeight 不碰 UIKit。
    private let screenWidth: Int
    private let screenHeight: Int

    /// 一个 JSContext 代际：独占串行队列与 context，死循环时整代放弃。
    private final class Generation {
        let id: Int
        let queue: DispatchQueue
        let context: JSContext
        var lastException: String?
        var libraryLoaded = false
        var abandoned = false
        /// 定时器登记（id → 到期时间/间隔毫秒），timerLock 保护；
        /// 回调本体存在 JS 侧 __phTimers，native 只管到期触发。
        let timerLock = NSLock()
        var timerDeadlines: [Int: Date] = [:]
        var timerIntervals: [Int: Double] = [:]
        init(id: Int) {
            self.id = id
            queue = DispatchQueue(
                label: "panghu.syncScript.generation.\(id)",
                qos: .userInitiated)
            context = JSContext()
        }
    }

    private let stateLock = NSLock()
    private var currentGeneration: Generation?
    private var nextGenerationID = 0
    /// jsLib 原文：新代际自动重载；载入死循环一次后 libraryPoisoned，
    /// 后续代际不再重载（防每代烧一条线程），@js 引用其函数会明确
    /// ReferenceError，WK 主链路不受影响。
    private var libraryScript: String?
    private var libraryPoisoned = false
    private var consecutiveTimeouts = 0
    private var circuitOpenUntil: Date?
    private var inFlightJobs = 0
    private var abandonedCount = 0

    /// 已放弃代际数（诊断用）。
    var abandonedGenerationCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return abandonedCount
    }

    /// jsLib 是否已载入当前代际（或已登记待新代际重载）。
    var libraryLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let generation = currentGeneration, generation.libraryLoaded {
            return true
        }
        return libraryScript != nil && !libraryPoisoned
    }

    init(sourceURL: String, userAgent: String, requiresKey: Bool = false) {
        self.sourceURL = sourceURL
        self.userAgent = userAgent
        self.requiresKey = requiresKey
        let bounds = UIScreen.main.bounds
        screenWidth = Int(bounds.width)
        screenHeight = Int(bounds.height)
    }

    // MARK: - 求值入口

    /// 同步求值一段脚本并直接返回结果（同步写法的落点）。
    /// 脚本可用顶层 `return 值`，也可按 Legado 习惯给 `result` 赋值
    /// （bindings 里的 result 是入参，未改动时不冒充返回值）。
    /// 脚本返回 Promise 时抛错并指明改用 evaluateAsync，不把
    /// Promise 对象当结果交出去。resetOperationTemp=true 时先清
    /// java.put 临时变量（单次操作作用域，孤岛 14.6 口径）；分段
    /// 求值同一操作时传 false。禁止主线程调用（死循环会卡 UI 到
    /// 超时），主线程请用 evaluateAsync。
    func evaluate(
        _ script: String,
        bindings: [String: Any] = [:],
        resetOperationTemp: Bool = true,
        timeoutSeconds: Double = 15
    ) throws -> Any? {
        guard !Thread.isMainThread else {
            throw ScriptError(message: "同步脚本 evaluate 不能在主线程调用（死循环会卡 UI），请改用 evaluateAsync")
        }
        return try waitSync(timeoutSeconds: timeoutSeconds + 2) { [self] in
            try await evaluateAsync(
                script, bindings: bindings,
                resetOperationTemp: resetOperationTemp,
                timeoutSeconds: timeoutSeconds, allowPromise: false)
        }
    }

    /// 后台求值：脚本可同步写法，也可 async/await（await cay.http.*、
    /// await fetch、await new Promise(setTimeout)）。看门狗超时立刻
    /// 返回明确错误并放弃该代际，下一次求值自动新代际重建（含 jsLib
    /// 重载），不堵 lane、不卡 UI。
    func evaluateAsync(
        _ script: String,
        bindings: [String: Any] = [:],
        resetOperationTemp: Bool = true,
        timeoutSeconds: Double = 30
    ) async throws -> Any? {
        try await evaluateAsync(
            script, bindings: bindings,
            resetOperationTemp: resetOperationTemp,
            timeoutSeconds: timeoutSeconds, allowPromise: true)
    }

    private func evaluateAsync(
        _ script: String,
        bindings: [String: Any],
        resetOperationTemp: Bool,
        timeoutSeconds: Double,
        allowPromise: Bool
    ) async throws -> Any? {
        // bindings 是 [String: Any] 非 Sendable，跨队列传递靠盒子在
        // 代际队列内消费；调用方在 await 期间不得改 bindings。
        let box = EvaluateBox(script: script, bindings: bindings,
                              resetOperationTemp: resetOperationTemp)
        return try await runJob(kind: .evaluate, timeoutSeconds: timeoutSeconds) { [self] generation in
            if box.resetOperationTemp { resetTempLocked(generation) }
            let value = try evaluateWrappedLocked(
                generation, script: box.script, bindings: box.bindings)
            guard Self.isThenable(value) else {
                return Self.foundationValue(value)
            }
            guard allowPromise else {
                throw ScriptError(message: "同步脚本返回了 Promise，同步求值拿不到结果；请改用 evaluateAsync，或把 cay.http.* 换成同步的 java.ajax/request")
            }
            return try awaitPromiseLocked(
                generation, promise: value,
                timeoutSeconds: max(1, timeoutSeconds - 0.5))
        }
    }

    /// 载入 jsLib 一类库脚本（顶层 function/var 落全局，后续求值
    /// 可见；代际放弃重建后自动重载）。同步版禁止主线程调用，
    /// prepare 请用 loadLibraryAsync / loadLibraryIfPresent。
    func loadLibrary(_ script: String, timeoutSeconds: Double = 10) throws {
        guard !Thread.isMainThread else {
            throw ScriptError(message: "jsLib 载入不能在主线程同步调用（死循环会卡 UI），请改用 loadLibraryAsync")
        }
        _ = try waitSync(timeoutSeconds: timeoutSeconds + 2) { [self] in
            try await loadLibraryAsync(script, timeoutSeconds: timeoutSeconds)
            return nil
        }
    }

    /// 后台载入 jsLib，看门狗隔离：载入死循环超时放弃代际并毒化
    /// jsLib（后续代际不再重载），调用方拿到明确错误决定降级。
    func loadLibraryAsync(
        _ script: String, timeoutSeconds: Double = 10
    ) async throws {
        stateLock.lock()
        let alreadyPoisoned = libraryPoisoned && libraryScript == script
        if libraryScript != script {
            libraryScript = script
            libraryPoisoned = false
        }
        stateLock.unlock()
        if alreadyPoisoned {
            throw ScriptError(message: "jsLib 此前载入超时已隔离，不再重试载入")
        }
        _ = try await runJob(kind: .library, timeoutSeconds: timeoutSeconds) { [self] generation in
            if !generation.libraryLoaded {
                stateLock.lock()
                let poisoned = libraryPoisoned
                stateLock.unlock()
                if poisoned {
                    throw ScriptError(message: "jsLib 载入超时已隔离，不再重试载入")
                }
                try loadLibraryLocked(generation, script: script)
            }
            return nil
        }
    }

    /// 从书源 rawJSON 取 jsLib 并后台载入；无 jsLib 返回 nil，
    /// 载入失败/超时返回错误文案（调用方只记诊断、不挡 WK 主链路）。
    func loadLibraryIfPresent(
        rawJSON: String, timeoutSeconds: Double = 10
    ) async -> String? {
        guard let data = rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let jsLib = dict["jsLib"] as? String,
              !jsLib.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        do {
            try await loadLibraryAsync(jsLib, timeoutSeconds: timeoutSeconds)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// 清 java.put 临时变量（操作结束时调）。非阻塞：只入队，
    /// 代际正忙/已放弃时自然失效，绝不在 dispose 路径上等锁卡主线程。
    func resetOperationState() {
        stateLock.lock()
        let generation = currentGeneration
        stateLock.unlock()
        guard let generation, !generation.abandoned else { return }
        generation.queue.async { [weak self] in
            guard let self, !generation.abandoned else { return }
            resetTempLocked(generation)
        }
    }

    /// 放弃当前代际（下次求值自动重建含 jsLib 重载）。非阻塞，
    /// 供 runtime 毒化/dispose 时隔离同步侧。
    func abandonCurrentGeneration(reason: String) {
        stateLock.lock()
        let generation = currentGeneration
        stateLock.unlock()
        if let generation {
            abandonGeneration(generation, reason: reason, countTimeout: false)
        }
    }

    /// 关闭宿主（runtime dispose）：放弃代际并清 jsLib 登记，
    /// 非阻塞，不等挂死线程。
    func shutdown() {
        stateLock.lock()
        let generation = currentGeneration
        currentGeneration = nil
        libraryScript = nil
        libraryPoisoned = false
        consecutiveTimeouts = 0
        circuitOpenUntil = nil
        stateLock.unlock()
        if let generation {
            abandonGeneration(generation, reason: "同步宿主关闭", countTimeout: false)
        }
    }

    /// 健康探活：有任务在途视为忙碌而非挂死（看门狗负责超时隔离），
    /// 空闲时 2 秒内求值 1 成功才算活；探活失败不毒化 WK lane，
    /// 同步侧下一次求值自会重建代际。
    func ping(timeoutSeconds: Double = 2) async -> Bool {
        stateLock.lock()
        let busy = inFlightJobs > 0
        stateLock.unlock()
        if busy { return true }
        let value = try? await evaluateAsync(
            "return 1;", timeoutSeconds: timeoutSeconds)
        return (value as? NSNumber)?.intValue == 1
    }

    // MARK: - WK 同步桥分发入口

    /// WK prompt 同步桥的原生落点：与 JSContext shim 同名同口径的
    /// 同步分发（crypto/encoding/变量/缓存/Cookie/同步网络等）。
    /// 网络类名字（httpSync/startBrowser/webviewajax/sleep）会阻塞
    /// 调用线程，调用方必须在后台线程调用（prompt 桥已如此）；
    /// 快名字任意线程可调。失败返回 ["__error": …]，与 JS shim
    /// 同步 throw 口径一致。
    func performSyncCall(name: String, args: [Any]) -> Any? {
        handleSync(name: name, args: args, generation: nil)
    }

    /// 异步桥兜底判断：该名字是否由同步分发面实现（未知名字保持
    /// 旧桥返回空串口径，不突然 reject 弄挂引擎）。
    func isSupportedSyncCall(_ name: String) -> Bool {
        if name.hasPrefix("crypto.") || name.hasPrefix("encoding.") {
            return true
        }
        return Self.supportedSyncNames.contains(name)
    }

    private static let supportedSyncNames: Set<String> = [
        "getVariable", "getVariableAll", "setVariable",
        "cache.get", "cache.set", "cache.remove",
        "cache.allget", "cache.allset", "cache.allremove",
        "cookie.get", "cookie.getCookie", "cookie.set", "cookie.setcookie",
        "cookie.remove", "cookie.removeCookie",
        "httpSync", "base64encode", "base64decode", "htmlToText",
        "getWebViewUA", "getsourceurl", "getLoginUser", "id", "device",
        "version", "buildNumber", "toTraditional", "toSimplified",
        "utf8ToGbkUrlEncoded", "log", "showToast", "showLongToast",
        "startBrowser", "startBrowserWithShouldOverrideUrlLoading",
        "startBrowserDp", "startBrowserDpwithHtml",
        "startBrowserDpWithShouldOverrideUrlLoading", "webviewajax",
        "sleep", "getWidth", "getHeight", "text", "addbook", "back",
        "voice", "showsvg", "getsvg", "addsvg", "searchbook",
        "getVerificationCode", "setHtml", "showvideoplay", "CookieJar",
        "getDirectoryList", "refreshContent", "refreshExplore",
        "openurl", "putLyric", "getReadBook", "getsearch",
        "getdurChapterIndex",
        "java.md5Encode", "java.md5Encode16", "java.base64Encode",
        "java.base64Decode", "java.hexDecodeToString", "java.encodeURI",
        "java.tripleDESEncodeBase64Str", "java.tripleDESDecodeStr",
        "java.tripleDESEncodeArgsBase64Str",
        "java.tripleDESDecodeArgsBase64Str",
        "java.getString", "java.getStringList", "java.getElements",
    ]

    // MARK: - 代际与看门狗

    private enum JobKind {
        case evaluate
        case library
    }

    private final class EvaluateBox {
        let script: String
        let bindings: [String: Any]
        let resetOperationTemp: Bool
        init(script: String, bindings: [String: Any], resetOperationTemp: Bool) {
            self.script = script
            self.bindings = bindings
            self.resetOperationTemp = resetOperationTemp
        }
    }

    /// 任务状态机：pending（排队）→ running（执行）→ finished；
    /// 看门狗对 pending 只取消、对 running 放弃代际。continuation
    /// 只恢复一次，迟到结果被 finished/timedOut 挡掉。
    private final class JobGate {
        enum Phase { case pending, running, finished, cancelled, timedOut }
        private var phase: Phase = .pending
        private var continuation: CheckedContinuation<Any?, Error>?
        private let gateLock = NSLock()
        init(_ continuation: CheckedContinuation<Any?, Error>) {
            self.continuation = continuation
        }
        /// 排队任务开始执行；已被看门狗取消则返回 false 跳过。
        func tryStart() -> Bool {
            gateLock.lock()
            defer { gateLock.unlock() }
            guard phase == .pending else { return false }
            phase = .running
            return true
        }
        /// 执行完成；已超时恢复过调用方则返回 false 丢弃结果。
        func finish() -> Bool {
            gateLock.lock()
            defer { gateLock.unlock() }
            guard phase == .running else { return false }
            phase = .finished
            return true
        }
        /// 看门狗触发：返回触发前的阶段供决定取消还是放弃代际。
        func timeout() -> Phase {
            gateLock.lock()
            defer { gateLock.unlock() }
            switch phase {
            case .pending:
                phase = .cancelled
                return .pending
            case .running:
                phase = .timedOut
                return .running
            case .finished, .cancelled, .timedOut:
                return .finished
            }
        }
        func resume(returning value: Any?) {
            gateLock.lock()
            let pending = continuation
            continuation = nil
            gateLock.unlock()
            pending?.resume(returning: value)
        }
        func resume(throwing error: Error) {
            gateLock.lock()
            let pending = continuation
            continuation = nil
            gateLock.unlock()
            pending?.resume(throwing: error)
        }
    }

    /// 在代际队列上跑一个任务并套看门狗；排队时被放弃自动换新
    /// 代际重试一次（未执行、无副作用），执行超时不重试（副作用
    /// 可能已发生），调用方拿明确超时错误。
    private func runJob(
        kind: JobKind,
        timeoutSeconds: Double,
        work: @escaping (Generation) throws -> Any?
    ) async throws -> Any? {
        do {
            return try await runJobOnce(
                kind: kind, timeoutSeconds: timeoutSeconds, work: work)
        } catch is GenerationAbandonedError {
            do {
                return try await runJobOnce(
                    kind: kind, timeoutSeconds: timeoutSeconds, work: work)
            } catch is GenerationAbandonedError {
                throw ScriptError(message: "同步宿主连续隔离重建中，请重试")
            }
        }
    }

    private func runJobOnce(
        kind: JobKind,
        timeoutSeconds: Double,
        work: @escaping (Generation) throws -> Any?
    ) async throws -> Any? {
        try checkCircuit()
        let generation = acquireGeneration()
        stateLock.lock()
        inFlightJobs += 1
        stateLock.unlock()
        defer {
            stateLock.lock()
            inFlightJobs -= 1
            stateLock.unlock()
        }
        let timeout = max(0.5, timeoutSeconds)
        return try await withCheckedThrowingContinuation { continuation in
            let gate = JobGate(continuation)
            let watchdog = DispatchWorkItem { [weak self] in
                guard let self else {
                    gate.resume(throwing: ScriptError(message: "同步宿主已关闭"))
                    return
                }
                switch gate.timeout() {
                case .pending:
                    // 还没开始执行：只取消本任务，不误杀在跑任务，
                    // 也不放弃代际（在跑任务有自己的看门狗）。
                    gate.resume(throwing: ScriptError(
                        message: "同步脚本排队超时（\(Int(timeout)) 秒，未执行），同组有长任务在跑"))
                case .running:
                    if kind == .library {
                        markLibraryPoisoned()
                    }
                    abandonGeneration(
                        generation,
                        reason: "同步脚本执行超时（\(Int(timeout)) 秒），已隔离放弃该代际",
                        countTimeout: true)
                    gate.resume(throwing: ScriptError(
                        message: "同步脚本求值超时（\(Int(timeout)) 秒），已隔离重建同步宿主，请重试"))
                case .finished, .cancelled, .timedOut:
                    break
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + timeout, execute: watchdog)
            generation.queue.async { [weak self] in
                guard gate.tryStart() else { return }
                guard !generation.abandoned else {
                    watchdog.cancel()
                    gate.resume(throwing: GenerationAbandonedError())
                    return
                }
                do {
                    let value = try work(generation)
                    watchdog.cancel()
                    if gate.finish() {
                        self?.noteJobSucceeded()
                        gate.resume(returning: value)
                    }
                } catch {
                    watchdog.cancel()
                    if gate.finish() {
                        gate.resume(throwing: error)
                    }
                }
            }
        }
    }

    /// 取当前代际，没有/已放弃就建新代际：装 shim、登记 jsLib
    /// 首任务重载（带独立看门狗，载入死循环不堵后续任务无期限）。
    private func acquireGeneration() -> Generation {
        stateLock.lock()
        if let generation = currentGeneration, !generation.abandoned {
            stateLock.unlock()
            return generation
        }
        nextGenerationID += 1
        let generation = Generation(id: nextGenerationID)
        currentGeneration = generation
        let pendingLibrary = libraryPoisoned ? nil : libraryScript
        // 持锁装 shim 并登记 jsLib 首任务：并发取同一新代际的调用方
        // 等锁后拿到的是已装好、jsLib 已排在求值前的代际，不会与
        // shim 安装并发使用 JSContext。shim 安装只调快宿主名
        // （getsourceurl/UA/version/id），不回入 stateLock。
        generation.context.exceptionHandler = { [weak generation] _, exception in
            generation?.lastException = exception?.toString() ?? "未知 JS 异常"
        }
        installNativeCall(generation: generation)
        generation.lastException = nil
        _ = generation.context.evaluateScript(Self.shimJS)
        if let error = generation.lastException {
            recordDiagnostic("同步宿主 shim 安装失败：\(error)")
            generation.lastException = nil
        }
        if let pendingLibrary {
            enqueueLibraryLoad(generation: generation, script: pendingLibrary)
        }
        stateLock.unlock()
        return generation
    }

    /// jsLib 重载首任务：独立看门狗 10 秒，载入死循环放弃代际并
    /// 毒化 jsLib，后续代际不再重载、不再烧线程。
    private func enqueueLibraryLoad(generation: Generation, script: String) {
        let gate = JobGateBox()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, gate.timeout() == .running else { return }
            markLibraryPoisoned()
            abandonGeneration(
                generation,
                reason: "jsLib 重载超时，已隔离放弃该代际且不再重载 jsLib",
                countTimeout: true)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + 10, execute: watchdog)
        generation.queue.async { [weak self] in
            guard gate.tryStart() else { return }
            guard let self, !generation.abandoned else {
                watchdog.cancel()
                return
            }
            do {
                try loadLibraryLocked(generation, script: script)
            } catch {
                recordDiagnostic(
                    "同步宿主 jsLib 重载失败：\(error.localizedDescription)")
            }
            watchdog.cancel()
            _ = gate.finish()
        }
    }

    /// 无 continuation 的任务状态盒（jsLib 重载/定时器回调看门狗用）。
    private final class JobGateBox {
        enum Phase { case pending, running, finished, cancelled, timedOut }
        private var phase: Phase = .pending
        private let boxLock = NSLock()
        func tryStart() -> Bool {
            boxLock.lock()
            defer { boxLock.unlock() }
            guard phase == .pending else { return false }
            phase = .running
            return true
        }
        func finish() -> Bool {
            boxLock.lock()
            defer { boxLock.unlock() }
            guard phase == .running else { return false }
            phase = .finished
            return true
        }
        func timeout() -> Phase {
            boxLock.lock()
            defer { boxLock.unlock() }
            switch phase {
            case .pending:
                phase = .cancelled
                return .pending
            case .running:
                phase = .timedOut
                return .running
            case .finished, .cancelled, .timedOut:
                return .finished
            }
        }
    }

    private func abandonGeneration(
        _ generation: Generation, reason: String, countTimeout: Bool
    ) {
        stateLock.lock()
        if currentGeneration === generation {
            currentGeneration = nil
        }
        let firstAbandon = !generation.abandoned
        generation.abandoned = true
        if firstAbandon {
            abandonedCount += 1
            if countTimeout {
                consecutiveTimeouts += 1
                if consecutiveTimeouts >= 3 {
                    circuitOpenUntil = Date().addingTimeInterval(20)
                }
            }
        }
        let circuitUntil = circuitOpenUntil
        stateLock.unlock()
        generation.timerLock.lock()
        generation.timerDeadlines.removeAll()
        generation.timerIntervals.removeAll()
        generation.timerLock.unlock()
        if firstAbandon {
            recordDiagnostic(
                "\(reason)（代际 \(generation.id)）"
                    + (circuitUntil != nil && countTimeout
                        ? "，连续超时熔断 20 秒" : ""))
        }
    }

    private func markLibraryPoisoned() {
        stateLock.lock()
        libraryPoisoned = true
        stateLock.unlock()
    }

    private func checkCircuit() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let until = circuitOpenUntil else { return }
        if Date() < until {
            throw ScriptError(message: "同步脚本连续超时已熔断，请稍后重试")
        }
        circuitOpenUntil = nil
        consecutiveTimeouts = 0
    }

    private func noteJobSucceeded() {
        stateLock.lock()
        consecutiveTimeouts = 0
        circuitOpenUntil = nil
        stateLock.unlock()
    }

    private func recordDiagnostic(_ message: String) {
        DispatchQueue.main.async {
            Diagnostics.shared.record("SOURCE", message)
        }
    }

    /// 同步版 evaluate/loadLibrary 的等待桥：后台线程信号量等异步
    /// 版结果，看门狗保证异步版必在超时内返回，这里再加余量兜底。
    private func waitSync(
        timeoutSeconds: Double,
        operation: @escaping () async throws -> Any?
    ) throws -> Any? {
        let semaphore = DispatchSemaphore(value: 0)
        let box = WaitBox()
        Task {
            do {
                box.value = try await operation()
            } catch {
                box.error = error
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            throw ScriptError(message: "同步脚本等待超时，已隔离重建同步宿主，请重试")
        }
        if let error = box.error { throw error }
        return box.value
    }

    private final class WaitBox {
        var value: Any?
        var error: Error?
    }

    // MARK: - 求值内部（代际队列内执行）

    private func loadLibraryLocked(
        _ generation: Generation, script: String
    ) throws {
        generation.lastException = nil
        _ = generation.context.evaluateScript(script)
        if let error = generation.lastException {
            generation.lastException = nil
            throw ScriptError(message: "jsLib 载入失败：\(error)")
        }
        generation.libraryLoaded = true
    }

    /// 等 Promise 落定：then 回调是微任务，每轮空求值排空微任务
    /// 队列，并触发到期 setTimeout/setInterval 回调（垫片定时器
    /// 在本线程触发，不与代际队列上的其它求值交错）。
    /// cay.http/fetch 底层同步请求、Promise 已 resolved，一般首轮
    /// 即落定；永不落定的 Promise 到超时抛错，不无限等。
    private func awaitPromiseLocked(
        _ generation: Generation, promise: JSValue, timeoutSeconds: Double
    ) throws -> Any? {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<Any?, Error>?
        let onFulfilled: @convention(block) (JSValue) -> Void = { value in
            outcome = .success(SyncScriptHost.foundationValue(value))
            semaphore.signal()
        }
        let onRejected: @convention(block) (JSValue) -> Void = { value in
            outcome = .failure(ScriptError(
                message: value.isUndefined || value.isNull
                    ? "同步脚本 Promise 被拒绝（无原因）"
                    : value.toString() ?? "同步脚本 Promise 被拒绝"))
            semaphore.signal()
        }
        _ = promise.invokeMethod("then", withArguments: [onFulfilled, onRejected])
        let deadline = Date().addingTimeInterval(max(1, timeoutSeconds))
        while semaphore.wait(timeout: .now() + 0.02) == .timedOut {
            if Date() >= deadline {
                throw ScriptError(message: "同步脚本 Promise 超时未落定（\(Int(timeoutSeconds)) 秒）")
            }
            fireDueTimersLocked(generation)
            generation.lastException = nil
            _ = generation.context.evaluateScript("void 0")
            if let error = generation.lastException {
                generation.lastException = nil
                throw ScriptError(message: error)
            }
        }
        switch outcome {
        case .success(let value): return value
        case .failure(let error): throw error
        case nil: throw ScriptError(message: "同步脚本 Promise 落定但无结果")
        }
    }

    /// 包一层函数求值：允许顶层 return；无 return 时取被改动的
    /// 全局 result（Legado 习惯）。脚本内的顶层 function/var 只活
    /// 在本次求值里，跨求值共享走 jsLib 或 java.put/source 变量。
    private func evaluateWrappedLocked(
        _ generation: Generation, script: String, bindings: [String: Any]
    ) throws -> JSValue {
        for (key, value) in bindings {
            generation.context.setObject(value, forKeyedSubscript: key as NSString)
        }
        if bindings["baseUrl"] == nil {
            generation.context.setObject(
                sourceURL, forKeyedSubscript: "baseUrl" as NSString)
        }
        let wrapped = """
        (function () {
          var __phResultBefore = (typeof result !== 'undefined') ? result : undefined;
          var __phReturned = (function () {
        \(script)
          })();
          if (__phReturned !== undefined) return __phReturned;
          if (typeof result !== 'undefined' && result !== __phResultBefore) return result;
          return undefined;
        })()
        """
        generation.lastException = nil
        guard let value = generation.context.evaluateScript(wrapped) else {
            throw ScriptError(message: generation.lastException ?? "同步脚本求值失败")
        }
        if let error = generation.lastException {
            generation.lastException = nil
            throw ScriptError(message: error)
        }
        return value
    }

    private func resetTempLocked(_ generation: Generation) {
        generation.lastException = nil
        _ = generation.context.evaluateScript(
            "if (typeof __phResetTemp === 'function') __phResetTemp();")
        generation.lastException = nil
    }

    private static func isThenable(_ value: JSValue) -> Bool {
        guard value.isObject, !value.isNull else { return false }
        guard let then = value.forProperty("then") else { return false }
        return then.isObject
    }

    /// JSValue → Foundation 值（NSDictionary/NSArray 归一成
    /// [String: Any]/[Any]，undefined → nil，嵌套 undefined/null
    /// 保留 NSNull 由 toObject 口径决定）。
    private static func foundationValue(_ value: JSValue) -> Any? {
        if value.isUndefined { return nil }
        if value.isNull { return NSNull() }
        return normalize(value.toObject())
    }

    private static func normalize(_ value: Any?) -> Any? {
        switch value {
        case nil:
            return nil
        case let dict as NSDictionary:
            var out: [String: Any] = [:]
            for (key, element) in dict {
                out[String(describing: key)] = normalize(element) ?? NSNull()
            }
            return out
        case let array as NSArray:
            return array.map { normalize($0) ?? NSNull() }
        case let text as NSString:
            return text as String
        default:
            return value
        }
    }

    // MARK: - 定时器垫片（setTimeout/setInterval）

    /// 登记定时器并排到期触发任务；回调死循环有独立看门狗
    /// （10 秒）放弃代际，不堵后续求值无期限。
    private func registerTimer(
        generation: Generation, id: Int, delayMs: Double, intervalMs: Double?
    ) {
        let delay = max(0, delayMs) / 1000
        generation.timerLock.lock()
        generation.timerDeadlines[id] = Date().addingTimeInterval(delay)
        if let intervalMs {
            generation.timerIntervals[id] = max(10, intervalMs)
        } else {
            generation.timerIntervals.removeValue(forKey: id)
        }
        generation.timerLock.unlock()
        scheduleTimerFire(generation: generation, id: id, delay: delay)
    }

    private func unregisterTimer(generation: Generation, id: Int) {
        generation.timerLock.lock()
        generation.timerDeadlines.removeValue(forKey: id)
        generation.timerIntervals.removeValue(forKey: id)
        generation.timerLock.unlock()
    }

    private func scheduleTimerFire(
        generation: Generation, id: Int, delay: Double
    ) {
        let gate = JobGateBox()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, gate.timeout() == .running else { return }
            abandonGeneration(
                generation,
                reason: "同步脚本定时器回调执行超时，已隔离放弃该代际",
                countTimeout: true)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + delay + 10, execute: watchdog)
        generation.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard gate.tryStart() else { return }
            guard let self, !generation.abandoned else {
                watchdog.cancel()
                return
            }
            fireTimerLocked(generation, id: id)
            watchdog.cancel()
            _ = gate.finish()
        }
    }

    /// 触发一个到期定时器（代际队列内）：一次性的先注销再触发，
    /// 间隔的先排下一期再触发，回调里 clearInterval 能生效。
    private func fireTimerLocked(_ generation: Generation, id: Int) {
        generation.timerLock.lock()
        guard let deadline = generation.timerDeadlines[id] else {
            generation.timerLock.unlock()
            return
        }
        if deadline > Date().addingTimeInterval(0.005) {
            generation.timerLock.unlock()
            return
        }
        let interval = generation.timerIntervals[id]
        if let interval {
            generation.timerDeadlines[id] =
                Date().addingTimeInterval(interval / 1000)
        } else {
            generation.timerDeadlines.removeValue(forKey: id)
        }
        generation.timerLock.unlock()
        if let interval {
            scheduleTimerFire(
                generation: generation, id: id, delay: interval / 1000)
        }
        generation.lastException = nil
        _ = generation.context.evaluateScript(
            "if (typeof __phFireTimer === 'function') __phFireTimer(\(id));")
        if let error = generation.lastException {
            generation.lastException = nil
            recordDiagnostic("同步脚本定时器回调异常：\(error)")
        }
    }

    /// Promise 等待泵里触发全部到期定时器（同一线程，不交错）。
    private func fireDueTimersLocked(_ generation: Generation) {
        generation.timerLock.lock()
        let now = Date()
        let due = generation.timerDeadlines
            .filter { $0.value <= now }
            .map { $0.key }
        generation.timerLock.unlock()
        for id in due {
            fireTimerLocked(generation, id: id)
        }
    }

    // MARK: - 原生分发（JS shim 的 __phSyncCall 落点）

    private func installNativeCall(generation: Generation) {
        let call: @convention(block) (String, JSValue) -> JSValue = { [weak self, weak generation] name, argsValue in
            guard let self, let generation else {
                return JSValue(undefinedIn: argsValue.context)
            }
            let rawArgs = argsValue.toArray() ?? []
            let args = rawArgs.map { SyncScriptHost.normalize($0) ?? NSNull() }
            let result = self.handleSync(name: name, args: args, generation: generation)
            if let result {
                return JSValue(object: result, in: generation.context)
                    ?? JSValue(undefinedIn: generation.context)
            }
            return JSValue(undefinedIn: generation.context)
        }
        generation.context.setObject(
            call, forKeyedSubscript: "__phSyncCall" as NSString)
    }

    /// 同步分发：与 WK 桥同名同口径（crypto/encoding 复用
    /// OfflineScriptCrypto，算法与参数校验只有一份实现）；失败返回
    /// ["__error": …]，JS shim 同步 throw，脚本 try/catch 可接。
    private func handleSync(
        name: String, args: [Any], generation: Generation?
    ) -> Any? {
        if let crypto = OfflineScriptCrypto.handle(name: name, args: args) {
            return crypto
        }
        switch name {
        case "getVariable":
            let key = Self.text(args.first)
            if let json = OfflineSourceVars.jsonValue(sourceURL, key) {
                return json
            }
            return OfflineSourceVars.value(sourceURL, key)
        case "getVariableAll":
            let all = OfflineSourceVars.allVariables(sourceURL)
            let data = try? JSONSerialization.data(withJSONObject: all)
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        case "setVariable":
            let key = Self.text(args.first)
            let raw = args.dropFirst().first
            if raw == nil || raw is NSNull {
                OfflineSourceVars.setValue(nil, forKey: key, sourceURL: sourceURL)
                return ""
            }
            if let value = raw as? String {
                OfflineSourceVars.setValue(value, forKey: key, sourceURL: sourceURL)
                return value
            }
            OfflineSourceVars.setJSONValue(raw, forKey: key, sourceURL: sourceURL)
            return raw ?? ""
        case "cache.get":
            let key = Self.text(args.first)
            if let json = OfflineSourceVars.cacheJSONValue(sourceURL, key) {
                return json
            }
            return cacheValue(key)
        case "cache.set":
            let key = Self.text(args.first)
            let raw = args.dropFirst().first
            if raw == nil || raw is NSNull {
                OfflineSourceVars.setCacheValue(nil, forKey: key, sourceURL: sourceURL)
            } else if let value = raw as? String {
                OfflineSourceVars.setCacheValue(value, forKey: key, sourceURL: sourceURL)
            } else {
                OfflineSourceVars.setCacheJSONValue(raw, forKey: key, sourceURL: sourceURL)
            }
            return ""
        case "cache.remove":
            OfflineSourceVars.setCacheValue(
                nil, forKey: Self.text(args.first), sourceURL: sourceURL)
            return ""
        case "cache.allget":
            return UserDefaults.standard.string(
                forKey: "offline.globalCache." + Self.text(args.first)) ?? ""
        case "cache.allset":
            UserDefaults.standard.set(
                Self.text(args.dropFirst().first),
                forKey: "offline.globalCache." + Self.text(args.first))
            return ""
        case "cache.allremove":
            UserDefaults.standard.removeObject(
                forKey: "offline.globalCache." + Self.text(args.first))
            return ""
        case "cookie.get", "cookie.getCookie":
            guard let url = Self.cookieURL(Self.text(args.first)),
                  let cookies = HTTPCookieStorage.shared.cookies(for: url)
            else { return "" }
            return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        case "cookie.set", "cookie.setcookie":
            setCookies(urlText: Self.text(args.first),
                       nameValue: Self.text(args.dropFirst().first))
            return ""
        case "cookie.remove", "cookie.removeCookie":
            if let url = Self.cookieURL(Self.text(args.first)) {
                for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] {
                    HTTPCookieStorage.shared.deleteCookie(cookie)
                }
                // WK 侧删除要上主线程（WebKit 对象线程口径）。
                DispatchQueue.main.async { CookieSync.removeCookies(for: url) }
            }
            return ""
        case "httpSync":
            return performHTTPSync(args.first as? [String: Any] ?? [:])
        case "base64encode":
            return Data(Self.text(args.first).utf8).base64EncodedString()
        case "base64decode":
            let text = Self.text(args.first)
            if let data = OfflineScriptCrypto.decodeBase64(text),
               let decoded = String(data: data, encoding: .utf8) {
                return decoded
            }
            return ["__error": "Base64 解码失败"]
        case "htmlToText":
            return Self.htmlToText(Self.text(args.first))
        case "getWebViewUA":
            return userAgent
        case "getsourceurl":
            return sourceURL
        case "getLoginUser":
            return OfflineSourceVars.value(sourceURL, "loginUser")
        case "id":
            return OfflineSourceVars.deviceID(sourceURL: sourceURL)
        case "device":
            return "ios"
        case "version":
            return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        case "buildNumber":
            return Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        case "toTraditional", "toSimplified":
            // 与 WK 桥同口径的直通（无繁简转换表，不冒充已转换）。
            return Self.text(args.first)
        case "utf8ToGbkUrlEncoded":
            return Self.text(args.first).addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) ?? ""
        case "log", "showToast", "showLongToast":
            let message = args.map { Self.text($0) }.joined(separator: " ")
            DispatchQueue.main.async {
                Diagnostics.shared.record("SOURCE", "书源日志：\(message)")
            }
            return ""
        case "startBrowser", "startBrowserWithShouldOverrideUrlLoading",
             "startBrowserDp", "startBrowserDpwithHtml",
             "startBrowserDpWithShouldOverrideUrlLoading":
            return startBrowserSync(args)
        case "webviewajax":
            return webviewAjaxSync(args)
        case "sleep":
            // java.sleep 同步睡当前后台线程，封顶 10 秒防书源长睡占 lane。
            let ms = min(10_000, max(0, (args.first as? NSNumber)?.doubleValue ?? 0))
            if ms > 0 { Thread.sleep(forTimeInterval: ms / 1000) }
            return ""
        case "setTimeout", "setInterval":
            // 定时器垫片只在 JSContext 代际内成立；WK 有原生定时器，
            // prompt 桥不会收到这类名字，收到也只登记失败返回 id。
            let timerID = (args.first as? NSNumber)?.intValue ?? 0
            let delay = (args.dropFirst().first as? NSNumber)?.doubleValue ?? 0
            if let generation, timerID > 0 {
                registerTimer(
                    generation: generation, id: timerID, delayMs: delay,
                    intervalMs: name == "setInterval" ? delay : nil)
            }
            return timerID
        case "clearTimeout", "clearInterval":
            if let generation,
               let timerID = (args.first as? NSNumber)?.intValue {
                unregisterTimer(generation: generation, id: timerID)
            }
            return ""
        case "getWidth":
            return screenWidth
        case "getHeight":
            return screenHeight
        case "text", "addbook", "back", "voice", "showsvg", "searchbook",
             "getVerificationCode", "setHtml", "showvideoplay":
            // UI/阅读器动作类宿主名：同步垫片不报错、无副作用返回空，
            // 与 WK 桥同口径（真动作由 App 其它路径承接）。
            return ""
        case "getsvg", "addsvg":
            return [Any]()
        case "CookieJar":
            return true
        case "getDirectoryList":
            let bookUrl = Self.text(args.first)
            let chapters = ReaderCache.loadTOC(bookUrl: bookUrl) ?? []
            return chapters.map {
                ["index": $0.index, "name": $0.title, "url": $0.url] as [String: Any]
            }
        case "refreshContent", "refreshExplore":
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .phShelfChanged, object: nil)
            }
            return ""
        case "openurl":
            let raw = Self.text(args.first)
            if let url = URL(string: raw) {
                DispatchQueue.main.async {
                    UIApplication.shared.open(url)
                }
            }
            return true
        case "putLyric":
            let book = Self.text(args.first)
            let index = Self.text(args.dropFirst().first)
            let lyric = Self.text(args.dropFirst(2).first)
            UserDefaults.standard.set(
                lyric, forKey: "offline.lyric.\(book).\(index)")
            return true
        case "getReadBook", "getsearch":
            return Self.text(args.first)
        case "getdurChapterIndex":
            return args.first ?? 0
        case "java.getString":
            // 规则求值依赖规则引擎 DOM/JSON 解析，JSContext 侧给空
            // 垫片不报错；WK 内引擎自带实现时 shim 合并保留真实现。
            return ""
        case "java.getStringList", "java.getElements":
            return [Any]()
        default:
            return ["__error": "同步宿主未实现：\(name)"]
        }
    }

    /// java.startBrowser 同步版：原生 HTTP 拉目标页返回 HTML，
    /// 前后比对 Cookie 做登录成功检测（与 WK 桥同口径），不弹
    /// 真实浏览器。只允许后台线程（同步网络口径）。
    private func startBrowserSync(_ args: [Any]) -> Any {
        if Thread.isMainThread {
            return ["__error": "startBrowser 同步拉页不能在主线程执行"]
        }
        let rawURL = Self.text(args.first)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let target = URL(string: rawURL.contains("://") ? rawURL : "https://" + rawURL)
            ?? URL(string: sourceURL)
        let before = CookieSync.snapshot(for: target)
        var opts: [String: Any] = ["url": rawURL, "method": "GET"]
        if args.count > 2 {
            let headerText = Self.text(args[2])
            if let data = headerText.data(using: .utf8),
               let headers = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                opts["headers"] = headers
            }
        }
        let result = performHTTPSync(opts)
        guard let dict = result as? [String: Any] else { return "" }
        if dict["__error"] != nil { return dict }
        let html = Self.text(dict["body"])
        let source = sourceURL
        DispatchQueue.main.async {
            CookieSync.checkLoginSuccess(
                sourceURL: source, before: before, url: target, html: html)
        }
        return html
    }

    /// webviewajax 同步版：POST 拉页返回正文（WK 桥同口径）。
    private func webviewAjaxSync(_ args: [Any]) -> Any {
        if Thread.isMainThread {
            return ["__error": "webviewajax 同步拉页不能在主线程执行"]
        }
        var opts: [String: Any] = [
            "url": Self.text(args.first), "method": "POST",
            "body": args.count > 2 ? Self.text(args[2]) : "",
        ]
        if args.count > 3 {
            let headerText = Self.text(args[3])
            if let data = headerText.data(using: .utf8),
               let headers = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                opts["headers"] = headers
            }
        }
        let result = performHTTPSync(opts)
        guard let dict = result as? [String: Any] else { return "" }
        if dict["__error"] != nil { return dict }
        return Self.text(dict["body"])
    }

    /// cache 特殊键口径与 WebSourceRuntime.cacheValue 对齐：密钥类
    /// 键以共享变量为准（用户刚改钥时旧 cache 不冒充新钥），
    /// pyqdDid 单飞生成，qdAuthToken/LoginInfo 现算。
    private func cacheValue(_ key: String) -> String {
        let shared = OfflineSourceVars.cacheValue(sourceURL, key)
        let keyValue = OfflineSourceVars.key(for: sourceURL)
        if (key == "pyqdKey" || key == "qdAuthKey"), !keyValue.isEmpty {
            return keyValue
        }
        if !shared.isEmpty { return shared }
        switch key {
        case "pyqdKey", "qdAuthKey":
            return keyValue
        case "pyqdDid":
            return OfflineSourceVars.deviceID(sourceURL: sourceURL)
        case "qdAuthToken":
            guard !keyValue.isEmpty else { return "" }
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            guard let mac = OfflineScriptCrypto.handle(
                name: "crypto.md5", args: ["\(keyValue)|\(stamp)"]) as? String
            else { return "" }
            return mac
        case "LoginInfo":
            guard !keyValue.isEmpty else { return "" }
            return "{\"书源密钥\":\"\(keyValue)\",\"key\":\"\(keyValue)\"}"
        default:
            return ""
        }
    }

    private func setCookies(urlText: String, nameValue: String) {
        guard let url = Self.cookieURL(urlText) else { return }
        for pair in nameValue.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2, !parts[0].isEmpty else { continue }
            guard let cookie = HTTPCookie(properties: [
                .originURL: url, .name: parts[0],
                .value: parts[1], .path: "/",
            ]) else { continue }
            // 原生存储同步写（后续 cookie.get/http 立刻可见），WK
            // 存储异步上主线程双写（lane 重建不丢）。
            HTTPCookieStorage.shared.setCookie(cookie)
            DispatchQueue.main.async { CookieSync.setCookieBoth(cookie) }
        }
    }

    /// Cookie 的 url 可为完整 URL 或裸域名（孤岛口径：裸域名按
    /// HTTPS 处理）；相对路径不按 baseUrl 解析，返回 nil。
    private static func cookieURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains("://") { return URL(string: text) }
        if text.hasPrefix("/") { return nil }
        return URL(string: "https://" + text)
    }

    // MARK: - 同步 HTTP（java.ajax/request/cay.http/fetch 底层）

    /// 信号量等 URLSession：只允许后台线程（主线程直接报错，不卡
    /// UI、不假同步）。超时封顶 30 秒并 cancel 任务；响应 Cookie
    /// 由 URLSession 写回 HTTPCookieStorage.shared（默认配置口径），
    /// 请求合并共享 Cookie、手动 Cookie 头优先（孤岛口径）。
    private func performHTTPSync(_ opts: [String: Any]) -> Any {
        if Thread.isMainThread {
            return ["__error": "同步网络（java.ajax/request）不能在主线程执行；请走 runtime.evaluateSyncScript（后台求值）或 WK 路径的 await cay.http"]
        }
        let rawURL = Self.text(opts["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = rawURL.contains("://")
            ? rawURL
            : (URL(string: rawURL, relativeTo: URL(string: sourceURL))?.absoluteString ?? rawURL)
        guard let url = URL(string: resolved),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ["__error": "无效地址：\(rawURL)"]
        }
        let method = Self.text(opts["method"]).isEmpty
            ? "GET" : Self.text(opts["method"]).uppercased()
        let timeout = min(30, max(1, (opts["timeout"] as? NSNumber)?.doubleValue ?? 20))
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if !sourceURL.isEmpty {
            request.setValue(sourceURL, forHTTPHeaderField: "Referer")
        }
        var hasCookieHeader = false
        if let headers = opts["headers"] as? [String: Any] {
            for (key, value) in headers {
                if key.lowercased() == "cookie" { hasCookieHeader = true }
                request.setValue(Self.text(value), forHTTPHeaderField: key)
            }
        }
        if !hasCookieHeader,
           let cookie = HTTPCookieStorage.shared.cookies(for: url)?
            .map({ "\($0.name)=\($0.value)" }).joined(separator: "; "),
           !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if method != "GET", method != "HEAD" {
            let body = Self.text(opts["body"])
            if !body.isEmpty {
                request.httpBody = Data(body.utf8)
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue(
                        "application/x-www-form-urlencoded",
                        forHTTPHeaderField: "Content-Type")
                }
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        var resultData: Data?
        var resultResponse: URLResponse?
        var resultError: Error?
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            resultData = data
            resultResponse = response
            resultError = error
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 5) == .timedOut {
            task.cancel()
            return ["__error": "同步请求超时（\(Int(timeout)) 秒）：\(resolved)"]
        }
        if let resultError {
            return ["__error": resultError.localizedDescription]
        }
        let data = resultData ?? Data()
        let http = resultResponse as? HTTPURLResponse
        if http?.statusCode == 401, requiresKey {
            OfflineSourceVars.markKeyInvalid(sourceURL: sourceURL)
        }
        var headers: [String: String] = [:]
        http?.allHeaderFields.forEach { key, value in
            headers[String(describing: key)] = String(describing: value)
        }
        let body = Self.decodeText(
            data, charset: Self.text(opts["charset"]),
            contentType: http?.value(forHTTPHeaderField: "Content-Type"))
        // 孤岛 cay.http 形状 {status,url,headers,body} 为主，
        // statusCode/data/bodyBase64 为兼容别名（WK 桥/fetch 用）。
        return [
            "status": http?.statusCode ?? 0,
            "statusCode": http?.statusCode ?? 0,
            "url": resultResponse?.url?.absoluteString ?? resolved,
            "headers": headers,
            "body": body,
            "data": body,
            "bodyBase64": data.base64EncodedString(),
        ]
    }

    /// 响应文本解码：显式 charset > Content-Type charset > UTF-8 >
    /// GB18030 兜底（中文站点常见 GBK，UTF-8 解不出时不返回乱码空串）。
    private static func decodeText(_ data: Data, charset: String, contentType: String?) -> String {
        var name = charset.lowercased()
        if name.isEmpty, let contentType,
           let range = contentType.lowercased().range(of: "charset=") {
            name = String(contentType[range.upperBound...])
                .split(separator: ";").first.map(String.init) ?? ""
            name = name.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        }
        if name.contains("gb") || name.contains("big5") {
            let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(0x0632) /* GB_18030_2000 */))
            if let text = String(data: data, encoding: encoding) { return text }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(0x0632) /* GB_18030_2000 */))
        return String(data: data, encoding: gb) ?? ""
    }

    private static func text(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return String(describing: value)
    }

    private static func htmlToText(_ html: String) -> String {
        html
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - JS shim（同步版，与 WK 版 OfflineScriptHostShim 同名同形）

    /// 与 WK shim 同名同形：全部同步返回（__phSyncCall 直接拿值，
    /// __error 同步 throw）；cay.http/fetch 按孤岛口径返回 Promise，
    /// 但底层请求已同步完成、Promise 已 resolved。java.ajax/request
    /// 同步返回响应体字符串（孤岛/Legado 口径）。
    private static let shimJS = """
    (function () {
      var root = (typeof globalThis !== 'undefined') ? globalThis : this;
      root.window = root;
      function call(name) {
        var args = Array.prototype.slice.call(arguments, 1);
        var result = __phSyncCall(name, args);
        if (result && typeof result === 'object' && result.__error) {
          throw new Error(result.__error);
        }
        return result;
      }
      function httpSync(opts) {
        return call('httpSync', opts || {});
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
      root.cay = root.cay || {};
      root.cay.crypto = {
        md5: function (t) { return call('crypto.md5', String(t)); },
        sha1: function (t) { return call('crypto.sha1', String(t)); },
        sha256: function (t) { return call('crypto.sha256', String(t)); },
        sha512: function (t) { return call('crypto.sha512', String(t)); },
        hmac: function (a, k, t) { return call('crypto.hmac', String(a), String(k), String(t)); },
        aesEncrypt: function (o) { return call('crypto.aesEncrypt', o || {}); },
        aesDecrypt: function (o) { return call('crypto.aesDecrypt', o || {}); },
        tripleDesEncrypt: function (o) { return call('crypto.tripleDesEncrypt', o || {}); },
        tripleDesDecrypt: function (o) { return call('crypto.tripleDesDecrypt', o || {}); }
      };
      root.cay.encoding = {
        base64Encode: function (t) { return call('encoding.base64Encode', String(t)); },
        base64Decode: function (t) { return call('encoding.base64Decode', String(t)); },
        hexEncode: function (t) { return call('encoding.hexEncode', String(t)); },
        hexDecode: function (t) { return call('encoding.hexDecode', String(t)); },
        urlEncode: function (t) { return call('encoding.urlEncode', String(t)); }
      };
      root.cay.store = {
        get: function (k) {
          var value = call('getVariable', String(k));
          return (value === '') ? null : value;
        },
        set: function (k, v) { return call('setVariable', String(k), v == null ? null : v); },
        remove: function (k) { return call('setVariable', String(k), null); }
      };
      root.cay.cookies = {
        get: function (u) { return call('cookie.get', String(u)); },
        set: function (u, c) { return call('cookie.set', String(u), String(c)); },
        remove: function (u) { return call('cookie.remove', String(u)); }
      };
      root.cay.log = function () {
        return call('log', Array.prototype.join.call(arguments, ' '));
      };
      root.cay.toast = function (m) { return call('showToast', String(m)); };
      root.cay.source = { id: call('getsourceurl'), url: call('getsourceurl') };
      root.cay.http = {
        request: function (opts) {
          var o = (typeof opts === 'string') ? { url: opts } : (opts || {});
          return Promise.resolve(httpSync(o));
        },
        get: function (url, opts) {
          var o = opts || {}; o.url = String(url); o.method = 'GET';
          return Promise.resolve(httpSync(o));
        },
        post: function (url, body, opts) {
          var o = opts || {}; o.url = String(url); o.method = 'POST';
          o.body = (body == null || typeof body === 'string') ? (body || '') : JSON.stringify(body);
          return Promise.resolve(httpSync(o));
        },
        json: function (url, opts) {
          var o = opts || {}; o.url = String(url);
          if (!o.method) o.method = 'GET';
          return Promise.resolve(JSON.parse(httpSync(o).body));
        }
      };
      root.cay.webview = {
        open: function (u, t) { return call('startBrowser', String(u), String(t || '')); },
        ajax: function (u, b, h) { return call('webviewajax', String(u), '', String(b || ''), String(h || '')); }
      };
      root.cay.env = {
        platform: 'ios',
        version: call('version'),
        buildNumber: call('buildNumber'),
        deviceId: call('id')
      };
      var tempVars = {};
      root.__phResetTemp = function () { tempVars = {}; };
      root.java = {
        put: function (k, v) { tempVars[String(k)] = v; },
        get: function (k) { return tempVars[String(k)]; },
        md5Encode: function (t) { return call('java.md5Encode', String(t)); },
        md5Encode16: function (t) { return call('java.md5Encode16', String(t)); },
        base64Encode: function (t) { return call('java.base64Encode', String(t)); },
        base64Decode: function (t) { return call('java.base64Decode', String(t)); },
        hexDecodeToString: function (t) { return call('java.hexDecodeToString', String(t)); },
        encodeURI: function (t) { return call('java.encodeURI', String(t)); },
        tripleDESEncodeBase64Str: function (d, k, m, p, iv) { return call('java.tripleDESEncodeBase64Str', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        tripleDESDecodeStr: function (d, k, m, p, iv) { return call('java.tripleDESDecodeStr', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        tripleDESEncodeArgsBase64Str: function (d, k, m, p, iv) { return call('java.tripleDESEncodeArgsBase64Str', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        tripleDESDecodeArgsBase64Str: function (d, k, m, p, iv) { return call('java.tripleDESDecodeArgsBase64Str', String(d), String(k), String(m || 'CBC'), String(p || 'PKCS5Padding'), String(iv || '')); },
        getWebViewUA: function () { return call('getWebViewUA'); },
        log: function () { return call('log', Array.prototype.join.call(arguments, ' ')); },
        logD: function () { return call('log', Array.prototype.join.call(arguments, ' ')); },
        toast: function (m) { return call('showToast', String(m)); },
        longToast: function (m) { return call('showLongToast', String(m)); },
        ajax: function (spec) { return httpSync(parseAjaxSpec(spec)).body; },
        connect: function (url, opts) {
          var o = opts || {}; o.url = String(url);
          if (!o.method) o.method = 'GET';
          var res = httpSync(o);
          return {
            statusCode: res.status, url: res.url, headers: res.headers,
            body: function () { return res.body; },
            data: res.body, text: res.body
          };
        },
        getString: function () { return call('java.getString'); },
        getStringList: function () { return call('java.getStringList'); },
        getElements: function () { return call('java.getElements'); },
        refreshTocUrl: function () { return ''; },
        reGetBook: function () { return ''; },
        refreshContent: function () { return call('refreshContent'); },
        refreshExplore: function () { return call('refreshExplore'); },
        sleep: function (ms) { return call('sleep', Number(ms) || 0); },
        showToast: function (m) { return call('showToast', String(m)); },
        webview: function (u, t) { return call('startBrowser', String(u), String(t || '')); },
        startBrowser: function (u, t, h) { return call('startBrowser', String(u), String(t || ''), String(h || '')); },
        startBrowserWithShouldOverrideUrlLoading: function (u, t, h) {
          return call('startBrowserWithShouldOverrideUrlLoading', String(u), String(t || ''), String(h || ''));
        }
      };
      root.cookie = {
        getCookie: function (u, k) {
          var all = call('cookie.get', String(u));
          if (!k) return all;
          var parts = String(all || '').split(';');
          for (var i = 0; i < parts.length; i++) {
            var pair = parts[i].split('=');
            if (pair[0] && pair[0].trim() === String(k)) {
              return pair.slice(1).join('=').trim();
            }
          }
          return '';
        },
        setCookie: function (u, v) { return call('cookie.set', String(u), String(v)); },
        removeCookie: function (u) { return call('cookie.remove', String(u)); }
      };
      root.cookie.get = root.cookie.getCookie;
      root.cookie.set = root.cookie.setCookie;
      root.cookie.remove = root.cookie.removeCookie;
      root.cache = {
        put: function (k, v) { return call('cache.set', String(k), v == null ? null : v); },
        get: function (k) { return call('cache.get', String(k)); },
        remove: function (k) { return call('cache.remove', String(k)); }
      };
      root.cache.delete = root.cache.remove;
      root.cache.putMemory = root.cache.put;
      root.cache.getFromMemory = root.cache.get;
      root.source = {
        getVariable: function (k) {
          if (k == null || k === '') return call('getVariableAll');
          return call('getVariable', String(k));
        },
        setVariable: function (k, v) { return call('setVariable', String(k), v == null ? null : v); },
        getLoginHeader: function (k) {
          return call('getVariable', k ? '__login.' + String(k) : '__loginHeader');
        },
        putLoginHeader: function (a, b) {
          if (b === undefined) return call('setVariable', '__loginHeader', String(a));
          return call('setVariable', '__login.' + String(a), String(b));
        },
        getLoginInfo: function (k) {
          return call('getVariable', k ? '__login.' + String(k) : '__loginHeader');
        },
        putLoginInfo: function (k, v) { return call('setVariable', '__login.' + String(k), String(v)); },
        getLoginInfoMap: function () {
          var all = {};
          try { all = JSON.parse(call('getVariableAll') || '{}'); } catch (e) {}
          var out = {};
          for (var key in all) {
            if (key.indexOf('__login.') === 0) out[key.slice(8)] = all[key];
          }
          return out;
        },
        getKey: function () { return call('getsourceurl'); },
        getBookVariable: function (k) { return call('getVariable', '__book.' + String(k)); },
        putBookVariable: function (k, v) {
          return call('setVariable', '__book.' + String(k), v == null ? null : v);
        },
        getChapterVariable: function (k) { return call('getVariable', '__chapter.' + String(k)); },
        putChapterVariable: function (k, v) {
          return call('setVariable', '__chapter.' + String(k), v == null ? null : v);
        }
      };
      root.request = function (url, opts) {
        var o = opts || {}; o.url = String(url);
        if (!o.method) o.method = 'GET';
        if (o.body != null && typeof o.body !== 'string') o.body = JSON.stringify(o.body);
        return httpSync(o).body;
      };
      root.fetch = function (url, init) {
        var o = init || {};
        var opts = {
          url: String(url),
          method: String(o.method || 'GET').toUpperCase(),
          headers: o.headers || {},
          body: o.body == null ? '' : String(o.body)
        };
        var res = httpSync(opts);
        var binary = atob(res.bodyBase64 || '');
        var bytes = new Uint8Array(binary.length);
        for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
        return Promise.resolve({
          ok: res.status >= 200 && res.status < 300,
          status: res.status,
          url: res.url,
          headers: {
            get: function (name) {
              var map = res.headers || {};
              if (map[name] != null) return map[name];
              var lower = String(name).toLowerCase();
              for (var key in map) {
                if (key.toLowerCase() === lower) return map[key];
              }
              return null;
            }
          },
          text: function () { return Promise.resolve(res.body); },
          json: function () { return Promise.resolve(JSON.parse(res.body)); },
          arrayBuffer: function () { return Promise.resolve(bytes.buffer); }
        });
      };
      var b64chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      root.btoa = function (input) {
        var str = String(input), out = '', i = 0;
        while (i < str.length) {
          var a = str.charCodeAt(i++);
          var b = i < str.length ? str.charCodeAt(i++) : NaN;
          var c = i < str.length ? str.charCodeAt(i++) : NaN;
          if (a > 255 || (!isNaN(b) && b > 255) || (!isNaN(c) && c > 255)) {
            throw new Error('btoa 输入超出 Latin1 范围');
          }
          out += b64chars.charAt(a >> 2);
          out += b64chars.charAt(((a & 3) << 4) | (isNaN(b) ? 0 : b >> 4));
          out += isNaN(b) ? '=' : b64chars.charAt(((b & 15) << 2) | (isNaN(c) ? 0 : c >> 6));
          out += isNaN(c) ? '=' : b64chars.charAt(c & 63);
        }
        return out;
      };
      root.atob = function (input) {
        var str = String(input).replace(/\\s+/g, ''), out = '', i = 0;
        while (i < str.length) {
          var a = b64chars.indexOf(str.charAt(i++));
          var b = b64chars.indexOf(str.charAt(i++));
          var c = b64chars.indexOf(str.charAt(i++));
          var d = b64chars.indexOf(str.charAt(i++));
          if (a < 0 || b < 0) throw new Error('atob 输入不是合法 Base64');
          out += String.fromCharCode((a << 2) | (b >> 4));
          if (c >= 0) out += String.fromCharCode(((b & 15) << 4) | (c >> 2));
          if (d >= 0) out += String.fromCharCode(((c & 3) << 6) | d);
        }
        return out;
      };
      // ---- 垫片：定时器（native 登记到期，回调在本代际触发）----
      var timerSeq = 0;
      var timerCallbacks = {};
      root.__phFireTimer = function (id) {
        var entry = timerCallbacks[id];
        if (!entry) return;
        if (!entry.interval) delete timerCallbacks[id];
        entry.fn.apply(null, entry.args);
      };
      root.setTimeout = function (fn, ms) {
        var id = ++timerSeq;
        timerCallbacks[id] = {
          fn: (typeof fn === 'function') ? fn : function () { eval(String(fn)); },
          args: Array.prototype.slice.call(arguments, 2), interval: false
        };
        call('setTimeout', id, Number(ms) || 0);
        return id;
      };
      root.setInterval = function (fn, ms) {
        var id = ++timerSeq;
        timerCallbacks[id] = {
          fn: (typeof fn === 'function') ? fn : function () { eval(String(fn)); },
          args: Array.prototype.slice.call(arguments, 2), interval: true
        };
        call('setInterval', id, Math.max(10, Number(ms) || 0));
        return id;
      };
      root.clearTimeout = function (id) {
        delete timerCallbacks[id];
        return call('clearTimeout', Number(id) || 0);
      };
      root.clearInterval = function (id) {
        delete timerCallbacks[id];
        return call('clearInterval', Number(id) || 0);
      };
      root.queueMicrotask = function (fn) {
        Promise.resolve().then(function () { fn(); });
      };
      root.requestAnimationFrame = function (fn) {
        return root.setTimeout(function () { fn(Date.now()); }, 16);
      };
      root.cancelAnimationFrame = function (id) { root.clearTimeout(id); };
      root.sleep = function (ms) { return call('sleep', Number(ms) || 0); };
      // ---- 垫片：URL / URLSearchParams ----
      function PhSearchParams(init) {
        this._pairs = [];
        if (init == null || init === '') return;
        if (typeof init === 'string') {
          var text = (init.charAt(0) === '?') ? init.slice(1) : init;
          var parts = text.split('&');
          for (var i = 0; i < parts.length; i++) {
            if (!parts[i]) continue;
            var eq = parts[i].indexOf('=');
            var k = (eq >= 0) ? parts[i].slice(0, eq) : parts[i];
            var v = (eq >= 0) ? parts[i].slice(eq + 1) : '';
            this._pairs.push([decodeURIComponent(k.replace(/\\+/g, ' ')),
                              decodeURIComponent(v.replace(/\\+/g, ' '))]);
          }
        } else if (Array.isArray(init)) {
          for (var j = 0; j < init.length; j++) {
            this._pairs.push([String(init[j][0]), String(init[j][1])]);
          }
        } else if (typeof init === 'object') {
          for (var key in init) this._pairs.push([key, String(init[key])]);
        }
      }
      PhSearchParams.prototype.get = function (k) {
        for (var i = 0; i < this._pairs.length; i++) {
          if (this._pairs[i][0] === String(k)) return this._pairs[i][1];
        }
        return null;
      };
      PhSearchParams.prototype.getAll = function (k) {
        var out = [];
        for (var i = 0; i < this._pairs.length; i++) {
          if (this._pairs[i][0] === String(k)) out.push(this._pairs[i][1]);
        }
        return out;
      };
      PhSearchParams.prototype.has = function (k) { return this.get(k) !== null; };
      PhSearchParams.prototype.set = function (k, v) {
        this.delete(k);
        this._pairs.push([String(k), String(v)]);
      };
      PhSearchParams.prototype.append = function (k, v) {
        this._pairs.push([String(k), String(v)]);
      };
      PhSearchParams.prototype.delete = function (k) {
        this._pairs = this._pairs.filter(function (p) { return p[0] !== String(k); });
      };
      PhSearchParams.prototype.forEach = function (fn) {
        this._pairs.forEach(function (p) { fn(p[1], p[0]); });
      };
      PhSearchParams.prototype.entries = function () { return this._pairs.slice()[Symbol.iterator](); };
      PhSearchParams.prototype.keys = function () {
        return this._pairs.map(function (p) { return p[0]; })[Symbol.iterator]();
      };
      PhSearchParams.prototype.values = function () {
        return this._pairs.map(function (p) { return p[1]; })[Symbol.iterator]();
      };
      PhSearchParams.prototype.toString = function () {
        return this._pairs.map(function (p) {
          return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
        }).join('&');
      };
      if (typeof Symbol !== 'undefined' && Symbol.iterator) {
        PhSearchParams.prototype[Symbol.iterator] = PhSearchParams.prototype.entries;
      }
      root.URLSearchParams = PhSearchParams;
      function PhURL(url, base) {
        var text = String(url);
        var baseText = base ? String(base) : call('getsourceurl');
        if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(text) && baseText) {
          if (text.indexOf('//') === 0) {
            var scheme = baseText.split(':')[0];
            text = scheme + ':' + text;
          } else if (text.charAt(0) === '/') {
            var originMatch = baseText.match(/^[a-zA-Z][a-zA-Z0-9+.-]*:\\/\\/[^\\/?#]*/);
            text = (originMatch ? originMatch[0] : '') + text;
          } else if (text.charAt(0) === '?' || text.charAt(0) === '#') {
            text = baseText.split(/[?#]/)[0] + text;
          } else {
            var dir = baseText.split(/[?#]/)[0];
            dir = dir.slice(0, dir.lastIndexOf('/') + 1);
            text = dir + text;
          }
        }
        var m = text.match(/^(([a-zA-Z][a-zA-Z0-9+.-]*):)?(\\/\\/([^\\/?#]*))?([^?#]*)(\\?([^#]*))?(#(.*))?$/);
        if (!m || !m[2]) throw new Error('Invalid URL: ' + text);
        this.protocol = m[2] + ':';
        this.host = m[4] || '';
        var hostParts = this.host.split(':');
        this.hostname = hostParts[0] || '';
        this.port = hostParts[1] || '';
        this.pathname = m[5] || '/';
        this.search = m[6] || '';
        this.hash = m[8] || '';
        this.origin = this.protocol + '//' + this.host;
        this.searchParams = new PhSearchParams(this.search);
        this.href = text;
      }
      PhURL.prototype.toString = function () { return this.href; };
      root.URL = PhURL;
      // ---- 垫片：TextEncoder / TextDecoder（UTF-8）----
      root.TextEncoder = function () {};
      root.TextEncoder.prototype.encode = function (text) {
        var utf8 = unescape(encodeURIComponent(String(text)));
        var bytes = new Uint8Array(utf8.length);
        for (var i = 0; i < utf8.length; i++) bytes[i] = utf8.charCodeAt(i);
        return bytes;
      };
      root.TextDecoder = function (label) { this.encoding = String(label || 'utf-8'); };
      root.TextDecoder.prototype.decode = function (input) {
        var bytes = (input instanceof Uint8Array) ? input
          : new Uint8Array(input || []);
        var binary = '';
        for (var i = 0; i < bytes.length; i++) {
          binary += String.fromCharCode(bytes[i]);
        }
        try { return decodeURIComponent(escape(binary)); }
        catch (e) { return binary; }
      };
      // ---- 垫片：navigator / location / document / storage ----
      root.navigator = {
        userAgent: call('getWebViewUA'), platform: 'iPhone',
        language: 'zh-CN', languages: ['zh-CN']
      };
      try { root.location = new PhURL(call('getsourceurl')); }
      catch (e) { root.location = { href: call('getsourceurl') }; }
      function stubElement(tag) {
        var el = {
          tagName: String(tag || 'div').toUpperCase(), style: {},
          children: [], childNodes: [], textContent: '', innerHTML: '',
          className: '', id: '', attributes: {},
          setAttribute: function (k, v) { this.attributes[k] = String(v); },
          getAttribute: function (k) {
            return (k in this.attributes) ? this.attributes[k] : null;
          },
          removeAttribute: function (k) { delete this.attributes[k]; },
          appendChild: function (child) { this.children.push(child); return child; },
          removeChild: function (child) { return child; },
          querySelector: function () { return null; },
          querySelectorAll: function () { return []; },
          getElementsByTagName: function () { return []; },
          addEventListener: function () {},
          removeEventListener: function () {},
          click: function () {}
        };
        return el;
      }
      var docStub = {
        title: '', location: root.location,
        documentElement: stubElement('html'), body: stubElement('body'),
        head: stubElement('head'),
        querySelector: function () { return null; },
        querySelectorAll: function () { return []; },
        getElementById: function () { return null; },
        getElementsByClassName: function () { return []; },
        getElementsByTagName: function () { return []; },
        createElement: function (tag) { return stubElement(tag); },
        addEventListener: function () {},
        removeEventListener: function () {}
      };
      Object.defineProperty(docStub, 'cookie', {
        get: function () { return call('cookie.get', call('getsourceurl')); },
        set: function (value) {
          return call('cookie.set', call('getsourceurl'), String(value));
        }
      });
      root.document = docStub;
      function storageShim(prefix) {
        var owner = call('getsourceurl');
        return {
          getItem: function (k) {
            var v = call('cache.allget', prefix + owner + '.' + String(k));
            return (v === '') ? null : v;
          },
          setItem: function (k, v) {
            return call('cache.allset', prefix + owner + '.' + String(k), String(v));
          },
          removeItem: function (k) {
            return call('cache.allremove', prefix + owner + '.' + String(k));
          },
          clear: function () {},
          key: function () { return null; },
          length: 0
        };
      }
      root.localStorage = storageShim('__ls.');
      root.sessionStorage = storageShim('__ss.');
      // ---- 垫片：XMLHttpRequest（同步取数，异步回调 deferred）----
      root.XMLHttpRequest = function () {
        this.readyState = 0;
        this.status = 0;
        this.statusText = '';
        this.responseText = '';
        this.response = '';
        this.responseType = '';
        this._headers = {};
        this._responseHeaders = {};
        this.onload = null;
        this.onerror = null;
        this.onreadystatechange = null;
      };
      root.XMLHttpRequest.prototype.open = function (method, url, asyncFlag) {
        this._method = String(method || 'GET').toUpperCase();
        this._url = String(url);
        this._async = (asyncFlag !== false);
        this.readyState = 1;
      };
      root.XMLHttpRequest.prototype.setRequestHeader = function (k, v) {
        this._headers[String(k)] = String(v);
      };
      root.XMLHttpRequest.prototype.getResponseHeader = function (k) {
        var lower = String(k).toLowerCase();
        for (var key in this._responseHeaders) {
          if (key.toLowerCase() === lower) return this._responseHeaders[key];
        }
        return null;
      };
      root.XMLHttpRequest.prototype.getAllResponseHeaders = function () {
        var out = '';
        for (var key in this._responseHeaders) {
          out += key + ': ' + this._responseHeaders[key] + '\\r\\n';
        }
        return out;
      };
      root.XMLHttpRequest.prototype.abort = function () {};
      root.XMLHttpRequest.prototype.send = function (body) {
        var self = this;
        try {
          var res = httpSync({
            url: this._url, method: this._method, headers: this._headers,
            body: (body == null) ? '' : String(body)
          });
          this.status = res.status;
          this.responseText = res.body;
          this._responseHeaders = res.headers || {};
          this.response = (this.responseType === 'json')
            ? JSON.parse(res.body || 'null') : res.body;
          this.readyState = 4;
        } catch (error) {
          this.status = 0;
          this.readyState = 4;
          if (!this._async) throw error;
          if (typeof this.onerror === 'function') {
            var handler = this.onerror;
            root.setTimeout(function () { handler(error); }, 0);
          }
          return;
        }
        if (this._async) {
          root.setTimeout(function () {
            if (typeof self.onreadystatechange === 'function') {
              self.onreadystatechange();
            }
            if (typeof self.onload === 'function') self.onload();
          }, 0);
        } else if (typeof this.onreadystatechange === 'function') {
          this.onreadystatechange();
        }
      };
      root.console = {
        log: function () { return call('log', Array.prototype.join.call(arguments, ' ')); },
        info: function () { return call('log', Array.prototype.join.call(arguments, ' ')); },
        debug: function () { return call('log', Array.prototype.join.call(arguments, ' ')); },
        warn: function () { return call('log', Array.prototype.join.call(arguments, ' ')); },
        error: function () { return call('log', Array.prototype.join.call(arguments, ' ')); }
      };
    })();
    """
}
