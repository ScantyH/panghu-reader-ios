import Foundation

/// §14.4 Rule 求值：语法 → 逐条 replace → 多结果 join → js → prefix / suffix。
///
/// 支持：
/// - `$` / `$.a.b` / `@json:$.a`：JSONPath 子集
/// - `@css:选择器@取值方式`：CSS 选择 + 取值（text/ownText/html/outerHtml/textNodes/属性名）
/// - `@regex:正则`：有捕获组取第 1 组，否则整段匹配，可多次匹配
/// - `@js:表达式`：以 `Function(value, ctx, cay)` 求值
/// - `A || B`（非空回退）/ `A && B`（结果合并）
/// - 含 `{{…}}` 的字符串：模板渲染
/// - 其他字符串：原样字面量
enum CayRuleEvaluator {

    typealias JSEvaluator = (_ source: String, _ value: CayJSON, _ ctx: CayJSON) -> CayJSON

    static func evaluate(_ rule: CayRule,
                         input: CayJSON,
                         baseUrl: String,
                         ctx: CayJSON,
                         js: JSEvaluator?) throws -> CayJSON {
        var value = try evaluateExpression(rule.rule,
                                           input: input,
                                           baseUrl: baseUrl,
                                           ctx: ctx,
                                           js: js)
        // 1) 逐条 replace
        if !rule.replace.isEmpty {
            value = applyReplace(rule.replace, to: value)
        }
        // 2) 多结果 join
        if let join = rule.join, let items = value.arrayValue {
            let parts = items.map { $0.stringValue ?? $0.serialized() }
            value = .string(parts.joined(separator: join))
        }
        // 3) js（value 为已提取并完成 replace / join 后的值）
        if let code = rule.js, !code.isEmpty, let js {
            value = js(code, value, ctx)
        }
        // 4) prefix / suffix 仅附加到非空文字
        if let text = value.stringValue, !text.isEmpty {
            let prefix = rule.prefix ?? ""
            let suffix = rule.suffix ?? ""
            if !prefix.isEmpty || !suffix.isEmpty {
                value = .string(prefix + text + suffix)
            }
        }
        return value
    }

    /// 列表规则：不执行 Rule 对象的 replace / join / js 后处理（§14.4）。
    static func evaluateList(_ rule: CayRule,
                             input: CayJSON,
                             baseUrl: String,
                             ctx: CayJSON,
                             js: JSEvaluator?) throws -> [CayJSON] {
        let value = try evaluateExpression(rule.rule, input: input, baseUrl: baseUrl, ctx: ctx, js: js)
        switch value {
        case .null: return []
        case .array(let items): return items
        default: return [value]
        }
    }

    // MARK: - 表达式

