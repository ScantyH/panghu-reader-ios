import Foundation
import WebKit
import CryptoKit
import UIKit

/// 在 App 内跑 WebView 书源：把书源的 HTML 脚本放进离屏 WKWebView，
/// 用原生桥接 `flutter_inappwebview.callHandler`（http / cookie / cache / variable），
/// 脚本里自带的签名、加密逻辑仍然在 JS 里执行，不依赖后端。
/// 网页源主执行保留 WKWebView（DOM/jQuery 依赖）；页面脚本/@js
/// 片段的宿主调用经 prompt 同步桥（OfflineSyncPromptBridge）分发
/// 到 SyncScriptHost 同步拿值，纯脚本/解密类操作也可走
/// evaluateSyncScript 的 JavaScriptCore 代际。两引擎 JS 堆互不
/// 共享，变量/Cookie 走共享存储。
@MainActor
final class WebSourceRuntime: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, OfflineBookRuntime {
    let source: OfflineSource
    private(set) var isReady = false
    /// 超时僵尸标记：置位后本 runtime 待隔离，Store 下次取时 dispose 重建，不再还池。
    private(set) var isPoisoned = false
    /// 连续超时次数：成功调用清零，毒化时 +1（Store 熔断以池键记账为主，
    /// 这里供诊断与单 runtime 判断）。
    private(set) var consecutiveTimeouts = 0
    /// 在途调用数（含已超时、底层 JS 还没跑完的僵尸），供空闲回收避让。
    var isBusy: Bool { activeCalls > 0 }

    private var webView: WKWebView?
    /// 双引擎同步侧：本 lane 独占一个 JSContext，只跑纯脚本/解密
    /// 同步求值；页面脚本仍在 WKWebView 里。
    private let syncHost: SyncScriptHost
    /// prompt 同步桥：页面 JS 同步宿主调用的原生落点（后台分发，
    /// 主线程不堵；毒化/dispose 时 failPending 解挂页面 JS）。
    private let syncBridge: OfflineSyncPromptBridge
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var navigationFinished = false
    /// vars/cache 只是共享持久存储的快照：写入逐键合并落盘，调用前刷新快照，
    /// 各 lane 看到同一份 key/token；JS 堆状态（如段落 key 映射）不进快照、
    /// 只活在本 lane 的 WKWebView 里，不跨组共享。
    private var vars: [String: String] = [:]
    private var cache: [String: String] = [:]
    private var deviceID: String
    /// 组内串行闸：同一 lane 的调用排队串行，不同 lane 各有自己的闸、组间并行。
    private let gate = OfflineRuntimeSerialGate()
    private var activeCalls = 0
    /// prepare 前的 Cookie 快照：导航完成后比对检测登录成功（目标10），
    /// 不能在 didFinish 才拍（那时新 Cookie 已在 WK 里，比对必误报）。
    private var loginCookieSnapshot: [String: String] = [:]

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    init(source: OfflineSource) throws {
        self.source = source
        // deviceID 单飞：共享存储里只生成一次，全部 lane 用同一个。
        deviceID = OfflineSourceVars.deviceID(sourceURL: source.bookSourceUrl)
        vars = OfflineSourceVars.load(source.bookSourceUrl)
        cache = OfflineSourceVars.loadCache(source.bookSourceUrl)
        cache["pyqdDid"] = deviceID
        syncHost = SyncScriptHost(
            sourceURL: source.bookSourceUrl,
            userAgent: Self.userAgent,
            requiresKey: source.requiresKey)
        syncBridge = OfflineSyncPromptBridge(host: syncHost)
        super.init()
        if !source.html.isEmpty {
            setupWebView()
        }
    }

