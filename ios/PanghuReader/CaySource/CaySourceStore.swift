import Foundation

/// `.cay` 书源的导入与保存（与胖虎已有的 Legado 书源 `OfflineSourceStore` 并存，互不影响）。
/// 保存位置：Application Support/CaySources/<id>.cay（原文 JSON）+ 索引 UserDefaults。
@MainActor
final class CaySourceStore {

    static let shared = CaySourceStore()

    private(set) var sources: [CayBookSource] = []
    private let defaults = UserDefaults.standard
    private let indexKey = "cay.sources.index"

    private var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("CaySources", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() { reload() }

    func reload() {
        let ids = defaults.stringArray(forKey: indexKey) ?? []
        var loaded: [CayBookSource] = []
        for id in ids {
            let url = file(for: id)
            guard let data = try? Data(contentsOf: url),
                  let list = try? CayBookSource.decodeList(data: data),
                  let first = list.first else { continue }
            loaded.append(first)
        }
        sources = loaded
    }

    private func file(for id: String) -> URL {
        let safe = id.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return directory.appendingPathComponent(safe + ".cay")
    }

    /// 导入：内容可以是单个书源对象、书源数组，或 `{"sources":[...]}`。
    /// 同 ID 覆盖定义（与孤岛一致：保留启用状态）。
    @discardableResult
    func importData(_ data: Data) throws -> [CayBookSource] {
        let decoded = try CayBookSource.decodeList(data: data)
        var added: [CayBookSource] = []
        for var source in decoded {
            if let existing = sources.first(where: { $0.id == source.id }) {
                source.enabled = existing.enabled
            }
            let url = file(for: source.id)
            try? data.write(to: url)   // 保留原文件字节，未知字段不丢
            if let index = sources.firstIndex(where: { $0.id == source.id }) {
                sources[index] = source
            } else {
                sources.append(source)
            }
            added.append(source)
        }
        persistIndex()
        return added
    }

    func importText(_ text: String) throws -> [CayBookSource] {
        guard let data = text.data(using: .utf8) else {
            throw CaySourceError.invalidJSON("不是 UTF-8 文本")
        }
        return try importData(data)
    }

    func remove(id: String) {
        sources.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: file(for: id))
        persistIndex()
    }

    func setEnabled(_ enabled: Bool, id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].enabled = enabled
        persistIndex()
    }

    func source(id: String) -> CayBookSource? {
        sources.first { $0.id == id }
    }

    private func persistIndex() {
        defaults.set(sources.map { $0.id }, forKey: indexKey)
    }

    // MARK: - provider

    func provider(sourceId: String, bookMeta: CayBookMeta) -> CayReaderDataProvider? {
        guard let source = source(id: sourceId) else { return nil }
        return CayReaderDataProvider(source: source, bookMeta: bookMeta)
    }

    /// 从 `book.bookUrl`（`cay://<sourceId>/<bookId>`）还原 provider。
    func provider(for book: Book) -> CayReaderDataProvider? {
        guard let parsed = Self.parse(bookUrl: book.bookUrl),
              let source = source(id: parsed.sourceId) else { return nil }
        let meta = CayBookMeta(id: parsed.bookId, name: book.name, author: book.author,
                              cover: book.coverUrl, intro: book.intro, kind: book.kind,
                              status: book.latestChapterTitle.isEmpty ? "" : book.latestChapterTitle,
                              url: book.tocUrl)
        return CayReaderDataProvider(source: source, bookMeta: meta)
    }

    static func parse(bookUrl: String) -> (sourceId: String, bookId: String)? {
        guard bookUrl.hasPrefix("cay://") else { return nil }
        let body = String(bookUrl.dropFirst("cay://".count))
        guard let slash = body.firstIndex(of: "/") else { return nil }
        let sourceId = String(body[..<slash])
        let bookId = String(body[body.index(after: slash)...])
            .removingPercentEncoding ?? String(body[body.index(after: slash)...])
        return (sourceId, bookId)
    }
}
