import Foundation
import WebKit
import UIKit

/// 纯规则书源运行时（双引擎）：规则引擎本体在离屏 WKWebView 里
/// 加载 rules-engine.js（由后端规则引擎移植），页面 DOM 由
/// DOMParser 构造做 CSS/XPath 解析——JavaScriptCore 没有 DOM，
/// 这部分搬不过去；规则内部 @js 片段的宿主调用经 prompt 同步桥
/// 分发到同 lane 的 SyncScriptHost 同步拿值（cay.crypto/java.*/
/// cookie.*/cache.*/source.* 同步返回、java.ajax 同步网络），
/// 纯脚本/解密类操作也可走 evaluateSyncScript 的 JavaScriptCore
/// 代际。两引擎共享 OfflineSourceVars/Cookie，JS 堆互不共享。
@MainActor
final class RuleSourceRuntime: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, OfflineBookRuntime {
    let source: OfflineSource
    private(set) var isReady = false
    /// 超时僵尸标记：置位后本 runtime 待隔离，Store 下次取时 dispose 重建，不再还池。
    private(set) var isPoisoned = false
    /// 连续超时次数：成功调用清零，毒化时 +1。
    private(set) var consecutiveTimeouts = 0
    /// 在途调用数（含已超时、底层 JS 还没跑完的僵尸），供空闲回收避让。
    var isBusy: Bool { activeCalls > 0 }

    private var webView: WKWebView?
    /// 双引擎同步侧：本 lane 独占一个 JSContext（组间不共享 JS 堆，
    /// 与 WK lane 隔离口径一致），变量/Cookie 走共享存储。
    private let syncHost: SyncScriptHost
    /// prompt 同步桥：@js 片段/页面脚本同步宿主调用的原生落点
    /// （后台分发，主线程不堵；毒化/dispose 时 failPending 解挂）。
    private let syncBridge: OfflineSyncPromptBridge
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var navigationFinished = false
    /// 上次注入 JS 的 vars 快照：刷新时先把 JS 侧相对它的改动逐键回写共享存储，
    /// 再注入共享最新值，避免覆盖其它 lane 的写入、也避免丢本 lane 的登录态更新。
    private var injectedVars: [String: String] = [:]
    /// 上次注入的非标量 vars（键 → [value] 包裹 JSON 文本），diff 回写用。
    private var injectedJSONVars: [String: String] = [:]
    /// 组内串行闸：同一 lane 的调用排队串行，不同 lane 各有自己的闸、组间并行。
    private let gate = OfflineRuntimeSerialGate()
    private var activeCalls = 0

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    init(source: OfflineSource) throws {
        self.source = source
        syncHost = SyncScriptHost(
            sourceURL: source.bookSourceUrl,
            userAgent: Self.userAgent,
            requiresKey: source.requiresKey)
        syncBridge = OfflineSyncPromptBridge(host: syncHost)
        super.init()
        try setup()
    }

    private func setup() throws {
        guard let engine = Self.loadEngine(), !engine.isEmpty else {
            throw LocalLibraryError.message("缺少 rules-engine 资源")
        }
        let configuration = WKWebViewConfiguration()
        // 全部 lane 显式共用默认持久存储：Cookie/登录态跨组共享，
        // 不随 lane 销毁而丢；隔离的只有 JS 堆与执行线程。
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.userContentController.add(self, name: "ruleBridge")
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.bridgeShim + "\n" + OfflineScriptHostShim.js + "\n" + engine,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        let webView = WKWebView(frame: CGRect(x: -4, y: -4, width: 2, height: 2), configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.customUserAgent = Self.userAgent
        webView.alpha = 0.01
        self.webView = webView
        CookieSync.seed(into: webView)
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            window.addSubview(webView)
        }
    }

