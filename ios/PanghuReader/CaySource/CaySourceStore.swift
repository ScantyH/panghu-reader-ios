import Foundation

/// `.cay` 书源管理（UI 侧可观察对象）。落盘逻辑在 `CaySourceFiles`，
/// 胖虎原有的「书源管理」导入链路也直接调 `CaySourceFiles`，两条入口共用一份存储。
@MainActor
final class CaySourceStore {

    static let shared = CaySourceStore()

    private(set) var sources: [CayBookSource] = []

    private init() { reload() }

    func reload() {
        sources = CaySourceFiles.loadAll()
    }

    @discardableResult
    func importData(_ data: Data) throws -> [CayBookSource] {
        let added = try CaySourceFiles.importData(data)
        reload()
        OfflineSourceStore.shared.reload()
        return added
    }

    @discardableResult
    func importText(_ text: String) throws -> [CayBookSource] {
        guard let data = text.data(using: .utf8) else {
            throw CaySourceError.invalidJSON("不是 UTF-8 文本")
        }
        return try importData(data)
    }

    func remove(id: String) {
        CaySourceFiles.remove(id: id)
        reload()
        OfflineSourceStore.shared.reload()
    }

    func setEnabled(_ enabled: Bool, id: String) {
        CaySourceFiles.setEnabled(enabled, id: id)
        reload()
        OfflineSourceStore.shared.reload()
    }

    func source(id: String) -> CayBookSource? {
        sources.first { $0.id == id }
    }

    func provider(sourceId: String, bookMeta: CayBookMeta) -> CayReaderDataProvider? {
        guard let source = source(id: sourceId) else { return nil }
        return CayReaderDataProvider(source: source, bookMeta: bookMeta)
    }

    /// 从 `book.bookUrl`（`cay://<sourceId>/<bookId>`）还原 provider（胖虎 ReaderView 兜底路径用）。
    func provider(for book: Book) -> CayReaderDataProvider? {
        guard let parsed = Self.parse(bookUrl: book.bookUrl),
              let source = source(id: parsed.sourceId) else { return nil }
        let meta = CayBookMeta(id: parsed.bookId, name: book.name, author: book.author,
                               cover: book.coverUrl, intro: book.intro, kind: book.kind,
                               status: book.latestChapterTitle, url: book.tocUrl)
        return CayReaderDataProvider(source: source, bookMeta: meta)
    }

    static func parse(bookUrl: String) -> (sourceId: String, bookId: String)? {
        guard bookUrl.hasPrefix("cay://") else { return nil }
        let body = String(bookUrl.dropFirst("cay://".count))
        guard let slash = body.firstIndex(of: "/") else { return nil }
        let sourceId = String(body[..<slash])
        let raw = String(body[body.index(after: slash)...])
        return (sourceId, raw.removingPercentEncoding ?? raw)
    }
}
