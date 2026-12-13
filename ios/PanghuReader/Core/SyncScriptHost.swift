import Foundation
import JavaScriptCore

/// 脚本同步宿主（双引擎的 JavaScriptCore 一侧）。
///
/// 背景：WKWebView 里的原生桥只能异步回 Promise，孤岛 QuickJS 宿主与
/// Legado 的同步写法（`var x = cay.crypto.md5('...')`、`java.ajax(url)`
/// 直接拿值）在 WK 里拿不到值。双引擎分工：
/// - 纯脚本/解密类操作（@js 片段、jsLib、签名/解密、变量/缓存/Cookie
///   读写、同步 ajax）走本类：JSContext 同步注入宿主工具，直接返回值。
/// - 规则引擎本体（rules-engine.js）强依赖 DOMParser/querySelector 做
///   CSS/XPath 解析，JavaScriptCore 没有 DOM，整套搬不过来，仍在
///   RuleSourceRuntime 的 WKWebView 里跑；网页源（html+jQuery/DOM）
///   同样保留 WebSourceRuntime 的 WKWebView。WK 内的宿主工具仍是
///   Promise 口径（见 OfflineScriptHostShim），同步写法只在本宿主成立。
///
/// 线程口径：JSContext 不是线程安全的，本类用一把递归锁串行化全部
/// 求值；`evaluate` 在调用线程同步执行（纯计算可上主线程，长脚本会
/// 堵调用线程），`evaluateAsync` 把求值搬到后台队列并支持脚本返回
/// Promise（await cay.http.*）。同步网络（java.ajax/request/fetch
/// 底层）用信号量等待 URLSession，禁止在主线程调用——主线程调用
/// 直接抛错，不假同步卡死 UI；runtime 的 evaluateSyncScript 走
/// evaluateAsync，天然不在主线程。
///
/// 已知边界（不虚构能力）：
/// - 无 DOM/document/window（window 指向全局对象本身，仅供
///   window.xxx 写法落到全局）、无 setTimeout/setInterval（与孤岛
///   14.9 同口径，不假定存在）、无 URL/URLSearchParams/TextEncoder；
///   atob/btoa/console/fetch 由 shim 提供（fetch 底层同步请求、
///   返回已 resolved 的 Promise）。
/// - cay.http.* 返回 Promise（孤岛口径），但底层是同步请求：await
///   它不会让出到事件循环，请求期间本宿主锁被占、同 lane 其它同步
///   脚本排队；不需要 await 的场景优先 java.ajax/request。
/// - 同步求值无法被外部打断（JavaScriptCore 公开 API 没有执行中断）：
///   死循环脚本会挂住求值线程，evaluateAsync 超时只能让调用方先
///   返回并毒化 runtime，挂死线程本身回收不了（与 WK 僵尸同级风险）。
/// - java.startBrowser/cay.webview.open 需要 UI，同步宿主直接抛错，
///   登录浏览器仍走 WK 路径。
/// - cay.login/cay.options 没有数据源，不提供（typeof 为 undefined），
///   不拿空对象冒充已登录/已配置。
final class SyncScriptHost {
    /// 同步脚本错误：JS 异常、Promise 未决、同步网络误用等统一走这里，
    /// message 即 JS 侧 Error 文案，调用方原样上抛。
    struct ScriptError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let sourceURL: String
    private let userAgent: String
    private let requiresKey: Bool
    private let context: JSContext
    /// 串行化全部 JS 求值；递归锁允许宿主回调里再入（当前回调不
    /// 再入求值，留递归防未来回调链自锁）。
    private let lock = NSRecursiveLock()
    /// 最近一次 JS 异常文案，exceptionHandler 写入、求值后检查。
    private var lastException: String?
    /// jsLib 是否已载入（prepare 时载一次，重复载入会重定义全局）。
    private(set) var libraryLoaded = false