    private static func loadEngine() -> String? {
        guard let url = Bundle.main.url(forResource: "rules-engine", withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func prepare() async throws {
        guard !isReady, let webView else { return }
        // 加载引擎页前把原生登录 Cookie 灌回 WK 并等完成（目标7/10）。
        await withCheckedContinuation { continuation in
            CookieSync.seed(into: webView) { continuation.resume() }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navigationContinuation = continuation
            navigationFinished = false
            let base = URL(string: source.bookSourceUrl)
            webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: base)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if !self.navigationFinished {
                    self.finishNavigation(error: LocalLibraryError.message("规则引擎页面加载超时"))
                }
            }
        }
        var json = source.rawJSON.isEmpty ? "{}" : source.rawJSON
        for pair in source.rewrites {
            let parts = pair.components(separatedBy: "=>")
            if parts.count == 2, !parts[0].isEmpty {
                json = json.replacingOccurrences(of: parts[0], with: parts[1])
            }
        }
        let vars = OfflineSourceVars.load(source.bookSourceUrl)
        // 标量 + 非标量合并注入（目标7）：JS 侧 vars 里对象/数组原样可见。
        var merged: [String: Any] = [:]
        for (key, value) in vars { merged[key] = value }
        for (key, value) in OfflineSourceVars.loadJSONValues(source.bookSourceUrl) {
            merged[key] = value
        }
        let varsJSON = (try? JSONSerialization.data(withJSONObject: merged))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        // 引擎构造/就绪检查带超时：引擎脚本死循环时 prepare 明确
        // 失败毒化，不无限挂在 evaluateJavaScript 上。
        do {
            _ = try await OfflineWKTimeout.evaluate(
                webView,
                "if (typeof window.__phReassertHost === 'function') window.__phReassertHost();",
                seconds: 5)
            _ = try await OfflineWKTimeout.evaluate(webView, """
            window.__ruleRuntime = new window.__ruleEngine.RuleSourceRuntime(\(json));
            window.__ruleRuntime.vars = \(varsJSON);
            window.__ruleRuntimeReady = true;
            """, seconds: 10)
        } catch let error as OfflineWKTimeoutError {
            markPoisoned()
            throw LocalLibraryError.message(error.message)
        } catch {
            Diagnostics.shared.record(
                "SOURCE", "规则引擎初始化异常：\(error.localizedDescription)")
        }
        injectedVars = vars
        injectedJSONVars = OfflineSourceVars.loadJSONTexts(source.bookSourceUrl)
        let ready = try? await OfflineWKTimeout.evaluate(
            webView, "!!window.__ruleRuntime", seconds: 5)
        let ok = (ready as? Bool) ?? false
        guard ok else {
            throw LocalLibraryError.message("规则书源初始化失败（规则引擎没有就绪）")
        }
        isReady = true
        await loadSyncLibraryIfNeeded()
        Diagnostics.shared.record("SOURCE", "规则书源就绪：\(source.name)")
    }

    /// 把书源 jsLib（Legado 库脚本）载入同步宿主全局，@js 片段经
    /// evaluateSyncScript 求值时可直接调用其中函数。后台载入带
    /// 看门狗：载入死循环超时放弃代际并毒化 jsLib，只记诊断、
    /// 不挡 WK 主链路（规则引擎在 WK 里有自己的 jsLib 处理，
    /// @js 宿主调用经 prompt 同步桥不依赖 JSContext 代际）。
    private func loadSyncLibraryIfNeeded() async {
        if let message = await syncHost.loadLibraryIfPresent(
            rawJSON: source.rawJSON) {
            Diagnostics.shared.record(
                "SOURCE", "同步宿主 jsLib 载入失败（WK 主链路不受影响）：\(message)")
        }
    }

    /// 双引擎同步脚本（协议口径见 OfflineBookRuntime）：走本 lane
    /// 的 JavaScriptCore 代际后台求值，同步写法直接拿值；
    /// 与 WK 调用共用组内串行闸，避免同步脚本与在途规则调用交错
    /// 改同一份 vars。超时由同步宿主放弃代际自愈，不毒化 WK lane。
    func evaluateSyncScript(
        _ script: String, bindings: [String: Any], timeoutSeconds: Double
    ) async throws -> Any? {
        let token = try await beginSerial()
        defer { endSerial(token) }
        var merged = bindings
        if merged["baseUrl"] == nil { merged["baseUrl"] = source.bookSourceUrl }
        let value = try await syncHost.evaluateAsync(
            script, bindings: merged, timeoutSeconds: timeoutSeconds)
        noteCallSucceeded()
        return value
    }

    func search(_ keyword: String, page: Int) async throws -> [Any] {
        let value = try await call("return await window.__ruleRuntime.search(keyword, page)", arguments: [
            "keyword": keyword,
            "page": page,
        ])
        return OfflineSourceStore.mapResults(value)
    }

