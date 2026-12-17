import Foundation
import JavaScriptCore
import CommonCrypto

/// Cay 的 JavaScript 宿主（JavaScriptCore）。
///
/// 与项目现有 `ScriptRuntime`（无 async、同步 HTTP 只给 CSS 用）不同，书源脚本是
/// `async function fn(ctx) { const r = await cay.http.get(...); ... }` 形态。
/// 这里的做法：所有宿主 API（cay.http.* / crypto / store / cookie / encoding / html / rule）
/// 都以**同步阻塞**方式在后台 JS 线程上取到真实结果返回（在 JS 里 `await` 一个非 Promise
/// 值是合法的，立即得到该值），所以 `async function` 能跑通；调用结果若仍是 Promise，
/// 通过 `then/catch` 挂回调查看并在微任务排空后取回。
///
/// 每次调用新建独立 JSContext（不跨调用共享 JS 堆，与孤岛「JS 全局不跨组共享」一致）；
/// 登录、选项、Cookie、持久 store 由调用方注入。
final class CayJSRuntime {

    private let http: CayHTTPClient
    private let baseUrl: String
    private let sourceInfo: CayJSON
    private var login: CayJSON
    private var options: CayJSON
    /// 持久 store（按书源 ID 存 UserDefaults，由 CaySourceEngine 注入读写）。
    private var store: [String: String]
    private var javaVars: [String: String] = [:]
    private let queue = DispatchQueue(label: "cay.js.runtime", qos: .userInitiated)

    init(baseUrl: String,
         sourceInfo: CayJSON,
         login: CayJSON = .object([:]),
         options: CayJSON = .object([:]),
         store: [String: String],
         http: CayHTTPClient) {
        self.baseUrl = baseUrl
        self.sourceInfo = sourceInfo
        self.login = login
        self.options = options
        self.store = store
        self.http = http
    }

    func updateContext(login: CayJSON, options: CayJSON, store: [String: String]) {
        self.login = login
        self.options = options
        self.store = store
    }

    var currentStore: [String: String] { store }

    // MARK: - 同步规则 JS（@js: / Rule.js）

    /// 在 `Function(value, ctx, cay)` 里执行一段规则 JS。
    func evaluateRuleJS(_ source: String, value: CayJSON, ctx: CayJSON) -> CayJSON {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmed.contains("return") ? trimmed : "return (\(trimmed));"
        let script = "(function(value, ctx, cay) { \(body) })"
        let result = runOnQueue(timeout: 10) { context in
            self.installHost(in: context)
            guard let fn = context.evaluateScript(script) else { return "null" }
            let valueArg = self.jsValue(value, in: context)
            let ctxArg = self.jsValue(ctx, in: context)
            let cayArg = context.objectForKeyedSubscript("cay")
            let returned = fn.call(withArguments: [valueArg, ctxArg, cayArg as Any])
            return self.jsonString(returned, in: context)
        }
        return (try? CayJSON.parse(result)) ?? .null
    }

    // MARK: - 书源脚本函数（call / parse）

    /// 调用书源 `script` 里定义的函数（单参 ctx）。
    func callFunction(script: String, name: String, ctx: CayJSON, timeout: Double) throws -> CayJSON {
        try callFunction(script: script, name: name, arguments: [ctx], timeout: timeout)
    }

    /// 调用书源 `script` 里定义的函数。`parse` 是 `fn(response, ctx)` 两参，
    /// `call` 是 `fn(ctx)` 一参，所以参数列表由调用方给。
    func callFunction(script: String, name: String, arguments: [CayJSON], timeout: Double) throws -> CayJSON {
        let result = try runOnQueueThrowing(timeout: timeout) { context in
            self.installHost(in: context)
            context.evaluateScript(self.preludeJS)
            if !script.isEmpty {
                context.evaluateScript(script)
            }
            if let exception = context.exception {
                throw CaySourceError.script(exception.toString() ?? "脚本加载失败")
            }
            guard let fn = context.objectForKeyedSubscript(name),
                  !fn.isUndefined, fn.isObject else {
                throw CaySourceError.script("脚本函数不存在：\(name)")
            }
            let args: [Any] = arguments.map { self.jsValue($0, in: context) }
            let returned = fn.call(withArguments: args)
            if let exception = context.exception {
                throw CaySourceError.script(exception.toString() ?? "脚本执行失败")
            }
            guard let returned else { return "null" }
            let resolved = try self.resolvePromise(returned, context: context)
            if let exception = context.exception {
                throw CaySourceError.script(exception.toString() ?? "脚本执行失败")
            }
            return self.jsonString(resolved, in: context)
        }
        let json = (result as? String) ?? "null"
        do { return try CayJSON.parse(json) } catch {
            // 字符串返回值也可能是合法结果（不是 JSON）
            return .string(json)
        }
    }