    init(sourceURL: String, userAgent: String, requiresKey: Bool = false) {
        self.sourceURL = sourceURL
        self.userAgent = userAgent
        self.requiresKey = requiresKey
        context = JSContext()
        context.exceptionHandler = { [weak self] _, exception in
            self?.lastException = exception?.toString() ?? "未知 JS 异常"
        }
        installNativeCall()
        // shim 安装失败说明宿主面没装上，后续求值会以 ReferenceError
        // 暴露；这里只记诊断不抛（init 不抛错，runtime 构造口径不变）。
        lastException = nil
        _ = context.evaluateScript(Self.shimJS)
        if let error = lastException {
            Diagnostics.shared.record("SOURCE", "同步宿主 shim 安装失败：\(error)")
            lastException = nil
        }
    }

    // MARK: - 求值入口

    /// 同步求值一段脚本并直接返回结果（同步写法的落点）。
    /// 脚本可用顶层 `return 值`，也可按 Legado 习惯给 `result` 赋值
    /// （bindings 里的 result 是入参，未改动时不冒充返回值）。
    /// 脚本返回 Promise 时抛错并指明改用 evaluateAsync，不把
    /// Promise 对象当结果交出去。resetOperationTemp=true 时先清
    /// java.put 临时变量（单次操作作用域，孤岛 14.6 口径）；分段
    /// 求值同一操作时传 false。
    func evaluate(
        _ script: String,
        bindings: [String: Any] = [:],
        resetOperationTemp: Bool = true
    ) throws -> Any? {
        lock.lock()
        defer { lock.unlock() }
        if resetOperationTemp { resetTempLocked() }
        let value = try evaluateWrappedLocked(script, bindings: bindings)
        if Self.isThenable(value) {
            throw ScriptError(message: "同步脚本返回了 Promise，同步求值拿不到结果；请改用 evaluateAsync，或把 cay.http.* 换成同步的 java.ajax/request")
        }
        return Self.foundationValue(value)
    }