    func info(_ bookUrl: String) async throws -> Any? {
        try await call("return await window.__ruleRuntime.info(url)", arguments: ["url": bookUrl])
    }

    func chapters(tocUrl: String) async throws -> [OfflineChapter] {
        let value = try await call("return await window.__ruleRuntime.chapter(url)", arguments: ["url": tocUrl])
        return OfflineSourceStore.mapChapters(value, base: source.bookSourceUrl)
    }

    func content(chapterUrl: String) async throws -> String {
        // 正文 60 秒封顶：超时说明 JS 已成僵尸，标记待隔离、下次取 runtime
        // 时 dispose 重建；串行闸由底层任务持有到 JS 跑完，不与同组新调用交错。
        // 调用前已在 beginSerial 把最新共享 vars 注入 JS。
        let token = try await beginSerial()
        let work = Task<(text: String?, error: String?), Never> { @MainActor in
            defer { self.endSerial(token) }
            do {
                let value = try await self.callRaw(
                    "return await window.__ruleRuntime.content(url)",
                    arguments: ["url": chapterUrl]
                )
                return ((value as? String) ?? "", nil)
            } catch {
                return (nil, error.localizedDescription)
            }
        }
        let race = await OfflineRuntimeTimeout.race(seconds: Self.contentTimeoutSeconds, work: work)
        if race.timedOut {
            markPoisoned()
            throw LocalLibraryError.message("正文加载超时，已隔离该书源运行时")
        }
        if let outcome = race.value {
            if let error = outcome.error {
                throw LocalLibraryError.message(error)
            }
            noteCallSucceeded()
            return outcome.text ?? ""
        }
        throw LocalLibraryError.message("正文加载失败")
    }

    /// 每次调用前刷新共享状态（外部调用版：先取组内串行闸，避免与在途调用交错改 JS vars）。
    func refreshSharedState() async {
        guard isReady, !isPoisoned else { return }
        let token = await gate.acquire()
        defer { gate.release(token) }
        guard isReady, !isPoisoned else { return }
        // 刷新超时已在 refreshLocked 内毒化 lane，这里只吞错误
        // 不让外部刷新调用方跟着挂/抛（下次取 runtime 重建）。
        try? await refreshLocked()
    }

