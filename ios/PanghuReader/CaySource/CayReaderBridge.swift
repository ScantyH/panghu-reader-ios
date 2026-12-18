import Foundation

/// 孤岛书源辅助（旧 Legado/阅读3 书源入口已全部移除，仅保留 id 解析工具）。
/// 全应用只使用 `.cay` 孤岛源（`CaySourceFiles` / `CaySourceEngine`）。
enum CaySourceBridge {

    /// 找到与该 baseUrl 相同的已导入 `.cay` 源。
    static func match(baseUrl: String) -> CayBookSource? {
        let sourceID = normalized(baseUrl)
        guard !sourceID.isEmpty else { return nil }
        return CaySourceFiles.loadAll().first { source in
            normalized(source.baseUrl) == sourceID
        }
    }

    static func normalized(_ url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// 抓第一个 ≥5 位数字串（起点 BookId / ChapterId）。
    static func numericBookID(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\d{5,}") else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: match.range)
    }

    /// 章节 URL 里的章节 id：`/book/<bid>/chapter/<cid>` 或 `/vip/<cid>`；取不到再取最后一段数字。
    static func chapterID(from url: String) -> String? {
        if let regex = try? NSRegularExpression(pattern: "/(?:chapter|vip)/(\\d+)") {
            let ns = url as NSString
            if let match = regex.firstMatch(in: url, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges > 1 {
                return ns.substring(with: match.range(at: 1))
            }
        }
        guard let regex = try? NSRegularExpression(pattern: "\\d{5,}") else { return nil }
        let ns = url as NSString
        let matches = regex.matches(in: url, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return nil }
        return ns.substring(with: last.range)
    }

    static func isNumericID(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isNumber }
    }
}