    private func setupWebView() {
        let configuration = WKWebViewConfiguration()
        // 全部 lane 显式共用默认持久存储：Cookie/登录态/localStorage 跨组共享，
        // 不随 lane 销毁而丢；隔离的只有 JS 堆与执行线程。
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(self, name: "sourceBridge")

        let webView = WKWebView(frame: CGRect(x: -4, y: -4, width: 2, height: 2), configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.alpha = 0.01
        webView.customUserAgent = Self.userAgent
        self.webView = webView
        // 与规则源对齐：把原生 HTTPCookieStorage 里的登录 Cookie 灌进 WebView。
        CookieSync.seed(into: webView)
        // 挂到窗口上，避免离屏 WebView 的定时器/网络被系统挂起
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            window.addSubview(webView)
        }
    }

    func prepare() async throws {
        guard !source.html.isEmpty else {
            throw LocalLibraryError.message("这个书源不是 WebView 书源，离线规则引擎尚未支持")
        }
        guard !isReady else { return }
        guard let webView else { throw LocalLibraryError.message("WebView 创建失败") }
        loginCookieSnapshot = CookieSync.snapshot(for: URL(string: source.bookSourceUrl))

        // 加载书源页面前先把原生登录 Cookie 灌回 WK 并等完成（目标7），
        // 避免页面脚本先跑、Cookie 后到的竞速；重建 lane 同样走这里。
        await withCheckedContinuation { continuation in
            CookieSync.seed(into: webView) { continuation.resume() }
        }
        let jquery = loadJQuery()
        let shim = jquery + "\n" + Self.bridgeShim + "\n" + OfflineScriptHostShim.js
        webView.configuration.userContentController.addUserScript(
            WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navigationContinuation = continuation
            navigationFinished = false
            let html = rewrittenHTML()
            if let base = URL(string: source.bookSourceUrl) {
                webView.loadHTMLString(html, baseURL: base)
            } else {
                webView.loadHTMLString(html, baseURL: nil)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if !self.navigationFinished {
                    self.finishNavigation(error: LocalLibraryError.message("书源页面加载超时"))
                }
            }
        }

        // 给页面脚本一点初始化时间
        try? await Task.sleep(nanoseconds: 400_000_000)
        // 重申同步宿主面（页面脚本可能赋值覆盖 java/cay 等，合并
        // 钩子已保留同步面，这里再兜一层）并导出书源函数；求值
        // 带超时，页面死循环时 prepare 明确失败毒化，不无限挂。
        do {
            _ = try await OfflineWKTimeout.evaluate(
                webView,
                "if (typeof window.__phReassertHost === 'function') window.__phReassertHost();",
                seconds: 5)
            _ = try await OfflineWKTimeout.evaluate(
                webView, Self.exportShim, seconds: 5)
        } catch let error as OfflineWKTimeoutError {
            markPoisoned()
            throw LocalLibraryError.message(error.message)
        } catch {
            // 普通 JS 异常不挡 prepare，函数缺失在调用时明确报错。
            Diagnostics.shared.record(
                "SOURCE", "书源函数导出异常：\(error.localizedDescription)")
        }
        // jsLib 载入同步宿主全局（@js 片段经 evaluateSyncScript
        // 求值时可调用）；后台载入带看门狗，失败只记诊断不挡 WK。
        if let message = await syncHost.loadLibraryIfPresent(
            rawJSON: source.rawJSON) {
            Diagnostics.shared.record(
                "SOURCE", "同步宿主 jsLib 载入失败（WK 主链路不受影响）：\(message)")
        }
        isReady = true
        Diagnostics.shared.record("SOURCE", "已载入书源 \(source.name)")
    }

    private func rewrittenHTML() -> String {
        var html = source.html
        for pair in source.rewrites {
            let parts = pair.components(separatedBy: "=>")
            if parts.count == 2, !parts[0].isEmpty {
                html = html.replacingOccurrences(of: parts[0], with: parts[1])
            }
        }
        return html
    }

