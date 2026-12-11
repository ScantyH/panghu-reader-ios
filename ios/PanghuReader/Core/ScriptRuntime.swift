import Foundation
import JavaScriptCore
import CryptoKit

/// 五期 CSS-3 脚本运行时：系统 JavaScriptCore，不引入 QuickJS
/// （避免第三方构建风险）。只服务 CSS 的 :js()/js()/@js{} 与
/// 其它需要跑一小段用户脚本的场景，不是通用插件系统。
///
/// 沙箱口径：
/// - 每次 evaluate 新建独立 JSVirtualMachine + JSContext，跑完即弃，
///   脚本之间不共享全局变量（@js 定义的助手靠调用方把脚本拼成
///   前置代码同上下文求值，见 ReaderCSSSheet）。
/// - 无文件、剪贴板、书架、Keychain 等宿主能力；宿主只注入：
///   ctx（数据面，同时把 ctx 的合法标识符键摊成全局变量）、
///   regex(pattern, text)、java.encodeURI/base64/base64Decode/md5/log、
///   console.log、cay.store.get/set（副本语义，见下），以及
///   allowHTTP 时的 cay.http.get/post（同步请求）。
/// - cay.store：入参 store 与进程内共享 store 合并后以副本喂给脚本，
///   脚本 set 的结果在成功返回后写回共享 store，下一次 evaluate
///   能读到；脚本拿到的是副本，改不了宿主对象本身。
/// - 超时：后台队列求值 + 信号量等待，超时抛错让调用方回退底座。
///   注意 JavaScriptCore 没有强杀 API，超时后那条后台线程可能继续
///   跑（死循环会一直占一个核）——这是已知风险，靠脚本大小上限
///   256KB 与调用方缓存失败结果把影响压到一次；不要拿它跑不可信
///   的大脚本。
/// - 脚本形态约定（三选一）：表达式（`ctx.count > 10 ? '#f00' : '#00f'`）、
///   含 return 的函数体（`var x = ctx.count; return x * 2`）、
///   函数定义（`function f(ctx) { return ... }` 或 `(ctx) => ...`，
///   定义后以 ctx 为参调用）。返回值转 JSON 兼容值
///   （String/Double/Bool/[Any]/[String: Any]/nil）。
enum ScriptRuntime {
    enum ScriptError: LocalizedError {
        case tooLarge(Int)
        case timeout(TimeInterval)
        case javaScript(String)
        case http(String)

        var errorDescription: String? {
            switch self {
            case .tooLarge(let size):
                return "脚本过大（\(size) 字节，上限 256KB）"
            case .timeout(let seconds):
                return "脚本超时（\(seconds) 秒）"
            case .javaScript(let message):
                return "脚本错误：\(message)"
            case .http(let message):
                return "脚本联网失败：\(message)"
            }
        }
    }

    /// 脚本大小上限 256KB（UTF-8 字节）。
    static let maxScriptBytes = 256 * 1024
    /// cay.http 单次响应上限 1MB。
    static let maxHTTPBytes = 1024 * 1024

    private static let storeLock = NSLock()
    private static var sharedStore: [String: Any] = [:]

    static func evaluate(script: String, ctx: [String: Any],
                         timeout: TimeInterval = 5,
                         allowHTTP: Bool = false,
                         store: [String: Any] = [:]) throws -> Any? {
        let byteCount = script.utf8.count
        guard byteCount <= maxScriptBytes else {
            throw ScriptError.tooLarge(byteCount)
        }
        // 结果盒：后台线程写、信号量后本线程读，信号量提供 happens-before。
        final class Box { var result: Result<Any?, Error>? }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.result = Result {
                try run(script: script, ctx: ctx, timeout: timeout,
                        allowHTTP: allowHTTP, store: store)
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + max(0.05, timeout)) == .timedOut {
            // 线程无法强杀（见类型注释），抛错回退；盒子随闭包存活。
            throw ScriptError.timeout(timeout)
        }
        return try box.result!.get()
    }

