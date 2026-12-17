import Foundation

/// Cay `@css:选择器@取值方式` 的轻量实现。
///
/// 项目里已有 `LiteHTML` / `LiteNode`（Core/NativeHTMLSearch.swift 的轻量 HTML 树），
/// 直接复用，不引入 SwiftSoup。选择器支持常用子集：
/// `tag`、`.class`、`#id`、`[attr]`、`[attr=值]`、`[attr^=值]`、`[attr$=值]`、
/// `[attr*=值]`、逗号分组、后代（空格）与子代（>）。
/// 取值方式：text（默认）、ownText、html、outerHtml、textNodes、或属性名（href/src 自动补绝对地址）。
enum CayHTML {

    struct Selection {
        let nodes: [LiteNode]
    }

    static func parse(_ html: String) -> LiteHTML {
        LiteHTML(html)
    }

    /// 选择器匹配：返回按文档顺序去重后的节点。
    static func select(_ selector: String, in root: LiteNode) -> [LiteNode] {
        var results: [LiteNode] = []
        var seen = Set<ObjectIdentifier>()
        for group in splitTopLevel(selector, separator: ",") {
            let tokens = tokenize(group)
            guard !tokens.isEmpty else { continue }
            var current: [LiteNode] = [root]
            for (combinator, compound) in tokens {
                var next: [LiteNode] = []
                for node in current {
                    let candidates: [LiteNode]
                    if combinator == ">" {
                        candidates = node.children
                    } else {
                        candidates = node.descendants
                    }
                    for candidate in candidates where matches(compound, candidate) {
                        next.append(candidate)
                    }
                }
                // 去重并保持顺序
                var unique: [LiteNode] = []
                var localSeen = Set<ObjectIdentifier>()
                for node in next where localSeen.insert(ObjectIdentifier(node)).inserted {
                    unique.append(node)
                }
                current = unique
            }
            for node in current where seen.insert(ObjectIdentifier(node)).inserted {
                results.append(node)
            }
        }
        return results
    }

    // MARK: - 取值

    static func value(of node: LiteNode, mode: String, baseUrl: String) -> String {
        let trimmed = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed {
        case "", "text":
            return text(of: node)
        case "ownText":
            return node.text
        case "html":
            return node.children.map(outerHTML).joined()
        case "outerHtml":
            return outerHTML(node)
        case "textNodes":
            var pieces: [String] = []
            collectTextNodes(node, into: &pieces)
            return pieces.joined(separator: "\n")
        default:
            let raw = node.attrs[trimmed.lowercased()] ?? ""
            if trimmed.lowercased() == "href" || trimmed.lowercased() == "src" {
                return absolute(raw, baseUrl: baseUrl)
            }
            return raw
        }
    }

    static func text(of node: LiteNode) -> String {
        var result = node.text
        for child in node.children { result += text(of: child) }
        return result
    }

    static func outerHTML(_ node: LiteNode) -> String {
        if node.tag == "document" {
            return node.children.map(outerHTML).joined()
        }
        var attrsText = ""
        for key in node.attrs.keys.sorted() {
            let value = (node.attrs[key] ?? "").replacingOccurrences(of: "\"", with: "&quot;")
            attrsText += " \(key)=\"\(value)\""
        }
        var inner = node.text
        for child in node.children { inner += outerHTML(child) }
        return "<\(node.tag)\(attrsText)>\(inner)</\(node.tag)>"
    }

    static func absolute(_ value: String, baseUrl: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
            || trimmed.hasPrefix("data:") || trimmed.hasPrefix("//") {
            return trimmed.hasPrefix("//") ? "https:" + trimmed : trimmed
        }
        guard let base = URL(string: baseUrl),
              let resolved = URL(string: trimmed, relativeTo: base) else { return trimmed }
        return resolved.absoluteString
    }

    // MARK: - 选择器解析

    private static func splitTopLevel(_ text: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character? = nil
        for ch in text {
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; current.append(ch); continue }
            if ch == "[" || ch == "(" { depth += 1 }
            if ch == "]" || ch == ")" { depth = max(0, depth - 1) }
            if ch == separator && depth == 0 {
                parts.append(current); current = ""; continue
            }
            current.append(ch)
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// 返回 [(组合符, 复合选择器)]，第一个元素组合符为 ""。
    private static func tokenize(_ selector: String) -> [(String, String)] {
        var result: [(String, String)] = []
        var current = ""
        var pendingCombinator = ""
        var depth = 0
        var quote: Character? = nil
        for ch in selector {
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; current.append(ch); continue }
            if ch == "[" { depth += 1; current.append(ch); continue }
            if ch == "]" { depth = max(0, depth - 1); current.append(ch); continue }
            if depth == 0 && (ch == ">" || ch.isWhitespace) {
                if ch == ">" { pendingCombinator = ">" }
                if !current.isEmpty {
                    result.append((pendingCombinator, current))
                    current = ""
                    pendingCombinator = " "
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { result.append((result.isEmpty ? "" : pendingCombinator, current)) }
        return result
    }

    private struct Simple {
        var tag: String?
        var id: String?
        var classes: [String] = []
        var attrs: [(String, String, String)] = [] // (name, op, value)
    }

    private static func parseCompound(_ text: String) -> Simple {
        var simple = Simple()
        var i = text.startIndex
        func readIdent() -> String {
            var out = ""
            while i < text.endIndex {
                let ch = text[i]
                if ch == "." || ch == "#" || ch == "[" { break }
                out.append(ch); i = text.index(after: i)
            }
            return out
        }
        if let first = text.first, first != "." && first != "#" && first != "[" && first != "*" {
            simple.tag = readIdent().lowercased()
        } else if text.first == "*" {
            i = text.index(after: i)
        }
        while i < text.endIndex {
            let ch = text[i]
            if ch == "#" {
                i = text.index(after: i); simple.id = readIdent()
            } else if ch == "." {
                i = text.index(after: i); simple.classes.append(readIdent())
            } else if ch == "[" {
                guard let close = text[i...].firstIndex(of: "]") else { break }
                let inner = String(text[text.index(after: i)..<close])
                i = text.index(after: close)
                var name = inner
                var op = "="
                var value = ""
                for candidate in ["^=", "$=", "*=", "~=", "="] {
                    if let range = inner.range(of: candidate) {
                        name = String(inner[..<range.lowerBound])
                        op = candidate
                        value = String(inner[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                        break
                    }
                }
                name = name.trimmingCharacters(in: .whitespaces).lowercased()
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
                if !name.isEmpty { simple.attrs.append((name, op, value)) }
            } else {
                i = text.index(after: i)
            }
        }
        return simple
    }

    private static func matches(_ compound: String, _ node: LiteNode) -> Bool {
        let simple = parseCompound(compound)
        if let tag = simple.tag, node.tag != tag { return false }
        if let id = simple.id, node.attrs["id"] != id { return false }
        for name in simple.classes where !node.classes.contains(name) { return false }
        for (name, op, value) in simple.attrs {
            guard let actual = node.attrs[name] else { return false }
            switch op {
            case "=": if actual != value { return false }
            case "^=": if !actual.hasPrefix(value) { return false }
            case "$=": if !actual.hasSuffix(value) { return false }
            case "*=": if !actual.contains(value) { return false }
            case "~=": if !actual.split(separator: " ").map(String.init).contains(value) { return false }
            default: break
            }
        }
        return true
    }

    private static func collectTextNodes(_ node: LiteNode, into pieces: inout [String]) {
        let own = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { pieces.append(own) }
        for child in node.children { collectTextNodes(child, into: &pieces) }
    }
}
