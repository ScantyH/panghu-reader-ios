import Foundation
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
