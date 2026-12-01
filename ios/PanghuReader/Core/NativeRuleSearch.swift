import Foundation

/// 本地规则源的快速通道：先支持 JSON API 类书源（JSONPath 子集）。
/// HTML/CSS/@js 规则仍交给现有 WKWebView 规则引擎，避免不完整实现导致误判。
@MainActor
enum NativeRuleSearch {
    static func search(source: OfflineSource, keyword: String) async -> [OfflineSearchBook]? {
        guard source.isRuleSource,
              let data = source.rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let searchUrl = dict["searchUrl"] as? String,
              !searchUrl.isEmpty,
              !searchUrl.hasPrefix("@js:"), !searchUrl.hasPrefix("<js>"),
              let ruleSearch = dict["ruleSearch"] as? [String: Any],
              let bookListRule = ruleSearch["bookList"] as? String,
              bookListRule.contains("$") else { return nil }

        guard !containsUnsupportedJS(ruleSearch) else { return nil }

        let options = SourceHTTP.split(searchUrl)
        var urlText = options.url
        let key = OfflineSourceVars.key(for: source.bookSourceUrl)
        let replacements: [String: String] = [
            "{{key}}": SourceHTTP.percentEncode(key, charset: options.charset),
            "{{密钥}}": SourceHTTP.percentEncode(key, charset: options.charset),
            "{{page}}": "1",
            "{{page-1}}": "0",
            "{{page+1}}": "2",
        ]
        for (token, value) in replacements {
            urlText = urlText.replacingOccurrences(of: token, with: value)
        }
        if urlText.contains("{{") { return nil }
        urlText = absolute(urlText, base: source.bookSourceUrl)
        guard let url = URL(string: urlText) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = options.method
        request.timeoutInterval = 20
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if let referer = URL(string: source.bookSourceUrl),
           let scheme = referer.scheme, let host = referer.host {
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
        guard let text = SourceHTTP.decode(data, charset: options.charset, contentType: mime),
              text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{")
                || text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("["),
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
            return nil
        }

        let items = jsonArray(json, path: bookListRule)
        guard !items.isEmpty else { return [] }
        return items.compactMap { item -> OfflineSearchBook? in
            let name = field(ruleSearch["name"], in: item)
            let bookUrl = field(ruleSearch["bookUrl"], in: item)
            guard !name.isEmpty, !bookUrl.isEmpty else { return nil }
            return OfflineSearchBook(
                name: name,
                author: field(ruleSearch["author"], in: item),
                bookUrl: absolute(bookUrl, base: source.bookSourceUrl),
                tocUrl: absolute(field(ruleSearch["tocUrl"], in: item), base: source.bookSourceUrl),
                coverUrl: absolute(field(ruleSearch["coverUrl"], in: item), base: source.bookSourceUrl),
                intro: field(ruleSearch["intro"], in: item),
                kind: field(ruleSearch["kind"], in: item),
                lastChapter: field(ruleSearch["lastChapter"], in: item),
                sourceID: source.bookSourceUrl,
                sourceName: source.name,
                referer: referer(source.bookSourceUrl),
                mediaType: source.mediaType
            )
        }
    }

    private static func containsUnsupportedJS(_ rules: [String: Any]) -> Bool {
        for value in rules.values {
            if let text = value as? String, text.contains("@js:") || text.hasPrefix("<js>") {
                return true
            }
            if let nested = value as? [String: Any], containsUnsupportedJS(nested) {
                return true
            }
        }
        return false
    }

    private static func stripSearchConfig(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: ",\\s*\\{", options: .regularExpression) {
            return String(trimmed[..<range.lowerBound])
        }
        return trimmed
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

    // MARK: - JSONPath 子集

    private static func jsonArray(_ json: Any, path: String) -> [Any] {
        let cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[*]", with: "")
            .replacingOccurrences(of: "$..", with: "")
            .replacingOccurrences(of: "$.", with: "")
        var current: Any = json
        for part in cleaned.split(separator: ".").map(String.init) where !part.isEmpty {
            if let dict = current as? [String: Any], let next = dict[part] {
                current = next
            } else if let array = current as? [Any] {
                current = array.compactMap { ($0 as? [String: Any])?[part] }
            } else {
                return []
            }
        }
        if let array = current as? [Any] { return array }
        if let dict = current as? [String: Any],
           let array = (dict["books"] ?? dict["list"] ?? dict["data"]) as? [Any] {
            return array
        }
        return []
    }

    private static func field(_ rule: Any?, in item: Any) -> String {
        guard let rule = rule as? String else { return "" }
        let first = rule.components(separatedBy: "||").first ?? rule
        guard first.contains("$") else { return "" }
        let path = first
            .replacingOccurrences(of: "[*]", with: "")
            .replacingOccurrences(of: "$..", with: "")
            .replacingOccurrences(of: "$.", with: "")
            .replacingOccurrences(of: "@", with: "")
            .components(separatedBy: "##").first ?? first
        var current: Any = item
        for part in path.split(separator: ".").map(String.init) where !part.isEmpty {
            if let dict = current as? [String: Any], let next = dict[part] {
                current = next
            } else if let array = current as? [Any], let firstValue = array.first {
                current = firstValue
            } else {
                return ""
            }
        }
        if let text = current as? String { return text }
        if let number = current as? NSNumber { return number.stringValue }
        return ""
    }
}
