import Foundation
import CoreFoundation
import PDFKit

struct LocalChapter: Codable, Identifiable, Hashable {
    var index: Int
    var title: String
    var content: String
    var id: Int { index }
}

struct LocalBook: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var author: String
    var intro: String
    var coverFile: String?
    var chapters: [LocalChapter]
    var progressIndex: Int
    var progressChars: Int
    var progressParagraph: Int? = nil
    var createdAt: Double
    var group: String? = nil
    /// 最近一次阅读时间。老数据里没有这个字段，缺省回落到 createdAt。
    var lastReadAt: Double? = nil

    var groupName: String { (group?.isEmpty == false) ? group! : "未分组" }

    var readingProgress: Double {
        guard !chapters.isEmpty else { return 0 }
        return min(1, (Double(progressIndex) + 0.02) / Double(chapters.count))
    }
}

/// 无后端模式的本地书库：书、章节、封面、进度都落在 Application Support。
@MainActor
final class LocalLibrary: ObservableObject {
    static let shared = LocalLibrary()

    @Published private(set) var books: [LocalBook] = []
    @Published private(set) var groups: [String] = []

    private let groupsKey = "local.bookGroups"
    private let folderName = "LocalLibrary"

    private var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    private var libraryFile: URL { root.appendingPathComponent("library.json") }
    private var coversFolder: URL { root.appendingPathComponent("covers", isDirectory: true) }

    private init() {
        createFolders()
        groups = UserDefaults.standard.stringArray(forKey: groupsKey) ?? []
        load()
    }

    private func createFolders() {
        try? FileManager.default.createDirectory(at: coversFolder, withIntermediateDirectories: true)
    }

    private func load() {
        guard let data = try? Data(contentsOf: libraryFile),
              let list = try? JSONDecoder().decode([LocalBook].self, from: data) else {
            books = []
            return
        }
        books = list
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(books) else { return }
        try? data.write(to: libraryFile, options: .atomic)
    }

    func coverURL(for book: LocalBook) -> URL? {
        guard let name = book.coverFile else { return nil }
        let url = coversFolder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    func importTxt(url: URL) throws -> LocalBook {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        guard let text = Self.decodeText(data), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalLibraryError.message("读不出文本内容，可能不是 TXT 或编码不受支持")
        }
        let name = url.deletingPathExtension().lastPathComponent
        let book = Self.makeBook(title: name, text: text)
        books.insert(book, at: 0)
        save()
        return book
    }

