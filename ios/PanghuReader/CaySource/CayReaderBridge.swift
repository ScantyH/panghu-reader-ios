import SwiftUI

/// 胖虎原有入口（发现/搜索/书架/详情）里的 Legado 本地书源书 → 孤岛 `CayReaderView`（Legado 正文模式）。
///
/// - 目录/正文：走胖虎已有的 `LocalReaderDataProvider`（Legado 运行时；正文由 LocalDpParser 去掉
///   服务端下发的段评角标/卡片图片，只留纯文本）。
/// - 段评/热评/本章说/作者说：不用源里内嵌的段评图，走我们自己的 Cay 段评接口
///   （按 `baseUrl` 匹配已导入的 `.cay` 源，用其 comments 操作 + 书源密钥）。
/// - 加载顺序：先正文上屏，再异步拉段评（两阶段）。
enum CaySourceBridge {

    /// 找到与该 Legado 本地书源指向同一后端的已导入 `.cay` 源（用来提供段评接口）。
    static func match(_ localBook: OfflineSearchBook) -> CayBookSource? {
        let sourceID = normalized(localBook.sourceID)
        guard !sourceID.isEmpty else { return nil }
        return CaySourceFiles.loadAll().first { source in
            normalized(source.baseUrl) == sourceID
        }
    }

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

    /// 抓第一个 ≥5 位数字串（起点 BookId / ChapterId），用来拼 Cay 段评接口参数或书 id。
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

/// 阅读入口包装：Legado 本地书源也进孤岛 UI（Legado 正文 + 自有段评接口）。
struct CayOrLocalReader: View {
    let localBook: OfflineSearchBook
    var startChapter: Int? = nil

    var body: some View {
        CayReaderView(legadoBook: localBook,
                      commentSource: CaySourceBridge.match(localBook),
                      startChapter: startChapter)
    }
}