    /// 已持有串行闸时的刷新：先回写 JS vars 改动，再注入共享最新 vars。
    /// 回写支持非标量（目标7）：对象/数组/布尔走 JSON 表逐键合并，
    /// 字符串/数字走标量表；同一键类型变化时后写为准（两表互清）。
    /// 同一键两组同时改时，以后刷新回写的那组为准。
    private func refreshLocked() async throws {
        guard isReady, let webView else { return }
        // 1) 读 JS 当前 vars，与上次注入快照 diff，改动逐键回写共享存储。
        // 求值带超时：页面死循环时毒化 lane 并抛错，不堵串行闸无期限
        // （此前无超时 await 是死循环堵死整组调用的根因之一）。
        let current: Any?
        do {
            current = try await OfflineWKTimeout.evaluate(
                webView,
                "(window.__ruleRuntime && window.__ruleRuntime.vars) || {}",
                seconds: 3)
        } catch let error as OfflineWKTimeoutError {
            markPoisoned()
            throw LocalLibraryError.message(error.message)
        } catch {
            current = nil
        }
        if let dict = current as? [String: Any] {
            var jsScalars: [String: String] = [:]
            var jsJSONTexts: [String: String] = [:]
            for (key, value) in dict {
                if value is NSNull {
                    continue
                } else if let text = value as? String {
                    jsScalars[key] = text
                } else if let number = value as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID() {
                    // JS 数字回写为字符串（vars 标量表口径不变）；
                    // 布尔走 JSON 表，避免 true 变成 "1" 丢类型。
                    jsScalars[key] = number.stringValue
                } else if JSONSerialization.isValidJSONObject([value]),
                          let data = try? JSONSerialization.data(withJSONObject: [value]),
                          let wrapped = String(data: data, encoding: .utf8) {
                    jsJSONTexts[key] = wrapped
                }
            }
            for (key, value) in jsScalars where injectedVars[key] != value {
                OfflineSourceVars.setValue(value, forKey: key, sourceURL: source.bookSourceUrl)
            }
            for (key, text) in jsJSONTexts where injectedJSONVars[key] != text {
                OfflineSourceVars.setJSONText(text, forKey: key, sourceURL: source.bookSourceUrl)
            }
            // JS vars 全空多半是引擎未就绪/读取失败，不当作“JS 删光了”去清共享存储；
            // 代价是 JS 真删光全部 vars 时不传播（vars 删除本就罕见）。
            if !jsScalars.isEmpty || !jsJSONTexts.isEmpty {
                for key in Set(injectedVars.keys).union(injectedJSONVars.keys)
                where jsScalars[key] == nil && jsJSONTexts[key] == nil {
                    OfflineSourceVars.setValue(nil, forKey: key, sourceURL: source.bookSourceUrl)
                }
            }
        }
        // 2) 注入共享最新 vars（标量+非标量合并；保留 JS vars 对象身份，
        //    只同步键值，引擎内部若持有引用也不会失效）。段落 key 映射等
        //    JS 堆状态不在此列、只在本 lane 的 JS 内，不跨组共享。
        let vars = OfflineSourceVars.load(source.bookSourceUrl)
        var merged: [String: Any] = [:]
        for (key, value) in vars { merged[key] = value }
        for (key, value) in OfflineSourceVars.loadJSONValues(source.bookSourceUrl) {
            merged[key] = value
        }
        let varsJSON = (try? JSONSerialization.data(withJSONObject: merged))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        do {
            _ = try await OfflineWKTimeout.evaluate(webView, """
            (function () {
              var rt = window.__ruleRuntime;
              if (!rt) return;
              if (!rt.vars || typeof rt.vars !== 'object') rt.vars = {};
              var next = \(varsJSON);
              for (var k in rt.vars) { if (!(k in next)) delete rt.vars[k]; }
              for (var k2 in next) { rt.vars[k2] = next[k2]; }
            })();
            """, seconds: 3)
        } catch let error as OfflineWKTimeoutError {
            markPoisoned()
            throw LocalLibraryError.message(error.message)
        } catch {
            // 普通 JS 异常不挡刷新，vars 以共享存储为准下次再注入。
            Diagnostics.shared.record(
                "SOURCE", "规则 vars 注入异常：\(error.localizedDescription)")
        }
        injectedVars = vars
        injectedJSONVars = OfflineSourceVars.loadJSONTexts(source.bookSourceUrl)
    }

    /// 标记超时僵尸待隔离：唤醒组内排队者让它们失败退出（不在僵尸后排队），
    /// Store 下次取该 lane 时 dispose 本 runtime 并重建，不把僵尸还池。
    func markPoisoned() {
        guard !isPoisoned else { return }
        isPoisoned = true
        consecutiveTimeouts += 1
        // 解挂在途 prompt 同步调用并停载，页面 JS 立刻抛错退出；
        // Store 下次取 lane 时 dispose 重建，用户无感。
        syncBridge.failPending(reason: "规则书源运行时已隔离，请重新取运行时")
        webView?.stopLoading()
        gate.invalidate()
        Diagnostics.shared.record("SOURCE", "规则书源 \(source.name) 运行时超时僵尸，已标记待隔离重建")
    }

    /// 成功完成一次调用：清连续超时并广播，Store 据此清该 lane 熔断。
    private func noteCallSucceeded() {
        consecutiveTimeouts = 0
        NotificationCenter.default.post(
            name: .phSourceRuntimeCallSucceeded, object: self)
    }

    /// 健康检查（目标7）：2 秒内 JS 能求值且规则运行时就绪才算活着。
    func healthCheck() async -> Bool {
        guard isReady, !isPoisoned, let webView else { return false }
        let value = try? await OfflineWKTimeout.evaluate(
            webView, "window.__ruleRuntime ? 2 : 0", seconds: 2)
        return (value as? NSNumber)?.intValue == 2
    }

    /// 取组内串行闸并刷新共享 vars，返回闸 token；调用方必须 endSerial。
    /// 超时场景下闸由底层 work 任务持有到 JS 真正跑完。
    private func beginSerial() async throws -> Int {
        guard isReady, webView != nil else {
            throw LocalLibraryError.message("规则书源还没有准备好")
        }
        guard !isPoisoned else {
            throw LocalLibraryError.message("规则书源运行时已隔离，请重新取运行时")
        }
        let token = await gate.acquire()
        guard isReady, webView != nil, !isPoisoned, !Task.isCancelled else {
            gate.release(token)
            if Task.isCancelled { throw CancellationError() }
            throw LocalLibraryError.message("规则书源运行时已隔离，请重新取运行时")
        }
        activeCalls += 1
        do {
            try await refreshLocked()
        } catch {
            activeCalls -= 1
            gate.release(token)
            throw error
        }
        return token
    }