    @discardableResult
    func importEpub(url: URL) throws -> LocalBook {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let parsed = try EpubParser.parse(data: data)
        let chapters = parsed.chapters.enumerated().map { offset, entry in
            LocalChapter(index: offset, title: entry.title, content: entry.text)
        }
        var coverFile: String?
        if let cover = parsed.coverData, !cover.isEmpty {
            let name = UUID().uuidString + ".img"
            let target = coversFolder.appendingPathComponent(name)
            do {
                try cover.write(to: target, options: .atomic)
                coverFile = name
            } catch {
                coverFile = nil
            }
        }
        let book = LocalBook(
            id: UUID().uuidString,
            title: parsed.title,
            author: parsed.author,
            intro: chapters.first?.content.prefix(120).description ?? "",
            coverFile: coverFile,
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
        books.insert(book, at: 0)
        save()
        return book
    }

    @discardableResult
    func importDocx(url: URL) throws -> LocalBook {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let parsed = try DocxParser.parse(data: data)
        let chapters = Self.splitChapters(parsed.text)
        guard !chapters.isEmpty else {
            throw LocalLibraryError.message("DOCX 里没有解析出章节")
        }
        let fallback = url.deletingPathExtension().lastPathComponent
        let book = LocalBook(
            id: UUID().uuidString,
            title: parsed.title.isEmpty ? fallback : parsed.title,
            author: parsed.author,
            intro: String(parsed.text.prefix(120)),
            coverFile: parsed.cover.flatMap { saveCoverData($0) },
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
        books.insert(book, at: 0)
        save()
        return book
    }

    @discardableResult
    func importPdf(url: URL) throws -> LocalBook {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

        guard let document = PDFDocument(url: url) else {
            throw LocalLibraryError.message("PDF 打不开或文件损坏")
        }
        var parts: [String] = []
        for index in 0..<document.pageCount {
            if let text = document.page(at: index)?.string, !text.isEmpty {
                parts.append(text)
            }
        }
        let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw LocalLibraryError.message("PDF 里没有可提取的文字（可能是扫描版）")
        }
        let chapters = Self.splitChapters(text)
        guard !chapters.isEmpty else {
            throw LocalLibraryError.message("PDF 里没有解析出章节")
        }
        let attributes = document.documentAttributes
        let title = (attributes?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (attributes?[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var coverFile: String?
        if let page = document.page(at: 0) {
            let image = page.thumbnail(of: CGSize(width: 480, height: 640), for: .cropBox)
            if let jpeg = UserAvatarStore.resizedJPEG(image, maxSide: 1200, quality: 0.86) {
                coverFile = saveCoverData(jpeg)
            }
        }
        let fallback = url.deletingPathExtension().lastPathComponent
        let book = LocalBook(
            id: UUID().uuidString,
            title: (title?.isEmpty == false) ? title! : fallback,
            author: author ?? "",
            intro: String(text.prefix(120)),
            coverFile: coverFile,
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
        books.insert(book, at: 0)
        save()
        return book
    }

    @discardableResult
    func importMobi(url: URL) throws -> LocalBook {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let parsed = try MobiParser.parse(data: data)
        let chapters = Self.splitChapters(parsed.text)
        guard !chapters.isEmpty else {
            throw LocalLibraryError.message("MOBI/AZW3 里没有解析出章节")
        }
        let fallback = url.deletingPathExtension().lastPathComponent
        let book = LocalBook(
            id: UUID().uuidString,
            title: parsed.title.isEmpty ? fallback : parsed.title,
            author: "",
            intro: String(parsed.text.prefix(120)),
            coverFile: nil,
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
        books.insert(book, at: 0)
        save()
        return book
    }

    private func saveCoverData(_ data: Data) -> String? {
        let name = UUID().uuidString + ".img"
        let target = coversFolder.appendingPathComponent(name)
        do {
            try data.write(to: target, options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    @discardableResult
    func importFile(url: URL) throws -> LocalBook {
        switch url.pathExtension.lowercased() {
        case "epub":
            return try importEpub(url: url)
        case "docx":
            return try importDocx(url: url)
        case "pdf":
            return try importPdf(url: url)
        case "mobi", "azw3", "azw":
            return try importMobi(url: url)
        default:
            return try importTxt(url: url)
        }
    }

    /// 用新的章节识别规则重新分章；优先按原章节标题恢复进度，找不到再按比例。
    @discardableResult
    func reparseChapters(_ book: LocalBook) -> (book: LocalBook, oldCount: Int, newCount: Int) {
        let oldCount = book.chapters.count
        let text = book.chapters
            .map { "\($0.title)\n\($0.content)" }
            .joined(separator: "\n\n")
        let chapters = ChapterRecognizer.split(text)
        guard !chapters.isEmpty else { return (book, oldCount, oldCount) }

        let oldIndex = min(max(0, book.progressIndex), max(0, oldCount - 1))
        let oldTitle = oldCount > 0 ? ChapterRecognizer.normalize(book.chapters[oldIndex].title) : ""
        var index = min(oldIndex, chapters.count - 1)
        if !oldTitle.isEmpty,
           let found = chapters.firstIndex(where: {
               ChapterRecognizer.normalize($0.title) == oldTitle
           }) {
            index = found
        } else if oldCount > 1 {
            index = min(chapters.count - 1, Int(Double(oldIndex) / Double(oldCount) * Double(chapters.count)))
        }

        var updated = book
        updated.chapters = chapters
        updated.progressIndex = index
        updated.progressChars = 0
        updated.progressParagraph = nil
        if let position = books.firstIndex(where: { $0.id == book.id }) {
            books[position] = updated
            save()
        }
        return (updated, oldCount, chapters.count)
    }

    func delete(_ book: LocalBook) {
        books.removeAll { $0.id == book.id }
        if let cover = book.coverFile {
            try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent(cover))
        }
        save()
    }

    func saveProgress(_ id: String, index: Int, chars: Int, paragraph: Int = 0) {
        guard let position = books.firstIndex(where: { $0.id == id }) else { return }
        books[position].progressIndex = max(0, index)
        books[position].progressChars = max(0, chars)
        books[position].progressParagraph = max(0, paragraph)
        books[position].lastReadAt = Date().timeIntervalSince1970
        save()
    }

    func reload() {
        load()
    }

    func addGroup(_ name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !groups.contains(value) else { return }
        // 追加到末尾，保留用户手动调整过的分组顺序。
        groups.append(value)
        UserDefaults.standard.set(groups, forKey: groupsKey)
    }

    /// 调整分组顺序：先按给定顺序，其它未列出的分组保持原样追加在后面。
    func setGroupOrder(_ names: [String]) {
        var ordered: [String] = []
        for name in names where groups.contains(name) && !ordered.contains(name) {
            ordered.append(name)
        }
        for name in groups where !ordered.contains(name) {
            ordered.append(name)
        }
        groups = ordered
        UserDefaults.standard.set(groups, forKey: groupsKey)
    }

    func deleteGroup(_ name: String) {
        groups.removeAll { $0 == name }
        UserDefaults.standard.set(groups, forKey: groupsKey)
        for i in books.indices where books[i].group == name {
            books[i].group = nil
        }
        save()
    }

    func setGroup(_ group: String?, for book: LocalBook) {
        guard let position = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[position].group = group
        save()
    }

    func update(_ book: LocalBook) {
        guard let position = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[position] = book
        save()
    }

    @discardableResult
    func setCover(data: Data, for book: LocalBook) -> LocalBook? {
        guard let position = books.firstIndex(where: { $0.id == book.id }) else { return nil }
        let name = UUID().uuidString + ".img"
        let target = coversFolder.appendingPathComponent(name)
        guard (try? data.write(to: target, options: .atomic)) != nil else { return nil }
        if let old = books[position].coverFile {
            try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent(old))
        }
        books[position].coverFile = name
        save()
        return books[position]
    }

    func removeCover(for book: LocalBook) {
        guard let position = books.firstIndex(where: { $0.id == book.id }) else { return }
        if let old = books[position].coverFile {
            try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent(old))
        }
        books[position].coverFile = nil
        save()
    }

    func backupCovers() -> [String: Data] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: coversFolder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var result: [String: Data] = [:]
        for url in urls {
            if let data = try? Data(contentsOf: url) {
                result[url.lastPathComponent] = data
            }
        }
        return result
    }

    func restore(books newBooks: [LocalBook], groups newGroups: [String], covers: [String: Data]) {
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: coversFolder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
        }
        for (name, data) in covers {
            try? data.write(to: coversFolder.appendingPathComponent(name), options: .atomic)
        }
        books = newBooks.map { book in
            var copy = book
            if let cover = copy.coverFile, covers[cover] == nil {
                copy.coverFile = nil
            }
            return copy
        }
        groups = newGroups
        UserDefaults.standard.set(groups, forKey: groupsKey)
        save()
    }

    /// 本地书库占用的磁盘空间（书库 JSON + 章节 + 封面）。
    func storageBytes() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    // MARK: - 解析

    private static func makeBook(title: String, text: String) -> LocalBook {
        let chapters = splitChapters(text)
        return LocalBook(
            id: UUID().uuidString,
            title: title,
            author: "本地书籍",
            intro: chapters.first?.content.prefix(120).description ?? "",
            coverFile: nil,
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
    }

    static func splitChapters(_ text: String) -> [LocalChapter] {
        ChapterRecognizer.split(text)
    }

    private static func fallbackChapters(_ text: String) -> [LocalChapter] {
        let size = 6000
        let characters = Array(text)
        guard !characters.isEmpty else {
            return [LocalChapter(index: 0, title: "正文", content: "")]
        }
        var chapters: [LocalChapter] = []
        var start = 0
        var number = 1
        while start < characters.count {
            let end = min(start + size, characters.count)
            let body = String(characters[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            chapters.append(LocalChapter(index: chapters.count, title: "第 \(number) 节", content: body))
            start = end
            number += 1
        }
        return chapters
    }

    static func decodeText(_ data: Data) -> String? {
        // 先用严格 UTF-8：大多数网页 / JSON 都是 UTF-8。
        if let utf8 = String(data: data, encoding: .utf8), !utf8.contains("\u{FFFD}") { return utf8 }
        // UTF-8 里夹了少量坏字节时，不要整页回退 GBK（会把正常中文解成“鎒戫…”），
        // 用 lossy UTF-8 保住绝大部分正文。
        let lossy = String(decoding: data, as: UTF8.self)
        let scalars = lossy.unicodeScalars.count
        let bad = lossy.unicodeScalars.filter { $0.value == 0xFFFD }.count
        if scalars > 0, Double(bad) / Double(scalars) < 0.01 { return lossy }
        if let text = String(data: data, encoding: SourceHTTP.gbEncoding) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        if let text = String(data: data, encoding: SourceHTTP.big5Encoding) { return text }
        return lossy.isEmpty ? nil : lossy
    }
}

enum LocalLibraryError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}