    static func evaluateExpression(_ expression: String,
                                   input: CayJSON,
                                   baseUrl: String,
                                   ctx: CayJSON,
                                   js: JSEvaluator?) throws -> CayJSON {
        let text = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return input }
        // 顶层组合运算符（不是 JS 运算）
        if let parts = splitOperator(text, "||") {
            for part in parts {
                let value = try evaluateExpression(part, input: input, baseUrl: baseUrl, ctx: ctx, js: js)
                if !isEmptyValue(value) { return value }
            }
            return .null
        }
        if let parts = splitOperator(text, "&&") {
            var combined: [CayJSON] = []
            for part in parts {
                let value = try evaluateExpression(part, input: input, baseUrl: baseUrl, ctx: ctx, js: js)
                if let items = value.arrayValue { combined.append(contentsOf: items) }
                else if !value.isNull { combined.append(value) }
            }
            if combined.isEmpty { return .null }
            return combined.count == 1 ? combined[0] : .array(combined)
        }
        return try evaluateLeaf(text, input: input, baseUrl: baseUrl, ctx: ctx, js: js)
    }

    private static func evaluateLeaf(_ text: String,
                                     input: CayJSON,
                                     baseUrl: String,
                                     ctx: CayJSON,
                                     js: JSEvaluator?) throws -> CayJSON {
        if text.hasPrefix("$") || text.hasPrefix("@json:") {
            let path = text.hasPrefix("@json:") ? String(text.dropFirst(6)) : text
            let root = jsonRoot(input)
            let results = CayJSONPath.evaluate(path, in: root)
            return collapse(results)
        }
        if text.hasPrefix("@css:") {
            return cssRule(String(text.dropFirst(5)), input: input, baseUrl: baseUrl)
        }
        if text.hasPrefix("@regex:") {
            let pattern = String(text.dropFirst(7))
            return regexRule(pattern, input: input)
        }
        if text.hasPrefix("@js:") {
            guard let js else { throw CaySourceError.script("没有可用的脚本运行时") }
            return js(String(text.dropFirst(4)), input, ctx)
        }
        if text.contains("{{") {
            let rendered = try CayTemplate.render(text, node: input, ctx: ctx, baseUrl: baseUrl, js: js)
            return .string(rendered)
        }
        return .string(text)
    }

    private static func jsonRoot(_ input: CayJSON) -> CayJSON {
        if case .string(let text) = input {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                if let parsed = try? CayJSON.parse(trimmed) { return parsed }
            }
        }
        return input
    }

    private static func collapse(_ results: [CayJSON]) -> CayJSON {
        if results.isEmpty { return .null }
        if results.count == 1 { return results[0] }
        return .array(results)
    }

    private static func cssRule(_ body: String, input: CayJSON, baseUrl: String) -> CayJSON {
        guard let at = body.lastIndex(of: "@") else {
            let html = input.stringValue ?? ""
            let root = CayHTML.parse(html).root
            let nodes = CayHTML.select(body, in: root)
            return collapse(nodes.map { .string(CayHTML.text(of: $0).trimmingCharacters(in: .whitespacesAndNewlines)) }
                .filter { !($0.stringValue ?? "").isEmpty })
        }
        // 选择器里也可能含 @（属性选择器值），只有后缀像取值方式时才拆
        let suffix = String(body[body.index(after: at)...]).trimmingCharacters(in: .whitespaces)
        let known: Set<String> = ["text", "ownText", "html", "outerHtml", "textNodes"]
        let looksLikeAttr = suffix.range(of: "^[A-Za-z_:][-A-Za-z0-9_:.]*$", options: .regularExpression) != nil
        let selector: String
        let mode: String
        if known.contains(suffix) || looksLikeAttr {
            selector = String(body[..<at])
            mode = suffix
        } else {
            selector = body
            mode = "text"
        }
        let html = input.stringValue ?? ""
        let root = CayHTML.parse(html).root
        let nodes = CayHTML.select(selector, in: root)
        let values: [CayJSON] = nodes.map { node in
            let raw = CayHTML.value(of: node, mode: mode, baseUrl: baseUrl)
            if mode == "text" || mode == "ownText" {
                return .string(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return .string(raw)
        }
        return collapse(values)
    }

    private static func regexRule(_ pattern: String, input: CayJSON) -> CayJSON {
        var source = input.stringValue ?? ""
        if case .string(let text) = input {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = try? CayJSON.parse(trimmed), let raw = parsed.stringValue { source = raw }
        }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return .null
        }
        let ns = source as NSString
        var results: [CayJSON] = []
        for match in regex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            if match.numberOfRanges > 1 {
                let value = ns.substring(with: match.range(at: 1))
                results.append(.string(value))
            } else {
                results.append(.string(ns.substring(with: match.range)))
            }
        }
        return collapse(results)
    }

    private static func applyReplace(_ rules: [[String]], to value: CayJSON) -> CayJSON {
        func clean(_ text: String) -> String {
            var output = text
            for pair in rules where pair.count >= 2 {
                output = output.replacingOccurrences(
                    of: pair[0], with: pair[1], options: [.regularExpression]
                )
            }
            return output
        }
        switch value {
        case .string(let text): return .string(clean(text))
        case .array(let items): return .array(items.map { applyReplace(rules, to: $0) })
        default: return value
        }
    }

    private static func isEmptyValue(_ value: CayJSON) -> Bool {
        switch value {
        case .null: return true
        case .string(let text): return text.isEmpty
        case .array(let items): return items.isEmpty
        default: return false
        }
    }

    /// 只在括号/引号外、被空白分隔的位置切分 `op`。
    private static func splitOperator(_ text: String, _ op: String) -> [String]? {
        let needle = Array(op)
        let chars = Array(text)
        var parts: [String] = []
        var start = 0
        var i = 0
        var depth = 0
        var quote: Character? = nil
        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                if ch == q { quote = nil }
                i += 1
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; i += 1; continue }
            if ch == "(" || ch == "[" || ch == "{" { depth += 1 }
            if ch == ")" || ch == "]" || ch == "}" { depth = max(0, depth - 1) }
            if depth == 0, i + needle.count <= chars.count,
               Array(chars[i..<(i + needle.count)]) == needle,
               i > 0, chars[i - 1].isWhitespace,
               i + needle.count < chars.count, chars[i + needle.count].isWhitespace {
                parts.append(String(chars[start..<i]).trimmingCharacters(in: .whitespacesAndNewlines))
                i += needle.count
                start = i
                continue
            }
            i += 1
        }
        guard !parts.isEmpty else { return nil }
        parts.append(String(chars[start...]).trimmingCharacters(in: .whitespacesAndNewlines))
        return parts
    }
}
