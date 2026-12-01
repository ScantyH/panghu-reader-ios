import Foundation

/// 轻量 HTML + Legado 选择器子集，用于本地普通规则源的快速搜索。
/// 支持 class./id./tag.+ @text/@href/@src/@html、索引、|| 回退、## 正则替换。
@MainActor
enum NativeHTMLSearch {
    static func search(source: OfflineSource, keyword: String) async -> [OfflineSearchBook]? {
        guard source.isRuleSource,
              let raw = source.rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let searchUrl = dict["searchUrl"] as? String,
              !searchUrl.isEmpty,
              !searchUrl.hasPrefix("@js:"), !searchUrl.hasPrefix("<js>"),
              let rules = dict["ruleSearch"] as? [String: Any],
              let listRule = rules["bookList"] as? String,
              !listRule.contains("$") else { return nil }

        let options = SourceHTTP.split(searchUrl)
        var urlText = options.url
        let key = OfflineSourceVars.key(for: source.bookSourceUrl)
        urlText = urlText
            .replacingOccurrences(of: "{{key}}", with: SourceHTTP.percentEncode(key, charset: options.charset))
            .replacingOccurrences(of: "{{密钥}}", with: SourceHTTP.percentEncode(key, charset: options.charset))
            .replacingOccurrences(of: "{{page}}", with: "1")
            .replacingOccurrences(of: "{{page-1}}", with: "0")
        guard !urlText.contains("{{") else { return nil }
        urlText = absolute(urlText, base: source.bookSourceUrl)
        guard let url = URL(string: urlText) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = options.method
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        if let base = URL(string: source.bookSourceUrl), let scheme = base.scheme, let host = base.host {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }
        for (name, value) in options.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if !options.body.isEmpty {
            let body = options.body
                .replacingOccurrences(of: "{{key}}", with: SourceHTTP.percentEncode(key, charset: options.charset))
                .replacingOccurrences(of: "{{密钥}}", with: SourceHTTP.percentEncode(key, charset: options.charset))
            request.httpBody = SourceHTTP.encodeBody(body, charset: options.charset)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return nil }
        let mime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
        guard let html = SourceHTTP.decode(data, charset: options.charset, contentType: mime) else { return nil }

        let document = LiteHTML(html)
        var roots: [LiteNode] = []
        for alternative in listRule.components(separatedBy: "||") {
            roots = selectList(document.root, rule: alternative)
            if !roots.isEmpty { break }
        }
        guard !roots.isEmpty else { return [] }

        return roots.compactMap { node in
            let name = field(rules["name"], node: node, base: source.bookSourceUrl)
            let bookUrl = field(rules["bookUrl"], node: node, base: source.bookSourceUrl)
            guard !name.isEmpty, !bookUrl.isEmpty else { return nil }
            return OfflineSearchBook(
                name: name,
                author: field(rules["author"], node: node, base: source.bookSourceUrl),
                bookUrl: absolute(bookUrl, base: source.bookSourceUrl),
                tocUrl: absolute(field(rules["tocUrl"], node: node, base: source.bookSourceUrl), base: source.bookSourceUrl),
                coverUrl: absolute(field(rules["coverUrl"], node: node, base: source.bookSourceUrl), base: source.bookSourceUrl),
                intro: field(rules["intro"], node: node, base: source.bookSourceUrl),
                kind: field(rules["kind"], node: node, base: source.bookSourceUrl),
                lastChapter: field(rules["lastChapter"], node: node, base: source.bookSourceUrl),
                sourceID: source.bookSourceUrl,
                sourceName: source.name,
                referer: referer(source.bookSourceUrl),
                mediaType: source.mediaType
            )
        }
    }

    private static func field(_ rule: Any?, node: LiteNode, base: String) -> String {
        guard let rule = rule as? String, !rule.isEmpty else { return "" }
        for alternative in rule.components(separatedBy: "||") {
            var text = alternative
            var replacement: (String, String)?
            if let range = alternative.range(of: "##") {
                text = String(alternative[..<range.lowerBound])
                let rest = String(alternative[range.upperBound...])
                let parts = rest.components(separatedBy: "##")
                if parts.count >= 1 { replacement = (parts[0], parts.count > 1 ? parts[1] : "") }
            }
            if text.contains("@js:") || text.hasPrefix("<js>") { continue }
            var value = evaluate(text, node: node, base: base)
            if let replacement {
                value = replace(value, pattern: replacement.0, template: replacement.1)
            }
            if !value.isEmpty { return value }
        }
        return ""
    }

    private static func evaluate(_ rule: String, node: LiteNode, base: String) -> String {
        var current: [LiteNode] = [node]
        let parts = rule.components(separatedBy: "@")
        for part in parts {
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty { continue }
            if token == "text" || token == "ownText" {
                return current.first?.text ?? ""
            }
            if token == "href" || token == "src" || token == "html" {
                guard let first = current.first else { return "" }
                return token == "html" ? first.outerHTML : (first.attrs[token] ?? "")
            }
            current = current.flatMap { selectList($0, rule: token) }
            if current.isEmpty { return "" }
        }
        return current.first?.text ?? ""
    }