    /// 把 CayJSON 转成真正的 JS 对象（经 JSON.parse，避免 Swift Optional 桥接问题）。
    private func jsValue(_ value: CayJSON, in context: JSContext) -> JSValue {
        let script = "JSON.parse(\(CayJSON.escape(value.serialized())))"
        if let result = context.evaluateScript(script) { return result }
        return context.evaluateScript("null")!
    }

    private func resolvePromise(_ value: JSValue, context: JSContext) throws -> JSValue? {
        guard value.isObject, value.hasProperty("then"),
              let thenValue = value.forProperty("then"), thenValue.isObject else {
            return value
        }
        var settled: JSValue?
        var failure: JSValue?
        let thenBlock: @convention(block) (JSValue?) -> Void = { v in settled = v }
        let catchBlock: @convention(block) (JSValue?) -> Void = { e in failure = e }
        guard let thenArg = JSValue(object: unsafeBitCast(thenBlock, to: AnyObject.self), in: context),
              let catchArg = JSValue(object: unsafeBitCast(catchBlock, to: AnyObject.self), in: context) else {
            return value
        }
        value.invokeMethod("then", withArguments: [thenArg, catchArg])
        for _ in 0..<30 where settled == nil && failure == nil {
            _ = context.evaluateScript("void 0")
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        if let failure {
            throw CaySourceError.script(failure.toString() ?? "Promise 拒绝")
        }
        return settled
    }

    // MARK: - 线程与超时

    private func runOnQueue(timeout: Double,
                            _ body: @escaping (JSContext) -> String) -> String {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box { var value = "null" }
        let box = Box()
        queue.async {
            defer { semaphore.signal() }
            guard let context = JSContext() else { return }
            context.exceptionHandler = { _, _ in }
            box.value = body(context)
        }
        if semaphore.wait(timeout: .now() + max(0.5, timeout)) == .timedOut { return "null" }
        return box.value
    }

    private func runOnQueueThrowing(timeout: Double,
                                    _ body: @escaping (JSContext) throws -> String) throws -> String {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box { var result: Result<String, Error> = .success("null") }
        let box = Box()
        queue.async {
            defer { semaphore.signal() }
            box.result = Result { () -> String in
                guard let context = JSContext() else {
                    throw CaySourceError.script("JavaScriptCore 初始化失败")
                }
                var captured: String?
                context.exceptionHandler = { _, exception in
                    captured = exception?.toString() ?? "未知脚本错误"
                }
                let output = try body(context)
                if let captured, !captured.isEmpty {
                    throw CaySourceError.script(captured)
                }
                return output
            }
        }
        if semaphore.wait(timeout: .now() + max(0.5, timeout)) == .timedOut {
            throw CaySourceError.timeout
        }
        return try box.result.get()
    }

    private func jsonString(_ value: JSValue?, in context: JSContext) -> String {
        guard let value, !value.isUndefined else { return "null" }
        let stringify = context.evaluateScript("(function(v){ try { return JSON.stringify(v); } catch (e) { return null; } })")
        if let text = stringify?.call(withArguments: [value])?.toString(), text != "undefined" {
            return text
        }
        return "null"
    }

    // MARK: - 宿主注入

    private func installHost(in context: JSContext) {
        context.exceptionHandler = { _, exception in
            NSLog("CayJS exception: \(exception?.toString() ?? "")")
        }
        let block: @convention(block) (String, String) -> String = { [weak self] name, argsJSON in
            guard let self else { return "null" }
            return self.handleHost(name: name, argsJSON: argsJSON)
        }
        let bridged = unsafeBitCast(block, to: AnyObject.self)
        context.setObject(bridged, forKeyedSubscript: "__cayHostNative" as NSString)
    }

    /// 处理 JS 宿主调用：argsJSON 是参数数组的 JSON 文本；返回结果为 JSON 文本。
    private func handleHost(name: String, argsJSON: String) -> String {
        let args = (try? CayJSON.parse(argsJSON))?.arrayValue ?? []
        switch name {
        case "log", "toast":
            return "null"
        case "http.request":
            return handleHTTP(args.first ?? .object([:]))
        case "store.get":
            return encodeJSON(.string(store[stringArg(args, 0)] ?? ""))
        case "store.set":
            store[stringArg(args, 0)] = args.count > 1 ? (args[1].stringValue ?? args[1].serialized()) : ""
            return "null"
        case "store.remove":
            store.removeValue(forKey: stringArg(args, 0))
            return "null"
        case "cookie.get":
            return encodeJSON(.string(cookieHeader(for: stringArg(args, 0))))
        case "cookie.set":
            setCookie(url: stringArg(args, 0), cookie: stringArg(args, 1))
            return "null"
        case "cookie.remove":
            removeCookies(for: stringArg(args, 0))
            return "null"
        case "encoding.base64Encode":
            return encodeJSON(.string(Data(stringArg(args, 0).utf8).base64EncodedString()))
        case "encoding.base64Decode":
            let data = Data(base64Encoded: stringArg(args, 0), options: [.ignoreUnknownCharacters]) ?? Data()
            return encodeJSON(.string(String(data: data, encoding: .utf8) ?? ""))
        case "encoding.hexEncode":
            return encodeJSON(.string(Data(stringArg(args, 0).utf8).map { String(format: "%02x", $0) }.joined()))
        case "encoding.hexDecode":
            return encodeJSON(.string(CayCrypto.hexToData(stringArg(args, 0)).flatMap { String(data: $0, encoding: .utf8) } ?? ""))
        case "crypto.digest":
            return encodeJSON(.string(CayCrypto.digest(algorithm: stringArg(args, 0), text: stringArg(args, 1))))
        case "crypto.hmac":
            return encodeJSON(.string(CayCrypto.hmac(algorithm: stringArg(args, 0),
                                                     key: stringArg(args, 1), text: stringArg(args, 2))))
        case "crypto.aes":
            return CayCrypto.aes(operation: stringArg(args, 0), options: args.count > 1 ? args[1] : .object([:]))
        case "crypto.tripleDES":
            return CayCrypto.tripleDES(operation: stringArg(args, 0), options: args.count > 1 ? args[1] : .object([:]))
        case "html.select":
            let html = stringArg(args, 0)
            let selector = stringArg(args, 1)
            let attr = args.count > 2 ? stringArg(args, 2) : "text"
            let root = CayHTML.parse(html).root
            let nodes = CayHTML.select(selector, in: root)
            let values = nodes.map { CayJSON.string(CayHTML.value(of: $0, mode: attr, baseUrl: baseUrl)) }
            return encodeJSON(values.count == 1 ? values[0] : .array(values))
        case "rule.eval":
            let input = args.first ?? .null
            let rule = CayRule(rule: args.count > 1 ? (args[1].stringValue ?? "") : "")
            let value = (try? CayRuleEvaluator.evaluate(rule, input: input, baseUrl: baseUrl,
                                                       ctx: .object([:]), js: nil)) ?? .null
            return encodeJSON(value)
        case "source.info":
            return encodeJSON(sourceInfo)
        case "source.login":
            return encodeJSON(login)
        case "source.options":
            return encodeJSON(options)
        case "java.put":
            javaVars[stringArg(args, 0)] = args.count > 1 ? (args[1].stringValue ?? args[1].serialized()) : ""
            return "null"
        case "java.get":
            return encodeJSON(.string(javaVars[stringArg(args, 0)] ?? ""))
        default:
            return encodeJSON(.object(["__error": .string("未实现的宿主 API：\(name)")]))
        }
    }

    private func handleHTTP(_ raw: CayJSON) -> String {
        let opts: CayJSON
        if case .string(let url) = raw {
            opts = .object(["url": .string(url)])
        } else {
            opts = raw
        }
        let url = opts["url"]?.stringValue ?? ""
        let method = (opts["method"]?.stringValue ?? "GET").uppercased()
        var headers: [String: String] = [:]
        if case .object(let map) = opts["headers"] {
            for (key, value) in map { headers[key] = value.stringValue ?? "" }
        }
        let body = opts["body"].flatMap { $0.isNull ? nil : ($0.stringValue ?? $0.serialized()) }
        let timeout = opts["timeout"]?.doubleValue
        let charset = opts["charset"]?.stringValue ?? ""
        do {
            let request = try CayHTTPClient.buildRequest(url: url, method: method, headers: headers,
                                                          body: body, timeout: timeout)
            let response = try http.requestSync(request, charset: charset)
            var headerMap: [String: String] = [:]
            for (key, value) in response.headers { headerMap[key] = value }
            return encodeJSON(.object([
                "status": .number(Double(response.status)),
                "url": .string(response.url),
                "headers": .object(headerMap.mapValues { CayJSON.string($0) }),
                "body": .string(response.body),
            ]))
        } catch {
            return encodeJSON(.object(["__error": .string(error.localizedDescription)]))
        }
    }

    private func stringArg(_ args: [CayJSON], _ index: Int) -> String {
        guard args.indices.contains(index) else { return "" }
        return args[index].stringValue ?? args[index].serialized()
    }

    private func encodeJSON(_ value: CayJSON) -> String {
        value.serialized()
    }

    private func cookieHeader(for url: String) -> String {
        guard let parsed = URL(string: url) else { return "" }
        let cookies = HTTPCookieStorage.shared.cookies(for: parsed) ?? []
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private func setCookie(url: String, cookie: String) {
        guard let parsed = URL(string: url) else { return }
        let parts = cookie.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first else { return }
        let pair = first.split(separator: "=", maxSplits: 1).map(String.init)
        guard pair.count == 2 else { return }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: pair[0], .value: pair[1], .domain: parsed.host ?? "", .path: "/",
        ]
        for part in parts.dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            let key = kv.first?.lowercased() ?? ""
            let value = kv.count > 1 ? kv[1] : ""
            switch key {
            case "path": properties[.path] = value
            case "domain": properties[.domain] = value
            case "expires": break
            case "max-age": if let seconds = Int(value) {
                properties[.expires] = Date().addingTimeInterval(TimeInterval(seconds))
            }
            default: break
            }
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": cookie], for: parsed)
        if !cookies.isEmpty {
            for item in cookies { HTTPCookieStorage.shared.setCookie(item) }
            return
        }
        if let made = HTTPCookie(properties: properties) { HTTPCookieStorage.shared.setCookie(made) }
    }

    private func removeCookies(for url: String) {
        guard let parsed = URL(string: url) else { return }
        for cookie in HTTPCookieStorage.shared.cookies(for: parsed) ?? [] {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }

    // MARK: - JS 预置（cay 宿主对象）

    private let preludeJS = """
    var __cayHost = function(name) {
        var args = Array.prototype.slice.call(arguments, 1);
        var raw = __cayHostNative(name, JSON.stringify(args));
        var value = raw === undefined ? null : JSON.parse(raw);
        if (value && typeof value === 'object' && value.__error) {
            throw new Error(String(value.__error));
        }
        return value;
    };
    var cay = {
        http: {
            // 宿主是同步的；用 async 包一层返回 Promise，书源脚本里的 .then()/await 都能用。
            request: async function(opts) {
                if (typeof opts === 'string') opts = { url: opts };
                return __cayHost('http.request', opts);
            },
            get: async function(url, opts) {
                opts = opts || {};
                opts.url = url; opts.method = 'GET';
                return __cayHost('http.request', opts);
            },
            post: async function(url, body, opts) {
                opts = opts || {};
                opts.url = url; opts.method = 'POST';
                opts.body = (body === undefined || body === null || typeof body === 'string') ? body : JSON.stringify(body);
                return __cayHost('http.request', opts);
            },
            json: async function(url, opts) {
                opts = opts || {};
                opts.url = url;
                var res = await __cayHost('http.request', opts);
                return JSON.parse(res.body);
            }
        },
        log: function() { __cayHost('log', Array.prototype.slice.call(arguments).join(' ')); },
        toast: function(message) { __cayHost('toast', String(message)); },
        store: {
            get: function(key) { return __cayHost('store.get', String(key)); },
            set: function(key, value) { __cayHost('store.set', String(key), value); },
            remove: function(key) { __cayHost('store.remove', String(key)); }
        },
        cookies: {
            get: function(url) { return __cayHost('cookie.get', String(url)); },
            set: function(url, cookie) { __cayHost('cookie.set', String(url), String(cookie)); },
            remove: function(url) { __cayHost('cookie.remove', String(url)); }
        },
        encoding: {
            base64Encode: function(text) { return __cayHost('encoding.base64Encode', String(text)); },
            base64Decode: function(text) { return __cayHost('encoding.base64Decode', String(text)); },
            hexEncode: function(text) { return __cayHost('encoding.hexEncode', String(text)); },
            hexDecode: function(text) { return __cayHost('encoding.hexDecode', String(text)); },
            urlEncode: function(text) { return encodeURIComponent(String(text)); }
        },
        crypto: {
            md5: function(text) { return __cayHost('crypto.digest', 'md5', String(text)); },
            sha1: function(text) { return __cayHost('crypto.digest', 'sha1', String(text)); },
            sha256: function(text) { return __cayHost('crypto.digest', 'sha256', String(text)); },
            hmac: function(algorithm, key, text) { return __cayHost('crypto.hmac', algorithm, String(key), String(text)); },
            aesEncrypt: function(opts) { return __cayHost('crypto.aes', 'encrypt', opts); },
            aesDecrypt: function(opts) { return __cayHost('crypto.aes', 'decrypt', opts); },
            tripleDesEncrypt: function(opts) { return __cayHost('crypto.tripleDES', 'encrypt', opts); },
            tripleDesDecrypt: function(opts) { return __cayHost('crypto.tripleDES', 'decrypt', opts); }
        },
        html: {
            select: function(html, selector, attr) { return __cayHost('html.select', String(html), selector, attr || 'text'); }
        },
        rule: function(input, rule) { return __cayHost('rule.eval', input, rule); },
        get source() { return __cayHost('source.info'); },
        get login() { return __cayHost('source.login'); },
        get options() { return __cayHost('source.options'); }
    };
    globalThis.cay = cay;
    """
}