    private func endSerial(_ token: Int) {
        activeCalls -= 1
        gate.release(token)
    }

    /// qget/content/call 超时（秒）：qget 沿用 8 秒；content 60 秒兜底
    /// （调用方套更短超时时，超时后应调 markPoisoned() 立即隔离）；
    /// search/info/chapters 90 秒，防止挂死的 JS 堵住同 lane 串行闸。
    private static let qgetTimeoutSeconds: Double = 8
    private static let contentTimeoutSeconds: Double = 60
    private static let callTimeoutSeconds: Double = 90

    private func call(_ body: String, arguments: [String: Any]) async throws -> Any? {
        let token = try await beginSerial()
        let outcome = OfflineRuntimeCallOutcome()
        let work = Task<Void, Never> { @MainActor in
            defer { self.endSerial(token) }
            do {
                outcome.value = try await self.callRaw(body, arguments: arguments)
            } catch {
                outcome.error = error.localizedDescription
            }
        }
        let race = await OfflineRuntimeTimeout.race(seconds: Self.callTimeoutSeconds, work: work)
        if race.timedOut {
            markPoisoned()
            throw LocalLibraryError.message("规则书源调用超时，已隔离该书源运行时")
        }
        if let error = outcome.error {
            throw LocalLibraryError.message(error)
        }
        noteCallSucceeded()
        return outcome.value
    }

    private func callRaw(_ body: String, arguments: [String: Any]) async throws -> Any? {
        guard isReady, let webView else {
            throw LocalLibraryError.message("规则书源还没有准备好")
        }
        return try await webView.callAsyncJavaScript(
            body,
            arguments: arguments,
            in: nil,
            contentWorld: .page
        )
    }

    func qget(_ url: String) async throws -> String? {
        // 孤岛分组隔离：qget 在本 lane 内串行、8 秒封顶；超时后底层 JS
        // 成僵尸继续跑完（串行闸被它持有），本 runtime 标记待隔离，
        // Store 下次取该 lane 时 dispose 重建，不把僵尸还池复用。
        // 调用前已在 beginSerial 把最新共享 vars 注入 JS；段落 key 映射
        // 只在 markers lane 的 JS 内，不跨组共享。
        guard isReady, !isPoisoned else { return nil }
        let token: Int
        do {
            token = try await beginSerial()
        } catch {
            return nil
        }
        let work = Task<String?, Never> { @MainActor in
            defer { self.endSerial(token) }
            return try? await self.qgetRaw(url)
        }
        let race = await OfflineRuntimeTimeout.race(seconds: Self.qgetTimeoutSeconds, work: work)
        if race.timedOut {
            markPoisoned()
            return nil
        }
        if race.value != nil { noteCallSucceeded() }
        return race.value ?? nil
    }

    private func qgetRaw(_ url: String) async throws -> String? {
        guard isReady, let webView else { return nil }
        let js = """
        var fn = null;
        try { fn = (typeof qget === 'function') ? qget : null; } catch (e) {}
        if (!fn && typeof window.qget === 'function') fn = window.qget;
        if (!fn && window.__ruleRuntime && typeof window.__ruleRuntime.qget === 'function') fn = window.__ruleRuntime.qget;
        if (!fn) return null;
        var r = await fn(url);
        if (r == null) return null;
        if (typeof r === 'string') return r;
        if (r.statusCode && Number(r.statusCode) >= 400) return null;
        if (r.data != null) return (typeof r.data === 'string') ? r.data : JSON.stringify(r.data);
        return JSON.stringify(r);
        """
        let value = try? await webView.callAsyncJavaScript(
            js, arguments: ["url": url], in: nil, contentWorld: .page)
        return value as? String
    }