    private func loadJQuery() -> String {
        if let url = Bundle.main.url(forResource: "jquery.min", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return ""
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

    // MARK: - 调用书源函数

    /// 调用前从共享存储刷新 vars/cache 快照：其它 lane 刚写的 key/token
    /// 本组立刻可见。段落 key 映射等 JS 堆状态不在快照里、只在本 lane
    /// 的 JS 内（markers 组靠自己跑 content() 建映射），不跨组共享。
    func refreshSharedState() async {
        refreshSnapshot()
    }

    private func refreshSnapshot() {
        vars = OfflineSourceVars.load(source.bookSourceUrl)
        cache = OfflineSourceVars.loadCache(source.bookSourceUrl)
        deviceID = OfflineSourceVars.deviceID(sourceURL: source.bookSourceUrl)
        cache["pyqdDid"] = deviceID
    }

    /// 标记超时僵尸待隔离：唤醒组内排队者让它们失败退出（不在僵尸后排队），
    /// Store 下次取该 lane 时 dispose 本 runtime 并重建，不把僵尸还池。
    func markPoisoned() {
        guard !isPoisoned else { return }
        isPoisoned = true
        consecutiveTimeouts += 1
        // 解挂在途 prompt 同步调用并停载，页面 JS 立刻抛错退出，
        // 不挂在同步桥上等网络；Store 下次取 lane 时 dispose 重建。
        syncBridge.failPending(reason: "书源运行时已隔离，请重新取运行时")
        webView?.stopLoading()
        gate.invalidate()
        Diagnostics.shared.record("SOURCE", "书源 \(source.name) 运行时超时僵尸，已标记待隔离重建")
    }

    /// 成功完成一次调用：清连续超时并广播，Store 据此清该 lane 熔断。
    private func noteCallSucceeded() {
        consecutiveTimeouts = 0
        NotificationCenter.default.post(
            name: .phSourceRuntimeCallSucceeded, object: self)
    }

    /// 健康检查（目标7）：2 秒内 JS 能求值且运行时对象就绪才算活着；
    /// 同步死循环挂死的 JS 求值永不返回，竞速超时即判僵尸。
    func healthCheck() async -> Bool {
        guard isReady, !isPoisoned, let webView else { return false }
        let value = try? await OfflineWKTimeout.evaluate(
            webView, "window.__sourceRuntime ? 2 : 0", seconds: 2)
        return (value as? NSNumber)?.intValue == 2
    }

    /// 取组内串行闸并刷新共享快照，返回闸 token；调用方必须 endSerial。
    /// 超时场景下闸由底层 work 任务持有到 JS 真正跑完，僵尸不与新调用同组交错。
    private func beginSerial() async throws -> Int {
        guard isReady, webView != nil else {
            throw LocalLibraryError.message("书源还没有准备好")
        }
        guard !isPoisoned else {
            throw LocalLibraryError.message("书源运行时已隔离，请重新取运行时")
        }
        let token = await gate.acquire()
        guard isReady, webView != nil, !isPoisoned, !Task.isCancelled else {
            gate.release(token)
            if Task.isCancelled { throw CancellationError() }
            throw LocalLibraryError.message("书源运行时已隔离，请重新取运行时")
        }
        activeCalls += 1
        refreshSnapshot()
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

    func call(_ function: String, _ args: [Any]) async throws -> Any? {
        let token = try await beginSerial()
        let outcome = OfflineRuntimeCallOutcome()
        let work = Task<Void, Never> { @MainActor in
            defer { self.endSerial(token) }
            do {
                outcome.value = try await self.callRaw(function, args)
            } catch {
                outcome.error = error.localizedDescription
            }
        }
        let race = await OfflineRuntimeTimeout.race(seconds: Self.callTimeoutSeconds, work: work)
        if race.timedOut {
            markPoisoned()
            throw LocalLibraryError.message("书源调用超时，已隔离该书源运行时")
        }
        if let error = outcome.error {
            throw LocalLibraryError.message(error)
        }
        noteCallSucceeded()
        return outcome.value
    }

    private func callRaw(_ function: String, _ args: [Any]) async throws -> Any? {
        guard isReady, let webView else {
            throw LocalLibraryError.message("书源还没有准备好")
        }
        let argsData = try JSONSerialization.data(withJSONObject: args)
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        let js = """
        if (!window.__sourceRuntime || typeof window.__sourceRuntime.\(function) !== 'function') {
          throw new Error('书源没有实现 \(function)');
        }
        return await window.__sourceRuntime.\(function).apply(window, \(argsJSON));
        """
        let result = try await webView.callAsyncJavaScript(
            js,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        return result
    }

    /// 双引擎同步脚本（协议口径见 OfflineBookRuntime）：纯脚本/
    /// 解密走 JavaScriptCore 代际后台求值，同步写法直接拿值；
    /// 与页面调用共用组内串行闸，避免与在途页面脚本交错改 vars。
    /// 页面/DOM 脚本不走这里。超时由同步宿主放弃代际自愈，
    /// 不毒化 WK lane（页面状态不受牵连），下次求值自动重建。
    func evaluateSyncScript(
        _ script: String, bindings: [String: Any], timeoutSeconds: Double
    ) async throws -> Any? {
        let token = try await beginSerial()
        defer { endSerial(token) }
        var merged = bindings
        if merged["baseUrl"] == nil { merged["baseUrl"] = source.bookSourceUrl }
        let value = try await syncHost.evaluateAsync(
            script, bindings: merged, timeoutSeconds: timeoutSeconds)
        // 同步脚本可能写了 vars/cache，刷新本 lane 快照再返回，
        // 后续页面桥接读到的快照不落后于共享存储。
        refreshSnapshot()
        noteCallSucceeded()
        return value
    }

    func search(_ keyword: String, page: Int) async throws -> [Any] {
        let value = try await call("search", [keyword, page])
        return OfflineSourceStore.mapResults(value)
    }

    func info(_ bookUrl: String) async throws -> Any? {
        try await call("info", [bookUrl])
    }

    func chapters(tocUrl: String) async throws -> [OfflineChapter] {
        let value = try await call("chapter", [tocUrl])
        return OfflineSourceStore.mapChapters(value, base: source.bookSourceUrl)
    }

    func content(chapterUrl: String) async throws -> String {
        // 正文 60 秒封顶（桥接 http 单次 40 秒，留足正常慢请求）：超时说明
        // JS 已成僵尸，标记待隔离、下次取 runtime 时 dispose 重建；
        // 串行闸由底层任务持有到 JS 跑完，僵尸不与同组新调用交错。
        // 调用前已在 beginSerial 刷新 vars/cache 快照（共享 key/token）。
        let token = try await beginSerial()
        let work = Task<(text: String?, error: String?), Never> { @MainActor in
            defer { self.endSerial(token) }
            do {
                return (try await self.contentRaw(chapterUrl: chapterUrl), nil)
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

    private func contentRaw(chapterUrl: String) async throws -> String {
        let value = try await callRaw("content", [chapterUrl])
        if let text = value as? String { return text }
        if let dict = value as? [String: Any], let text = dict["content"] as? String { return text }
        return ""
    }

    func qget(_ url: String) async throws -> String? {
        // 孤岛分组隔离：qget 在本 lane 内串行、8 秒封顶；超时后底层 JS
        // 成僵尸继续跑完（串行闸被它持有），本 runtime 标记待隔离，
        // Store 下次取该 lane 时 dispose 重建，不把僵尸还池复用。
        // 调用前已在 beginSerial 刷新 vars/cache 快照（共享 key/token）；
        // 段落 key 映射只在 markers lane 的 JS 内，不跨组共享。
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
        syncBridge.failPending(reason: "书源运行时已销毁")
        syncHost.shutdown()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "sourceBridge")
        webView?.uiDelegate = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        isReady = false
    }

    // MARK: - prompt 同步桥（WKUIDelegate）

    /// 页面 JS 的同步宿主调用走 prompt 魔术字：挂起 JS、后台分发、
    /// completion 回值，主线程不堵。非魔术 prompt 保持旧口径回空
    /// 不弹 UI（书源页面弹窗不打扰用户）。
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
        Diagnostics.shared.record("SOURCE", "书源页面 prompt 已抑制：\(prompt)")
        completionHandler(nil)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        Diagnostics.shared.record("SOURCE", "书源页面 alert 已抑制：\(message)")
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        Diagnostics.shared.record("SOURCE", "书源页面 confirm 已抑制：\(message)")
        completionHandler(false)
    }

    // MARK: - 导航

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 先同步 Cookie 再检测：快照读的是原生存储，同步完成才比对得准。
        let before = loginCookieSnapshot
        CookieSync.sync(from: webView) { [weak self] in
            guard let self else { return }
            CookieSync.checkLoginSuccess(
                sourceURL: self.source.bookSourceUrl, before: before,
                url: URL(string: self.source.bookSourceUrl))
            self.loginCookieSnapshot = CookieSync.snapshot(
                for: URL(string: self.source.bookSourceUrl))
        }
        finishNavigation(error: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error: error)
    }

    // MARK: - 桥接

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "sourceBridge",
              let body = message.body as? [String: Any],
              let callID = body["id"] as? Int,
              let name = body["name"] as? String else { return }
        let args = body["args"] as? [Any] ?? []
        Task { @MainActor in
            let payload = await handleBridge(name: name, args: args)
            resolve(callID: callID, payload: payload)
        }
    }

    private func resolve(callID: Int, payload: Any) {
        guard let webView else { return }
        let data: Data
        if JSONSerialization.isValidJSONObject(payload),
           let encoded = try? JSONSerialization.data(withJSONObject: payload) {
            data = encoded
        } else if let text = payload as? String,
                  let encoded = try? JSONSerialization.data(withJSONObject: [text]),
                  let wrapped = String(data: encoded, encoding: .utf8) {
            // 字符串直接作为 JSON 字符串传入
            data = Data(wrapped.dropFirst().dropLast().utf8)
        } else {
            data = Data("null".utf8)
        }
        let json = String(decoding: data, as: UTF8.self)
        webView.evaluateJavaScript("window.__bridgeResolve(\(callID), \(json));")
    }

    private func handleBridge(name: String, args: [Any]) async -> Any {
        // 宿主解密面（目标8）：cay.crypto.*/cay.encoding.*/java.* 兼容名
        // 先走 OfflineScriptCrypto，未命中再落到下面原有桥接。
        if let crypto = OfflineScriptCrypto.handle(name: name, args: args) {
            return crypto
        }
        switch name {
        case "getVariable":
            // 读共享存储而非本 lane 快照：其它 lane 刚写的变量立刻可见。
            // 非标量变量返回解析后的对象/数组（目标7），标量返回字符串。
            let key = String(describing: args.first ?? "")
            if let json = OfflineSourceVars.jsonValue(source.bookSourceUrl, key) {
                return json
            }
            let value = OfflineSourceVars.value(source.bookSourceUrl, key)
            vars[key] = value
            return value
        case "getVariableAll":
            // source.getVariable() 无参：整表 JSON 字符串（孤岛口径）。
            let all = OfflineSourceVars.allVariables(source.bookSourceUrl)
            let data = try? JSONSerialization.data(withJSONObject: all)
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        case "setVariable":
            // 逐键合并落盘：只写这一键，不拿本 lane 快照整表覆盖其它 lane 的写入。
            // 对象/数组/数字/布尔走 JSON 表，null 删键（目标7）。
            let key = String(describing: args.first ?? "")
            let raw = args.dropFirst().first
            if raw == nil || raw is NSNull {
                vars.removeValue(forKey: key)
                OfflineSourceVars.setValue(nil, forKey: key, sourceURL: source.bookSourceUrl)
                return ""
            }
            if let value = raw as? String {
                vars[key] = value
                OfflineSourceVars.setValue(value, forKey: key, sourceURL: source.bookSourceUrl)
                return value
            }
            OfflineSourceVars.setJSONValue(raw, forKey: key, sourceURL: source.bookSourceUrl)
            return raw ?? ""
        case "showToast", "showLongToast":
            Diagnostics.shared.record("SOURCE", "书源提示：\(String(describing: args.first ?? ""))")
            return ""
        case "log":
            Diagnostics.shared.record("SOURCE", "书源日志：\(args.map { String(describing: $0) }.joined(separator: " "))")
            return "" 
        case "http":
            return await performHTTP(args)
        case "cookie.get", "cookie.getCookie":
            let url = String(describing: args.first ?? "")
            return cookies(for: url)
        case "cookie.set":
            setCookie(args)
            return ""
        case "cookie.setcookie":
            setCookie(args)
            return ""
        case "cookie.remove", "cookie.removeCookie":
            let url = String(describing: args.first ?? "")
            if let parsed = URL(string: url) {
                CookieSync.removeCookies(for: parsed)
            }
            return ""
        case "cache.get":
            let key = String(describing: args.first ?? "")
            if let json = OfflineSourceVars.cacheJSONValue(source.bookSourceUrl, key) {
                return json
            }
            return cacheValue(key)
        case "cache.set":
            // 逐键合并落盘，同 setVariable 口径；非标量走 JSON 表，null 删键。
            let key = String(describing: args.first ?? "")
            let raw = args.dropFirst().first
            if raw == nil || raw is NSNull {
                cache.removeValue(forKey: key)
                OfflineSourceVars.setCacheValue(nil, forKey: key, sourceURL: source.bookSourceUrl)
            } else if let value = raw as? String {
                cache[key] = value
                OfflineSourceVars.setCacheValue(value, forKey: key, sourceURL: source.bookSourceUrl)
            } else {
                OfflineSourceVars.setCacheJSONValue(raw, forKey: key, sourceURL: source.bookSourceUrl)
            }
            return ""
        case "cache.remove":
            let key = String(describing: args.first ?? "")
            cache.removeValue(forKey: key)
            OfflineSourceVars.setCacheValue(nil, forKey: key, sourceURL: source.bookSourceUrl)
            return ""
        case "base64encode":
            return Data(String(describing: args.first ?? "").utf8).base64EncodedString()
        case "base64decode":
            let text = String(describing: args.first ?? "")
            if let data = Data(base64Encoded: text), let decoded = String(data: data, encoding: .utf8) {
                return decoded
            }
            return ""
        case "htmlToText":
            return htmlToText(String(describing: args.first ?? ""))
        case "getWebViewUA":
            return Self.userAgent
        case "id":
            return deviceID
        case "device":
            return "ios"
        case "version":
            return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        case "buildNumber":
            return Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        case "getsourceurl":
            return source.bookSourceUrl
        case "getReadBook":
            return String(describing: args.first ?? "")
        case "getdurChapterIndex":
            return args.first ?? 0
        case "getsearch":
            return String(describing: args.first ?? "")
        case "getLoginUser":
            return OfflineSourceVars.value(source.bookSourceUrl, "loginUser")
        case "toTraditional", "toSimplified":
            return String(describing: args.first ?? "")
        case "utf8ToGbkUrlEncoded":
            return String(describing: args.first ?? "").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        case "text", "addbook", "back", "voice",
             "showsvg", "startBrowserDp", "startBrowserDpwithHtml",
             "startBrowserDpWithShouldOverrideUrlLoading", "searchbook",
             "getVerificationCode", "setHtml", "showvideoplay":
            return ""
        case "getsvg", "addsvg":
            return []
        case "CookieJar":
            return true
        case "cache.allget":
            return UserDefaults.standard.string(forKey: "offline.globalCache." + String(describing: args.first ?? "")) ?? ""
        case "cache.allset":
            let key = String(describing: args.first ?? "")
            let value = String(describing: args.dropFirst().first ?? "")
            UserDefaults.standard.set(value, forKey: "offline.globalCache." + key)
            return ""
        case "cache.allremove":
            UserDefaults.standard.removeObject(forKey: "offline.globalCache." + String(describing: args.first ?? ""))
            return ""
        case "getWidth":
            return Int(UIScreen.main.bounds.width)
        case "getHeight":
            return Int(UIScreen.main.bounds.height)
        case "getDirectoryList":
            let bookUrl = String(describing: args.first ?? "")
            let chapters = ReaderCache.loadTOC(bookUrl: bookUrl) ?? []
            return chapters.map { ["index": $0.index, "name": $0.title, "url": $0.url] }
        case "refreshContent", "refreshExplore":
            NotificationCenter.default.post(name: .phShelfChanged, object: nil)
            return ""
        case "openurl":
            let raw = String(describing: args.first ?? "")
            if let url = URL(string: raw) {
                await MainActor.run { UIApplication.shared.open(url) }
            }
            return true
        case "putLyric":
            let book = String(describing: args.first ?? "")
            let index = String(describing: args.dropFirst().first ?? "")
            let lyric = String(describing: args.dropFirst(2).first ?? "")
            UserDefaults.standard.set(lyric, forKey: "offline.lyric.\(book).\(index)")
            return true
        case "startBrowser", "startBrowserWithShouldOverrideUrlLoading":
            // 登录成功检测（目标10）：调用前拍 Cookie 快照，返回后比对
            // Cookie 变化/页面特征，命中广播并刷新各 lane 共享状态。
            let url = String(describing: args.first ?? "")
            let header = args.count > 2 ? String(describing: args[2]) : ""
            let target = URL(string: url) ?? URL(string: source.bookSourceUrl)
            let before = CookieSync.snapshot(for: target)
            let html = await fetchText(url: url, headersJSON: header) ?? ""
            CookieSync.checkLoginSuccess(
                sourceURL: source.bookSourceUrl, before: before,
                url: target, html: html)
            return html
        case "webviewajax":
            let url = String(describing: args.first ?? "")
            let body = args.count > 2 ? String(describing: args[2]) : ""
            let header = args.count > 3 ? String(describing: args[3]) : ""
            return await fetchText(url: url, headersJSON: header, method: "POST", body: body) ?? ""
        default:
            // 同步分发面已实现的名字（httpSync/getWidth/webviewajax
            // 等）走后台同步分发兜底，prompt 桥不可用降级时
            // cay.http/java.ajax 的 Promise 口径仍成立；未知名字
            // 保持旧口径返回空串，不突然 reject 弄挂引擎。
            if syncHost.isSupportedSyncCall(name) {
                return await performSyncCallInBackground(name: name, args: args)
            }
            Diagnostics.shared.record("SOURCE", "bridge 未实现：\(name)")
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

    private func cacheValue(_ key: String) -> String {
        // 密钥与 cache 都以共享存储为准（其它 lane 可能刚更新），快照只作兜底。
        let sharedKey = OfflineSourceVars.value(source.bookSourceUrl, "key")
        let keyValue = sharedKey.isEmpty ? (vars["key"] ?? "") : sharedKey
        let sharedCache = OfflineSourceVars.cacheValue(source.bookSourceUrl, key)
        if !sharedCache.isEmpty {
            cache[key] = sharedCache
        }
        // 用户刚改过密钥时，旧 cache 里的 pyqdKey 可能还是失效值；变量优先。
        if (key == "pyqdKey" || key == "qdAuthKey"), !keyValue.isEmpty {
            return keyValue
        }
        if let value = cache[key], !value.isEmpty { return value }
        switch key {
        case "pyqdKey", "qdAuthKey":
            return keyValue
        case "pyqdDid":
            return deviceID
        case "qdAuthToken":
            guard !keyValue.isEmpty else { return "" }
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            return Self.md5("\(keyValue)|\(stamp)")
        case "LoginInfo":
            guard !keyValue.isEmpty else { return "" }
            return "{\"书源密钥\":\"\(keyValue)\",\"key\":\"\(keyValue)\"}"
        default:
            return ""
        }
    }

    private static func md5(_ text: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 书源规则里的 startBrowser / webviewajax：用原生 HTTP 拉页面并返回正文。
    private func fetchText(url raw: String, headersJSON: String, method: String = "GET", body: String = "") async -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.httpMethod = method
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let data = headersJSON.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (name, value) in dict {
                request.setValue(String(describing: value), forHTTPHeaderField: name)
            }
        }
        if !body.isEmpty {
            request.httpBody = Data(body.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        guard let (data, http) = try? await SourceHTTP.fetch(request, cacheTTL: 0) else { return nil }
        let mime = http.value(forHTTPHeaderField: "Content-Type")
        return SourceHTTP.decode(data, charset: "", contentType: mime) ?? LocalLibrary.decodeText(data)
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
        if !contentType.isEmpty {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if method != "GET", method != "HEAD", args.count > 2 {
            let body = String(describing: args[2])
            if !body.isEmpty, body != "nil", body != "<null>" {
                request.httpBody = Data(body.utf8)
            }
        }
        request.setValue(source.bookSourceUrl, forHTTPHeaderField: "Referer")
        if let cookie = HTTPCookieStorage.shared.cookies(for: url)?.map({ "\($0.name)=\($0.value)" }).joined(separator: "; "),
           !cookie.isEmpty {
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
            let text = LocalLibrary.decodeText(data) ?? ""
            return [
                "statusCode": http?.statusCode ?? 0,
                "url": response.url?.absoluteString ?? rawURL,
                "headers": headers,
                "body": data.base64EncodedString(),
                "data": text,
                "statusMessage": "",
            ]
        } catch {
            Diagnostics.shared.record("SOURCE", "HTTP 失败 \(method) \(rawURL)：\(error.localizedDescription)")
            // 源脚本的 http.Get 会把异常吞成 null，再访问 r.data 时报
            // “Cannot read properties of null”。这里重试一次，并返回结构化
            // 响应而不是 reject，让源能给出可读错误，而不是抛 JS TypeError。
            if let (data, response) = try? await URLSession.shared.data(for: request) {
                let http = response as? HTTPURLResponse
                return [
                    "statusCode": http?.statusCode ?? 0,
                    "url": response.url?.absoluteString ?? rawURL,
                    "headers": [String: [String]](),
                    "body": data.base64EncodedString(),
                    "data": LocalLibrary.decodeText(data) ?? "",
                    "statusMessage": "",
                ]
            }
            return [
                "statusCode": 0,
                "url": rawURL,
                "headers": [String: [String]](),
                "body": "",
                "data": "{}",
                "statusMessage": error.localizedDescription,
            ]
        }
    }

    private func cookies(for rawURL: String) -> String {
        guard let url = URL(string: rawURL),
              let cookies = HTTPCookieStorage.shared.cookies(for: url) else { return "" }
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private func setCookie(_ args: [Any]) {
        // cay.cookies.set 口径：写入 "a=b; c=d" 多对，按名值拆分；
        // 双写原生+WK 存储，lane 重建不丢（目标7/10）。
        let rawURL = String(describing: args.first ?? "")
        let nameValue = String(describing: args.dropFirst().first ?? "")
        guard let url = URL(string: rawURL) else { return }
        for pair in nameValue.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2, !parts[0].isEmpty else { continue }
            if let cookie = HTTPCookie(properties: [
                .originURL: url,
                .name: parts[0],
                .value: parts[1],
                .path: "/",
            ]) {
                CookieSync.setCookieBoth(cookie)
            }
        }
    }

    private func htmlToText(_ html: String) -> String {
        html
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 注：vars/cache 写入已全部改逐键合并（OfflineSourceVars.setValue /
    // setCacheValue），不再有整表 persist，避免多 lane 并发互相覆盖。

    // MARK: - JS

    private static let bridgeShim = """
    (function () {
      if (window.__bridgeInstalled) return;
      window.__bridgeInstalled = true;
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
              window.webkit.messageHandlers.sourceBridge.postMessage({ id: id, name: name, args: args });
            } catch (error) {
              window.__bridgePending.delete(id);
              reject(error);
            }
          });
        }
      };
      window.flutterBridge = undefined;
    })();
    """

    private static let exportShim = """
    window.__sourceRuntime = (function () {
      var names = ['search', 'info', 'chapter', 'content', 'getfinds', 'find', 'pay', 'getloginurl', 'login', 'imagedecrypt'];
      var out = {};
      for (var i = 0; i < names.length; i++) {
        var name = names[i];
        try { out[name] = (typeof eval(name) === 'function') ? eval(name) : null; } catch (e) { out[name] = null; }
      }
      return out;
    })();
    """
}
