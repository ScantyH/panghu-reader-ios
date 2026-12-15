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

    /// 提取正文里的普通图片卡（神评论/本章说/作者说/插图），与后端
    /// extractCards 同口径：段落序号按清洗后的正文行对齐，行内图片
    /// 跟随所在段落，独占一行的图片归上一段，开头归章节名（-1）。
    /// 后端模式全本地直连后卡片也由 App 本地解析，不再经后端转发
    /// （图片地址直连原图，不走后端 contentImage 代理缓存）。
    static func extractCards(_ raw: String) -> [DpCard] {
        struct Entry { let range: NSRange; let src: String; let alt: String }
        guard let tagRegex = try? NSRegularExpression(
            pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive]) else { return [] }
        let ns = raw as NSString
        var entries: [Entry] = []
        for match in tagRegex.matches(
            in: raw, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: match.range)
            guard let src = attribute("src", in: tag) else { continue }
            var value = src.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty || value.lowercased().hasPrefix("dp:") { continue }
            // src 尾部可能带 ,{"headers":{...}} 元数据，剥掉只留地址。
            if let comma = value.range(of: #",\s*\{[\s\S]*\}\s*$"#,
                                       options: .regularExpression) {
                value = String(value[..<comma.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard value.hasPrefix("http://") || value.hasPrefix("https://")
                    || value.hasPrefix("//") else { continue }
            if value.hasPrefix("//") { value = "https:" + value }
            entries.append(Entry(
                range: match.range, src: value,
                alt: attribute("alt", in: tag) ?? attribute("title", in: tag) ?? ""))
        }
        guard !entries.isEmpty else { return [] }
        var marked = raw
        for (index, entry) in entries.enumerated().reversed() {
            marked = (marked as NSString).replacingCharacters(
                in: entry.range, with: "\u{2}CARD\(index)\u{2}")
        }
        let lines = clean(marked)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var cards: [DpCard] = []
        var paragraph = -1
        let sentinel = try? NSRegularExpression(pattern: "\u{2}CARD(\\d+)\u{2}")
        for line in lines {
            let lineNS = line as NSString
            let matches = sentinel?.matches(
                in: line, range: NSRange(location: 0, length: lineNS.length)) ?? []
            if matches.isEmpty {
                paragraph += 1
                continue
            }
            let textOnly = sentinel?.stringByReplacingMatches(
                in: line, range: NSRange(location: 0, length: lineNS.length),
                withTemplate: "") ?? line
            if !textOnly.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                paragraph += 1
            }
            let target = paragraph < 0 ? -1 : paragraph
            for match in matches {
                let id = Int(lineNS.substring(with: match.range(at: 1))) ?? -1
                guard entries.indices.contains(id) else { continue }
                cards.append(DpCard(
                    paragraph: target, src: entries[id].src, alt: entries[id].alt))
            }
        }
        return DpCard.normalized(cards)
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        for quote in ["\"", "'"] {
            let pattern = "\(name)\\s*=\\s*\(quote)([\\s\\S]*?)\(quote)"
            if let regex = try? NSRegularExpression(
                pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(
                in: tag, range: NSRange(location: 0, length: (tag as NSString).length)),
               match.numberOfRanges > 1 {
                return (tag as NSString).substring(with: match.range(at: 1))
            }
        }
        return nil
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