    // MARK: - 求值（后台线程）

    private static func run(script: String, ctx: [String: Any],
                            timeout: TimeInterval, allowHTTP: Bool,
                            store: [String: Any]) throws -> Any? {
        guard let vm = JSVirtualMachine(),
              let context = JSContext(virtualMachine: vm) else {
            throw ScriptError.javaScript("JavaScriptCore 初始化失败")
        }
        var capturedException: String?
        context.exceptionHandler = { _, exception in
            capturedException = exception?.toString() ?? "未知脚本错误"
        }

        let ctxObject = sanitize(ctx) as? [String: Any] ?? [:]
        context.setObject(ctxObject, forKeyedSubscript: "ctx" as NSString)
        // ctx 键摊成全局（text/count/index/...），与 CSS 数据面同名；
        // 只摊合法标识符且不与宿主注入名冲突的键。
        let reserved: Set<String> = ["ctx", "regex", "java", "cay", "console"]
        for (key, value) in ctxObject
        where isIdentifier(key) && !reserved.contains(key) {
            context.setObject(value, forKeyedSubscript: key as NSString)
        }

        // regex(pattern, text)：pattern 可为 /正则/flags 字面量或裸正则串。
        let regexBlock: @convention(block) (String, String) -> Bool = { pattern, text in
            ReaderCSSSheet.regexMatches(patternLiteral: pattern, text: text)
        }
        context.setObject(regexBlock, forKeyedSubscript: "regex" as NSString)

        // java.*：孤岛书源脚本习惯的工具面子集。
        let java = JSValue(newObjectIn: context)!
        let encodeURIBlock: @convention(block) (String) -> String = { value in
            // encodeURI 保留 ;/?:@&=+$,#-_.!~*'() 与字母数字。
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: ";/?:@&=+$,#-_.!~*'()")
            return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        }
        java.setValue(encodeURIBlock, forProperty: "encodeURI")
        let base64Block: @convention(block) (String) -> String = { value in
            Data(value.utf8).base64EncodedString()
        }
        java.setValue(base64Block, forProperty: "base64")
        let base64DecodeBlock: @convention(block) (String) -> String = { value in
            guard let data = Data(base64Encoded: value) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        }
        java.setValue(base64DecodeBlock, forProperty: "base64Decode")
        let md5Block: @convention(block) (String) -> String = { value in
            Insecure.MD5.hash(data: Data(value.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        java.setValue(md5Block, forProperty: "md5")
        let logBlock: @convention(block) (String) -> Void = { value in
            NSLog("[ScriptRuntime] %@", value)
        }
        java.setValue(logBlock, forProperty: "log")
        context.setObject(java, forKeyedSubscript: "java" as NSString)

        let console = JSValue(newObjectIn: context)!
        console.setValue(logBlock, forProperty: "log")
        context.setObject(console, forKeyedSubscript: "console" as NSString)

        // cay.store：副本进、成功后写回共享 store。
        storeLock.lock()
        var backing = sharedStore
        storeLock.unlock()
        for (key, value) in store { backing[key] = value }
        let storeBox = StoreBox(values: backing)
        let cay = JSValue(newObjectIn: context)!
        let storeObject = JSValue(newObjectIn: context)!
        let getBlock: @convention(block) (String) -> Any? = { key in
            storeBox.values[key]
        }
        storeObject.setValue(getBlock, forProperty: "get")
        let setBlock: @convention(block) (String, Any?) -> Void = { key, value in
            if let value, !(value is NSNull) {
                storeBox.values[key] = sanitize(value)
            } else {
                storeBox.values.removeValue(forKey: key)
            }
        }
        storeObject.setValue(setBlock, forProperty: "set")
        cay.setValue(storeObject, forProperty: "store")

        if allowHTTP {
            let http = JSValue(newObjectIn: context)!
            let getHTTPBlock: @convention(block) (String, NSDictionary?) -> Any? = { url, headers in
                httpRequest(method: "GET", urlString: url, body: nil,
                            headers: headers, timeout: timeout, context: context)
            }
            http.setValue(getHTTPBlock, forProperty: "get")
            let postHTTPBlock: @convention(block) (String, String?, NSDictionary?) -> Any? = { url, body, headers in
                httpRequest(method: "POST", urlString: url, body: body,
                            headers: headers, timeout: timeout, context: context)
            }
            http.setValue(postHTTPBlock, forProperty: "post")
            cay.setValue(http, forProperty: "http")
        }
        context.setObject(cay, forKeyedSubscript: "cay" as NSString)

        let wrapped = wrap(script)
        // 先落到全局变量再 typeof 判函数（JSValue 无 isFunction）。
        guard let typeValue = context.evaluateScript(
            "var __panghuResult = " + wrapped + "; typeof __panghuResult") else {
            throw ScriptError.javaScript(capturedException ?? "脚本无返回值")
        }
        if let capturedException {
            throw ScriptError.javaScript(capturedException)
        }
        guard var result = context.objectForKeyedSubscript("__panghuResult") else {
            throw ScriptError.javaScript(capturedException ?? "脚本无返回值")
        }
        if typeValue.toString() == "function" {
            // 表达式求值出函数（如脚本就是个函数表达式）：以 ctx 调用。
            guard let called = result.call(withArguments: [ctxObject]) else {
                throw ScriptError.javaScript(capturedException ?? "函数调用失败")
            }
            if let capturedException {
                throw ScriptError.javaScript(capturedException)
            }
            result = called
        }
        let converted = jsonValue(result)
        // 成功才写回 store；失败/超时不落半成品状态。
        storeLock.lock()
        sharedStore = storeBox.values
        storeLock.unlock()
        return converted
    }

    private final class StoreBox {
        var values: [String: Any]
        init(values: [String: Any]) { self.values = values }
    }

    /// cay.http 同步请求：本函数已在后台线程，信号量等 URLSession 回调。
    /// 仅 http/https、响应 ≤1MB；失败置 JS 异常并返回 nil。
    private static func httpRequest(method: String, urlString: String,
                                    body: String?, headers: NSDictionary?,
                                    timeout: TimeInterval,
                                    context: JSContext) -> Any? {
        func fail(_ message: String) -> Any? {
            context.exception = JSValue(newErrorFromMessage: message, in: context)
            return nil
        }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return fail("cay.http 只允许 http/https 地址")
        }
        var request = URLRequest(url: url, timeoutInterval: max(1, timeout))
        request.httpMethod = method
        if let body { request.httpBody = Data(body.utf8) }
        if let headers {
            for (key, value) in headers {
                if let key = key as? String, let value = value as? String {
                    request.setValue(value, forHTTPHeaderField: key)
                }
            }
        }
        final class Box { var data: Data?; var error: Error?; var status = 0 }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            box.data = data
            box.error = error
            box.status = (response as? HTTPURLResponse)?.statusCode ?? 0
            semaphore.signal()
        }.resume()
        if semaphore.wait(timeout: .now() + max(1, timeout)) == .timedOut {
            return fail("cay.http 请求超时")
        }
        if let error = box.error {
            return fail("cay.http 请求失败：\(error.localizedDescription)")
        }
        guard (200..<300).contains(box.status) else {
            return fail("cay.http 状态码 \(box.status)")
        }
        guard let data = box.data, data.count <= maxHTTPBytes else {
            return fail("cay.http 响应超过 1MB")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - 脚本形态包装

    /// 表达式 / 函数体（含 return）/ 函数定义 三形态归一。
    /// 判定是启发式的：顶层 return 或以声明语句开头 → 函数体；
    /// 单个 function 声明 → 定义后调用；箭头/函数表达式 → 包一层调用；
    /// 其余按表达式求值（求值出函数时 run() 里再以 ctx 调用）。
    private static func wrap(_ script: String) -> String {
        var trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix(";") {
            trimmed = String(trimmed.dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.isEmpty { return "undefined" }
        // function name(...) { ... } 单声明：定义后以 ctx 调用。
        if let name = functionDeclarationName(trimmed),
           trimmed.hasSuffix("}") {
            return "(function() {\n" + trimmed + "\nreturn " + name + "(ctx);\n})()"
        }
        // (ctx) => ... / ctx => ... / function(ctx) {...} 表达式。
        if trimmed.hasPrefix("(") && trimmed.contains("=>")
            || trimmed.hasPrefix("function(") || trimmed.hasPrefix("function (") {
            return "(" + trimmed + ")(ctx)"
        }
        if hasTopLevelReturn(trimmed)
            || ["var ", "let ", "const ", "if ", "if(", "for ", "for(",
                "while ", "while(", "switch ", "try ", "try{"]
                .contains(where: { trimmed.hasPrefix($0) }) {
            return "(function(ctx) {\n" + trimmed + "\n})(ctx)"
        }
        return "(" + trimmed + ")"
    }

    private static func functionDeclarationName(_ script: String) -> String? {
        guard script.hasPrefix("function ") || script.hasPrefix("function\t")
        else { return nil }
        let rest = script.dropFirst("function".count)
            .trimmingCharacters(in: .whitespaces)
        let name = rest.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" })
        guard !name.isEmpty, rest.dropFirst(name.count)
            .trimmingCharacters(in: .whitespaces).hasPrefix("(") else { return nil }
        return String(name)
    }

    /// 顶层（花括号深度 0、字符串外）是否出现 return 语句。
    static func hasTopLevelReturn(_ script: String) -> Bool {
        var depth = 0
        var inString: Character?
        var previous: Character?
        var i = script.startIndex
        while i < script.endIndex {
            let c = script[i]
            if let quote = inString {
                if c == quote && previous != "\\" { inString = nil }
            } else if c == "\"" || c == "'" || c == "`" {
                inString = c
            } else if c == "{" {
                depth += 1
            } else if c == "}" {
                depth -= 1
            } else if depth == 0 && script[i...].hasPrefix("return")
                        && (previous == nil || previous!.isWhitespace
                            || previous == ";" || previous == "{") {
                let after = script.index(i, offsetBy: 6, limitedBy: script.endIndex)
                if let after, after == script.endIndex
                    || script[after].isWhitespace || script[after] == "("
                    || script[after] == ";" {
                    return true
                }
            }
            previous = c
            i = script.index(after: i)
        }
        return false
    }

    private static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" || first == "$"
        else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
    }

    /// 只留 JSON 兼容值进 JS；其它对象转字符串，避免宿主对象泄漏进沙箱。
    private static func sanitize(_ value: Any) -> Any {
        switch value {
        case is NSNull, is String, is Bool:
            return value
        case let number as NSNumber:
            return number
        case let dict as [String: Any]:
            return dict.mapValues { sanitize($0) }
        case let array as [Any]:
            return array.map { sanitize($0) }
        case let dict as NSDictionary:
            var result: [String: Any] = [:]
            for (key, item) in dict {
                if let key = key as? String { result[key] = sanitize(item) }
            }
            return result
        case let array as NSArray:
            return array.map { sanitize($0) }
        default:
            return String(describing: value)
        }
    }

    /// JSValue → JSON 兼容 Swift 值；undefined/null → nil。
    private static func jsonValue(_ value: JSValue) -> Any? {
        if value.isUndefined || value.isNull { return nil }
        if value.isBoolean { return value.toBool() }
        if value.isNumber { return value.toDouble() }
        if value.isString { return value.toString() }
        if value.isArray {
            return (value.toArray() ?? []).map { item -> Any in
                sanitize(item)
            }
        }
        if value.isObject {
            guard let dict = value.toDictionary() else { return nil }
            var result: [String: Any] = [:]
            for (key, item) in dict {
                if let key = key as? String { result[key] = sanitize(item) }
            }
            return result
        }
        return value.toString()
    }
}
