import SwiftUI

/// 让胖虎原有入口（发现/搜索/书架/详情）里指向同一台 Cay 后端的书，
/// 自动落到孤岛 `CayReaderView`（Cay 引擎）而不是胖虎 Legado 运行时。
///
/// 判定：书上的 `sourceID`（Legado 源的 bookSourceUrl）等于某个已导入 `.cay` 的 `baseUrl`。
@MainActor
enum CaySourceBridge {

    static func match(_ localBook: OfflineSearchBook) -> CayBookSource? {
        let sourceID = normalized(localBook.sourceID)
        guard !sourceID.isEmpty else { return nil }
        return CaySourceFiles.loadAll().first { source in
            normalized(source.baseUrl) == sourceID
        }
    }

    private static func normalized(_ url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// 把 Legado 搜索结果的 bookUrl 解析成 Cay 的 book.id；取不到数字 id 就用书名+作者在 Cay 后端搜一次。
    static func resolveMeta(localBook: OfflineSearchBook, source: CayBookSource) async -> CayBookMeta? {
        if let id = numericBookID(from: localBook.bookUrl) ?? numericBookID(from: localBook.tocUrl) {
            return CayBookMeta(
                id: id, name: localBook.name, author: localBook.author,
                cover: localBook.coverUrl, intro: localBook.intro, kind: localBook.kind,
                lastChapter: localBook.lastChapter, url: localBook.bookUrl
            )
        }
        let engine = CaySourceEngine(source: source)
        guard let candidates = try? await engine.search(keyword: localBook.name, page: 1) else {
            return nil
        }
        let exact = candidates.first { $0.name == localBook.name && ($0.author.isEmpty || localBook.author.isEmpty || $0.author == localBook.author) }
        let byName = candidates.first { $0.name == localBook.name }
        guard let hit = exact ?? byName else { return nil }
        return hit
    }

    static func numericBookID(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\d{5,}") else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: match.range)
    }
}

/// 阅读入口包装：能匹配到已导入的 Cay 书源就用孤岛 UI + Cay 引擎，否则保持原胖虎 ReaderView。
struct CayOrLocalReader: View {
    let localBook: OfflineSearchBook
    var startChapter: Int? = nil
    @State private var resolvedSource: CayBookSource?
    @State private var resolvedMeta: CayBookMeta?
    @State private var resolving = false
    @State private var finished = false

    var body: some View {
        Group {
            if let source = resolvedSource, let meta = resolvedMeta {
                CayReaderView(source: source, book: meta, startChapter: startChapter)
            } else if resolving {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在连接 Cay 书源…").font(.callout).foregroundStyle(.secondary)
                }
            } else {
                ReaderView(localBook: localBook, startChapter: startChapter)
            }
        }
        .task {
            guard !finished else { return }
            finished = true
            guard let source = CaySourceBridge.match(localBook) else { return }
            resolving = true
            let meta = await CaySourceBridge.resolveMeta(localBook: localBook, source: source)
            resolvedSource = source
            resolvedMeta = meta
            resolving = false
        }
    }
}
