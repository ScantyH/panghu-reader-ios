import Foundation

struct LocalDpMarker: Identifiable, Hashable {
    let paragraph: Int
    let count: Int
    let url: String
    var id: Int { paragraph }
}

enum LocalDpParser {
    /// 本地 WebView 源把段评写成 `<img src="dp:数量,{...showCmt('URL')...}">`。
    /// URL 里的 `paragraphId` 才是段落号；-1 表示章节标题上的段评。
    static func parse(_ raw: String) -> (text: String, markers: [LocalDpMarker]) {
        var markers: [LocalDpMarker] = []
        var cleaned = raw
        let pattern = #"<img[^>]*src\s*=\s*"dp:(-?\d+)[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return (clean(raw), [])
        }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let count = max(0, Int(ns.substring(with: match.range(at: 1))) ?? 0)
            let tag = ns.substring(with: match.range)
            var url = extractURL(tag)
            if !url.isEmpty {
                url = url.replacingOccurrences(of: "\\/", with: "/")
                let paragraph = extractParagraph(url)
                markers.append(LocalDpMarker(paragraph: paragraph, count: count, url: url))
            }
            cleaned = (cleaned as NSString).replacingCharacters(in: match.range, with: "")
        }
        return (clean(cleaned), markers.sorted { $0.paragraph < $1.paragraph })
    }

    private static func extractURL(_ payload: String) -> String {
        if let range = payload.range(of: #"showCmt\('([^']+)'\)"#, options: .regularExpression) {
            return String(payload[range])
                .replacingOccurrences(of: "showCmt('", with: "")
                .replacingOccurrences(of: "')", with: "")
        }
        if let range = payload.range(of: #"https?://[^'"\\\s]+"#, options: .regularExpression) {
            return String(payload[range])
        }
        return ""
    }

    private static func extractParagraph(_ url: String) -> Int {
        guard let range = url.range(of: #"paragraphId=(-?\d+)"#, options: .regularExpression) else {
            return 0
        }
        let text = String(url[range]).replacingOccurrences(of: "paragraphId=", with: "")
        let value = Int(text) ?? 0
        return value == -1 ? -1 : max(0, value - 1)
    }

    private static func clean(_ text: String) -> String {
        var value = text
        if value.hasPrefix("@html:") { value = String(value.dropFirst(6)) }
        return value
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
