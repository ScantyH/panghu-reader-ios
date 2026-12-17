import Foundation

/// Cay 模板：`{{表达式|过滤器|...}}`。
/// 规范（SOURCE_CONVERSION.md §14.4）：
/// - 表达式：`$.path` / `@css:…` / `@regex:…` / `@js:…` 针对当前节点；其余（book.id、key、page、login.token…）从 ctx 读取。
/// - 过滤器：url / json / trim / lower / upper / base64 / default:值 / mul:数字 / add:数字；从左到右执行，未知过滤器报错。
/// - `{{page|add:-1|mul:20}}` 这类链式写法必须支持。
enum CayTemplate {

    static func render(_ template: String,
                       node: CayJSON? = nil,
                       ctx: CayJSON,
                       baseUrl: String = "",
                       js: ((String, CayJSON, CayJSON) -> CayJSON)? = nil) throws -> String {
        guard template.contains("{{") else { return template }
        var result = ""
        var cursor = template.startIndex
        while let open = template[cursor...].range(of: "{{") {
            result += template[cursor..<open.lowerBound]
            guard let close = template[open.upperBound...].range(of: "}}") else {
                result += template[open.lowerBound...]
                return result
            }
            let body = String(template[open.upperBound..<close.lowerBound])
            let value = try renderExpression(body, node: node, ctx: ctx, baseUrl: baseUrl, js: js)
            result += value
            cursor = close.upperBound
        }
        result += template[cursor...]
        return result
    }

    static func renderExpression(_ rawBody: String,
                                 node: CayJSON?,
                                 ctx: CayJSON,
                                 baseUrl: String,
                                 js: ((String, CayJSON, CayJSON) -> CayJSON)?) throws -> String {
        let parts = splitFilters(rawBody.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let expression = parts.first else { return "" }
        var value: String
        let expr = expression.trimmingCharacters(in: .whitespaces)
        if expr.hasPrefix("$") || expr.hasPrefix("@json:") || expr.hasPrefix("@css:")
            || expr.hasPrefix("@regex:") || expr.hasPrefix("@js:") {
            let rule = CayRule(rule: expr)
            let evaluated = try CayRuleEvaluator.evaluate(rule, input: node ?? .null,
                                                          baseUrl: baseUrl, ctx: ctx, js: js)
            value = evaluated.stringValue
                ?? evaluated.arrayValue?.compactMap { $0.stringValue }.joined(separator: ",")
                ?? ""
        } else {
            let looked = CayJSONPath.lookup(expr, in: ctx)
            value = looked.stringValue
                ?? looked.arrayValue?.compactMap { $0.stringValue }.joined(separator: ",")
                ?? (looked.isNull ? "" : looked.serialized())
        }
        for filter in parts.dropFirst() {
            value = try applyFilter(filter, to: value)
        }
        return value
    }

    /// 按最外层 `|` 拆分（不切 `||` 回退运算符）。
    static func splitFilters(_ body: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var index = body.startIndex
        while index < body.endIndex {
            let ch = body[index]
            if ch == "|" {
                let next = body.index(after: index)
                if next < body.endIndex, body[next] == "|" {
                    current.append("||"); index = body.index(after: next); continue
                }
                parts.append(current); current = ""; index = next; continue
            }
            current.append(ch); index = body.index(after: index)
        }
        parts.append(current)
        return parts
    }

    static func applyFilter(_ rawFilter: String, to value: String) throws -> String {
        let filter = rawFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filter.isEmpty else { return value }
        if filter == "url" {
            return value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
        }
        if filter == "json" {
            // 文档：把当前值的文字表示编码成带引号的 JSON 字符串（不是对象序列化器）
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return "\"\""
        }
        if filter == "trim" { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
        if filter == "lower" { return value.lowercased() }
        if filter == "upper" { return value.uppercased() }
        if filter == "base64" { return Data(value.utf8).base64EncodedString() }
        if filter.hasPrefix("default:") {
            return value.isEmpty ? String(filter.dropFirst("default:".count)) : value
        }
        if filter.hasPrefix("mul:") || filter.hasPrefix("add:") {
            let isMul = filter.hasPrefix("mul:")
            let numberText = String(filter.dropFirst(4))
            guard let number = Double(value.trimmingCharacters(in: .whitespaces)),
                  let operand = Double(numberText.trimmingCharacters(in: .whitespaces)) else {
                throw CaySourceError.invalidJSON("过滤器 \(filter) 需要数字，当前值：\(value)")
            }
            let result = isMul ? number * operand : number + operand
            if result.rounded() == result, abs(result) < 9_007_199_254_740_992 {
                return String(Int(result))
            }
            return String(result)
        }
        throw CaySourceError.invalidJSON("未知模板过滤器：\(filter)")
    }
}