    func dispose() {
        // dispose 前把 Cookie 同步回原生存储（登录态不丢）；数据存储本身是
        // .default() 共享持久存储，销毁本 lane 的 WebView 不清 Cookie。
        if let webView {
            CookieSync.sync(from: webView)
        }
        gate.invalidate()
        // 解挂在途 prompt 同步调用、关闭同步宿主（非阻塞放弃代际，
        // 不等挂死线程），再拆 WebView。
        syncBridge.failPending(reason: "规则书源运行时已销毁")
        syncHost.shutdown()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "ruleBridge")
        webView?.uiDelegate = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        isReady = false
    }

    // MARK: - prompt 同步桥（WKUIDelegate）

    /// @js 片段/页面 JS 的同步宿主调用走 prompt 魔术字：挂起 JS、
    /// 后台分发、completion 回值，主线程不堵。非魔术 prompt 保持
    /// 旧口径回空不弹 UI。
    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        if syncBridge.handle(
            prompt: prompt, defaultText: defaultText,
            completion: completionHandler) {
            return
        }
        Diagnostics.shared.record("SOURCE", "规则页面 prompt 已抑制：\(prompt)")
        completionHandler(nil)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        Diagnostics.shared.record("SOURCE", "规则页面 alert 已抑制：\(message)")
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        Diagnostics.shared.record("SOURCE", "规则页面 confirm 已抑制：\(message)")
        completionHandler(false)
    }

    // MARK: - 导航

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        CookieSync.sync(from: webView)
        finishNavigation(error: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error: error)
    }

    private func finishNavigation(error: Error?) {
        navigationFinished = true
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    // MARK: - 原生 HTTP 桥

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "ruleBridge",
              let body = message.body as? [String: Any],
              let callID = body["id"] as? Int,
              let name = body["name"] as? String else { return }
        let args = body["args"] as? [Any] ?? []
        Task { @MainActor in
            let payload = await self.handleBridge(name: name, args: args)
            self.resolve(callID: callID, payload: payload)
        }
    }

    /// 规则源桥接：http 之外补齐宿主面（目标8/10），与 Web 源同口径——
    /// cay.crypto.*/encoding.*/java.*、变量/缓存（含非标量）、Cookie、
    /// 登录浏览器检测。规则引擎自带的同名实现若先定义，shim 不覆盖。
    private func handleBridge(name: String, args: [Any]) async -> Any {
        if let crypto = OfflineScriptCrypto.handle(name: name, args: args) {
            return crypto
        }
        switch name {
        case "http":
            return await performHTTP(args)
        case "getVariable":
            let key = String(describing: args.first ?? "")
            if let json = OfflineSourceVars.jsonValue(source.bookSourceUrl, key) {
                return json
            }
            return OfflineSourceVars.value(source.bookSourceUrl, key)
        case "getVariableAll":
            let all = OfflineSourceVars.allVariables(source.bookSourceUrl)
            let data = try? JSONSerialization.data(withJSONObject: all)
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        case "setVariable":
            let key = String(describing: args.first ?? "")
            let raw = args.dropFirst().first
            if raw == nil || raw is NSNull {
                OfflineSourceVars.setValue(nil, forKey: key, sourceURL: source.bookSourceUrl)
                injectedVars.removeValue(forKey: key)
                injectedJSONVars.removeValue(forKey: key)
                return ""
            }
            if let value = raw as? String {
                OfflineSourceVars.setValue(value, forKey: key, sourceURL: source.bookSourceUrl)
                injectedVars[key] = value
                return value
            }
            OfflineSourceVars.setJSONValue(raw, forKey: key, sourceURL: source.bookSourceUrl)
            if let text = OfflineSourceVars.loadJSONTexts(source.bookSourceUrl)[key] {
                injectedJSONVars[key] = text
            }
            return raw ?? ""
        case "cache.get":
            let key = String(describing: args.first ?? "")
            if let json = OfflineSourceVars.cacheJSONValue(source.bookSourceUrl, key) {
                return json
            }
            return OfflineSourceVars.cacheValue(source.bookSourceUrl, key)
        case "cache.set":
            let key = String(describing: args.first ?? "")
            let raw = args.dropFirst().first
            if raw == nil || raw is NSNull {
                OfflineSourceVars.setCacheValue(nil, forKey: key, sourceURL: source.bookSourceUrl)
            } else if let value = raw as? String {
                OfflineSourceVars.setCacheValue(value, forKey: key, sourceURL: source.bookSourceUrl)
            } else {
                OfflineSourceVars.setCacheJSONValue(raw, forKey: key, sourceURL: source.bookSourceUrl)
            }
            return ""
        case "cache.remove":
            let key = String(describing: args.first ?? "")
            OfflineSourceVars.setCacheValue(nil, forKey: key, sourceURL: source.bookSourceUrl)
            return ""
        case "cookie.get", "cookie.getCookie":
            let url = String(describing: args.first ?? "")
            guard let parsed = URL(string: url),
                  let cookies = HTTPCookieStorage.shared.cookies(for: parsed) else { return "" }
            return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        case "cookie.set", "cookie.setcookie":
            let url = String(describing: args.first ?? "")
            let nameValue = String(describing: args.dropFirst().first ?? "")
            if let parsed = URL(string: url) {
                for pair in nameValue.split(separator: ";") {
                    let parts = pair.split(separator: "=", maxSplits: 1).map {
                        String($0).trimmingCharacters(in: .whitespaces)
                    }
                    guard parts.count == 2, !parts[0].isEmpty else { continue }
                    if let cookie = HTTPCookie(properties: [
                        .originURL: parsed, .name: parts[0],
                        .value: parts[1], .path: "/",
                    ]) {
                        CookieSync.setCookieBoth(cookie)
                    }
                }
            }
            return ""
        case "cookie.remove", "cookie.removeCookie":
            if let parsed = URL(string: String(describing: args.first ?? "")) {
                CookieSync.removeCookies(for: parsed)
            }
            return ""
        case "base64encode":
            return Data(String(describing: args.first ?? "").utf8).base64EncodedString()
        case "base64decode":
            let text = String(describing: args.first ?? "")
            if let data = OfflineScriptCrypto.decodeBase64(text),
               let decoded = String(data: data, encoding: .utf8) {
                return decoded
            }
            return ""
        case "getWebViewUA":
            return Self.userAgent
        case "getsourceurl":
            return source.bookSourceUrl
        case "getLoginUser":
            return OfflineSourceVars.value(source.bookSourceUrl, "loginUser")
        case "startBrowser", "startBrowserWithShouldOverrideUrlLoading":
            // 与 Web 源同口径的登录检测（目标10）：原生 HTTP 拉页后
            // 比对 Cookie 变化/页面特征并广播。
            let url = String(describing: args.first ?? "")
            let target = URL(string: url) ?? URL(string: source.bookSourceUrl)
            let before = CookieSync.snapshot(for: target)
            var html = ""
            if let target {
                var request = URLRequest(url: target)
                request.timeoutInterval = 20
                request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                if let (data, _) = try? await URLSession.shared.data(for: request) {
                    html = LocalLibrary.decodeText(data) ?? ""
                }
            }
            CookieSync.checkLoginSuccess(
                sourceURL: source.bookSourceUrl, before: before,
                url: target, html: html)
            return html
        case "log", "showToast", "showLongToast":
            Diagnostics.shared.record(
                "SOURCE", "书源日志：\(args.map { String(describing: $0) }.joined(separator: " "))")
            return ""
        default:
            // 同步分发面已实现的名字（httpSync/getWidth/webviewajax
            // 等）走后台同步分发兜底，prompt 桥不可用降级时
            // cay.http/java.ajax 的 Promise 口径仍成立；未知名字
            // 保持旧口径返回空串，不突然 reject 弄挂引擎。
            if syncHost.isSupportedSyncCall(name) {
                return await performSyncCallInBackground(name: name, args: args)
            }
            Diagnostics.shared.record("SOURCE", "ruleBridge 未实现：\(name)")
            return ""
        }
    }

    /// 异步桥兜底：后台线程跑同步分发（网络类名字会阻塞该线程，
    /// 不上主线程），结果回主线程交付。
    private func performSyncCallInBackground(
        name: String, args: [Any]
    ) async -> Any {
        let host = syncHost
        let box = SyncCallBox()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                box.value = host.performSyncCall(name: name, args: args) ?? ""
                DispatchQueue.main.async {
                    continuation.resume(returning: box.value ?? "")
                }
            }
        }
    }

    private final class SyncCallBox {
        var value: Any?
    }

    private func resolve(callID: Int, payload: Any) {
        guard let webView else { return }
        let json: String
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            json = text
        } else if let text = payload as? String,
                  let data = try? JSONSerialization.data(withJSONObject: [text]),
                  let wrapped = String(data: data, encoding: .utf8) {
            json = String(wrapped.dropFirst().dropLast())
        } else {
            json = "null"
        }
        webView.evaluateJavaScript("window.__bridgeResolve(\(callID), \(json));")
    }

    private func performHTTP(_ args: [Any]) async -> Any {
        let method = String(describing: args.first ?? "get").uppercased()
        let rawURL = String(describing: args.dropFirst().first ?? "")
        guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ["__error": "无效地址：\(rawURL)"]
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 40
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        if args.count > 3, let rawHeaders = args[3] as? String,
           let data = rawHeaders.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (key, value) in headers {
                request.setValue(String(describing: value), forHTTPHeaderField: key)
            }
        }
        let contentType = args.count > 5 ? String(describing: args[5]) : ""
        let charset = args.count > 6 ? String(describing: args[6]) : ""
        if !contentType.isEmpty {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if method != "GET", method != "HEAD", args.count > 2 {
            let body = String(describing: args[2])
            if !body.isEmpty, body != "nil", body != "<null>" {
                request.httpBody = SourceHTTP.encodeBody(body, charset: charset)
            }
        }
        if let cookie = HTTPCookieStorage.shared.cookies(for: url)?
            .map({ "\($0.name)=\($0.value)" })
            .joined(separator: "; "), !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            if http?.statusCode == 401, source.requiresKey {
                OfflineSourceVars.markKeyInvalid(sourceURL: source.bookSourceUrl)
            }
            var headers: [String: [String]] = [:]
            http?.allHeaderFields.forEach { key, value in
                headers[String(describing: key)] = [String(describing: value)]
            }
            return [
                "statusCode": http?.statusCode ?? 0,
                "url": response.url?.absoluteString ?? rawURL,
                "headers": headers,
                "body": data.base64EncodedString(),
                "data": SourceHTTP.decode(data, charset: charset, contentType: http?.value(forHTTPHeaderField: "Content-Type")) ?? "",
                "statusMessage": "",
            ]
        } catch {
            return ["__error": error.localizedDescription]
        }
    }

    // MARK: - JS shim

    private static let bridgeShim = """
    (function () {
      window.__bridgeSeq = 0;
      window.__bridgePending = new Map();
      window.__bridgeResolve = function (id, payload) {
        var pending = window.__bridgePending.get(id);
        if (!pending) return;
        window.__bridgePending.delete(id);
        if (payload && payload.__error) pending.reject(new Error(payload.__error));
        else pending.resolve(payload);
      };
      window.flutter_inappwebview = {
        callHandler: function (name) {
          var args = Array.prototype.slice.call(arguments, 1);
          return new Promise(function (resolve, reject) {
            var id = ++window.__bridgeSeq;
            window.__bridgePending.set(id, { resolve: resolve, reject: reject });
            try {
              window.webkit.messageHandlers.ruleBridge.postMessage({ id: id, name: name, args: args });
            } catch (error) {
              window.__bridgePending.delete(id);
              reject(error);
            }
          });
        }
      };
      function base64Bytes(text) {
        var binary = atob(String(text || ''));
        var bytes = new Uint8Array(binary.length);
        for (var i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
        return bytes;
      }
      window.__engineFetch = function (url, init) {
        init = init || {};
        var headers = init.headers || {};
        var contentType = '';
        try { contentType = headers['content-type'] || headers['Content-Type'] || ''; } catch (e) {}
        var args = [init.method || 'GET', String(url), init.body == null ? '' : String(init.body), JSON.stringify(headers), true, contentType, init.charset || ''];
        return window.flutter_inappwebview.callHandler('http', ...args).then(function (res) {
          if (!res || res.__error) throw new Error((res && res.__error) || 'http failed');
          var bytes = base64Bytes(res.body);
          return {
            ok: res.statusCode >= 200 && res.statusCode < 300,
            status: res.statusCode,
            url: res.url,
            headers: {
              get: function (name) {
                var map = res.headers || {};
                var value = map[name] || map[String(name).toLowerCase()];
                return Array.isArray(value) ? value[0] : value;
              }
            },
            text: function () { return Promise.resolve(res.data || ''); },
            arrayBuffer: function () { return Promise.resolve(bytes.buffer); }
          };
        });
      };
    })();
    """
}