    /// 后台求值：脚本可同步写法，也可 async/await（await cay.http.*、
    /// await fetch）。超时只让调用方先返回（底层 JS 若死循环仍挂在
    /// 后台线程，调用方应毒化对应 runtime），不假装已取消 JS。
    func evaluateAsync(
        _ script: String,
        bindings: [String: Any] = [:],
        resetOperationTemp: Bool = true,
        timeoutSeconds: Double = 30
    ) async throws -> Any? {
        // bindings 是 [String: Any] 非 Sendable，跨队列传递靠下方
        // 盒子在锁内消费；调用方在 await 期间不得改 bindings。
        let box = EvaluateBox(script: script, bindings: bindings,
                              resetOperationTemp: resetOperationTemp)
        return try await withCheckedThrowingContinuation { continuation in
            let gate = ContinuationGate(continuation)
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    let value = try evaluateAllowingPromise(
                        box.script, bindings: box.bindings,
                        resetOperationTemp: box.resetOperationTemp,
                        promiseTimeoutSeconds: timeoutSeconds)
                    gate.resume(returning: value)
                } catch {
                    gate.resume(throwing: error)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + max(1, timeoutSeconds) + 5
            ) {
                gate.resume(throwing: ScriptError(
                    message: "同步脚本求值超时（\(Int(timeoutSeconds)) 秒），底层 JS 可能已挂死"))
            }
        }
    }

    /// 载入 jsLib 一类库脚本（顶层 function/var 落全局，后续求值
    /// 可见）。失败抛错由调用方决定是否降级（规则源 prepare 只记
    /// 诊断、不挡 WK 主链路）。
    func loadLibrary(_ script: String) throws {
        lock.lock()
        defer { lock.unlock() }
        lastException = nil
        _ = context.evaluateScript(script)
        if let error = lastException {
            lastException = nil
            throw ScriptError(message: "jsLib 载入失败：\(error)")
        }
        libraryLoaded = true
    }

    /// 清 java.put 临时变量（操作结束/dispose 时调）。
    func resetOperationState() {
        lock.lock()
        defer { lock.unlock() }
        resetTempLocked()
    }

    // MARK: - 求值内部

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

    /// continuation 只恢复一次（求值完成与超时竞速）。
    private final class ContinuationGate {
        private var continuation: CheckedContinuation<Any?, Error>?
        private let gateLock = NSLock()
        init(_ continuation: CheckedContinuation<Any?, Error>) {
            self.continuation = continuation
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

    private func evaluateAllowingPromise(
        _ script: String,
        bindings: [String: Any],
        resetOperationTemp: Bool,
        promiseTimeoutSeconds: Double
    ) throws -> Any? {
        lock.lock()
        defer { lock.unlock() }
        if resetOperationTemp { resetTempLocked() }
        let value = try evaluateWrappedLocked(script, bindings: bindings)
        guard Self.isThenable(value) else {
            return Self.foundationValue(value)
        }
        return try awaitPromiseLocked(value, timeoutSeconds: promiseTimeoutSeconds)
    }

    /// 等 Promise 落定：then 回调是微任务，每轮空求值排空微任务
    /// 队列；cay.http/fetch 底层同步请求、Promise 已 resolved，
    /// 一般首轮即落定。永不落定的 Promise（无 setTimeout 可等）
    /// 到超时抛错，不无限等。
    private func awaitPromiseLocked(
        _ promise: JSValue, timeoutSeconds: Double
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
        while semaphore.wait(timeout: .now() + 0.05) == .timedOut {
            if Date() >= deadline {
                throw ScriptError(message: "同步脚本 Promise 超时未落定（\(Int(timeoutSeconds)) 秒）")
            }
            lastException = nil
            _ = context.evaluateScript("void 0")
            if let error = lastException {
                lastException = nil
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
    /// 在本次求值里，跨求值共享走 loadLibrary 或 java.put/source 变量。
    private func evaluateWrappedLocked(
        _ script: String, bindings: [String: Any]
    ) throws -> JSValue {
        for (key, value) in bindings {
            context.setObject(value, forKeyedSubscript: key as NSString)
        }
        if bindings["baseUrl"] == nil {
            context.setObject(sourceURL, forKeyedSubscript: "baseUrl" as NSString)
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
        lastException = nil
        guard let value = context.evaluateScript(wrapped) else {
            throw ScriptError(message: lastException ?? "同步脚本求值失败")
        }
        if let error = lastException {
            lastException = nil
            throw ScriptError(message: error)
        }
        return value
    }

    private func resetTempLocked() {
        lastException = nil
        _ = context.evaluateScript(
            "if (typeof __phResetTemp === 'function') __phResetTemp();")
        lastException = nil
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

    // MARK: - 原生分发（JS shim 的 __phSyncCall 落点）

    private func installNativeCall() {
        let call: @convention(block) (String, JSValue) -> JSValue = { [weak self] name, argsValue in
            guard let self else {
                return JSValue(undefinedIn: argsValue.context)
            }
            let rawArgs = argsValue.toArray() ?? []
            let args = rawArgs.map { SyncScriptHost.normalize($0) ?? NSNull() }
            let result = self.handleSync(name: name, args: args)
            if let result {
                return JSValue(object: result, in: self.context)
                    ?? JSValue(undefinedIn: self.context)
            }
            return JSValue(undefinedIn: self.context)
        }
        context.setObject(call, forKeyedSubscript: "__phSyncCall" as NSString)
    }

    /// 同步分发：与 WK 桥同名同口径（crypto/encoding 复用
    /// OfflineScriptCrypto，算法与参数校验只有一份实现）；失败返回
    /// ["__error": …]，JS shim 同步 throw，脚本 try/catch 可接。
    private func handleSync(name: String, args: [Any]) -> Any? {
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
        case "startBrowser", "startBrowserWithShouldOverrideUrlLoading":
            return ["__error": "同步宿主不支持 startBrowser（需 UI 登录浏览器），请走 WK 路径的 await java.startBrowser"]
        default:
            return ["__error": "同步宿主未实现：\(name)"]
        }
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

    /// 与 WK shim 的唯一差异：全部同步返回（__phSyncCall 直接拿值，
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
        startBrowser: function (u, t) { return call('startBrowser', String(u), String(t || '')); }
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
      root.cache = {
        put: function (k, v) { return call('cache.set', String(k), v == null ? null : v); },
        get: function (k) { return call('cache.get', String(k)); },
        remove: function (k) { return call('cache.remove', String(k)); }
      };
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
        getKey: function () { return call('getsourceurl'); }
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