    private static func selectList(_ root: LiteNode, rule: String) -> [LiteNode] {
        let parts = rule.components(separatedBy: "@")
        var current: [LiteNode] = [root]
        for part in parts {
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty || token == "text" { continue }
            let (selector, index) = parseIndex(token)
            var next: [LiteNode] = []
            for node in current {
                next.append(contentsOf: select(node, selector: selector))
            }
            if let index, index >= 0, index < next.count {
                next = [next[index]]
            }
            current = next
        }
        return current
    }

    private static func select(_ root: LiteNode, selector: String) -> [LiteNode] {
        let value = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("class.") {
            let classes = value.dropFirst(6).split(separator: ".").map(String.init)
            let wanted = classes.flatMap { $0.split(separator: " ").map(String.init) }
            return root.descendants.filter { node in wanted.allSatisfy { node.classes.contains($0) } }
        }
        if value.hasPrefix("id.") {
            let id = String(value.dropFirst(3))
            return root.descendants.filter { $0.attrs["id"] == id }
        }
        if value.hasPrefix("tag.") {
            let tag = String(value.dropFirst(4))
            return root.descendants.filter { $0.tag.lowercased() == tag.lowercased() }
        }
        if value.hasPrefix("text.") {
            return []
        }
        return root.descendants.filter { $0.tag.lowercased() == value.lowercased() }
    }

    private static func parseIndex(_ token: String) -> (String, Int?) {
        var text = token
        var index: Int?
        if let bang = text.lastIndex(of: "!") {
            index = Int(text[text.index(after: bang)...])
            text = String(text[..<bang])
        } else if let dot = text.lastIndex(of: "."),
                  let value = Int(text[text.index(after: dot)...]) {
            index = value
            text = String(text[..<dot])
        }
        return (text, index)
    }

    private static func replace(_ value: String, pattern: String, template: String) -> String {
        guard !pattern.isEmpty else { return value }
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(location: 0, length: (value as NSString).length)
            return regex.stringByReplacingMatches(in: value, range: range, withTemplate: template)
        }
        return value
    }

    private static func stripConfig(_ value: String) -> String {
        if let range = value.range(of: ",\\s*\\{", options: .regularExpression) {
            return String(value[..<range.lowerBound])
        }
        return value
    }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }

    private static func referer(_ value: String) -> String {
        guard let url = URL(string: value), let scheme = url.scheme, let host = url.host else { return "" }
        return "\(scheme)://\(host)/"
    }

    private static func absolute(_ value: String, base: String) -> String {
        guard !value.isEmpty else { return "" }
        if value.hasPrefix("http://") || value.hasPrefix("https://") { return value }
        if value.hasPrefix("//") { return "https:" + value }
        guard let baseURL = URL(string: base) else { return value }
        return URL(string: value, relativeTo: baseURL)?.absoluteString ?? value
    }
}

final class LiteNode {
    let tag: String
    var attrs: [String: String]
    var text: String = ""
    var children: [LiteNode] = []
    weak var parent: LiteNode?

    init(tag: String, attrs: [String: String] = [:]) {
        self.tag = tag
        self.attrs = attrs
    }

    var classes: Set<String> {
        Set((attrs["class"] ?? "").split(separator: " ").map(String.init))
    }

    var outerHTML: String {
        let attrsText = attrs.map { " \($0.key)=\"\($0.value)\"" }.joined()
        return "<\(tag)\(attrsText)>" + text + "</\(tag)>"
    }

    var descendants: [LiteNode] {
        var result: [LiteNode] = []
        func walk(_ node: LiteNode) {
            for child in node.children {
                result.append(child)
                walk(child)
            }
        }
        walk(self)
        return result
    }
}

final class LiteHTML {
    let root = LiteNode(tag: "document")

    init(_ html: String) {
        parse(html)
    }

    private func parse(_ html: String) {
        let pattern = "<(/?)([a-zA-Z][a-zA-Z0-9]*)((?:\\\"[^\\\"]*\\\"|'[^']*'|[^>])*)>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = html as NSString
        var stack: [LiteNode] = [root]
        var last = 0
        let voidTags: Set<String> = ["br", "img", "hr", "input", "meta", "link", "source"]
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > last {
                let text = ns.substring(with: NSRange(location: last, length: match.range.location - last))
                stack.last?.text += decode(text)
            }
            let closing = ns.substring(with: match.range(at: 1)) == "/"
            let tag = ns.substring(with: match.range(at: 2)).lowercased()
            let attrText = ns.substring(with: match.range(at: 3))
            last = match.range.location + match.range.length
            if closing {
                if let index = stack.lastIndex(where: { $0.tag == tag }), index > 0 {
                    stack.removeSubrange(index...)
                }
            } else {
                let node = LiteNode(tag: tag, attrs: parseAttrs(attrText))
                node.parent = stack.last
                stack.last?.children.append(node)
                if !voidTags.contains(tag), !attrText.hasSuffix("/") {
                    stack.append(node)
                }
            }
        }
    }

    private func parseAttrs(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        let pattern = "([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*(\\\"([^\\\"]*)\\\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1)).lowercased()
            var value = ""
            for index in 3...5 where match.range(at: index).location != NSNotFound {
                value = ns.substring(with: match.range(at: index))
                break
            }
            result[key] = decode(value)
        }
        return result
    }

    private func decode(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }
}
