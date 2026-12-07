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
    /// 上次读取 library.json 失败时的说明（损坏/已从备份恢复），书架用来弹错。
    @Published private(set) var loadError: String?
    /// 上次读取因损坏失败、且内存里没书：save() 必须跳过，
    /// 绝不能用空数组覆盖损坏文件。
    private var corruptLoadFailed = false
    /// 所有写盘操作共用一条串行队列：同步 save() 与后台进度保存不会互相覆盖。
    private let diskQueue = DispatchQueue(label: "panghu.localLibrary.disk", qos: .utility)
    /// 节流后的进度保存任务：连续阅读时只在停顿 0.8 秒后写一次盘。
    private var progressSaveTask: Task<Void, Never>?

    private let groupsKey = "local.bookGroups"
    private let folderName = "LocalLibrary"

    private var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    private var libraryFile: URL { root.appendingPathComponent("library.json") }
    private var backupFile: URL { root.appendingPathComponent("library.json.bak") }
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
        loadError = nil
        corruptLoadFailed = false
        guard FileManager.default.fileExists(atPath: libraryFile.path) else {
            // 还没有书库文件（首次启动）：不是损坏，内存保持原样。
            return
        }
        if let data = try? Data(contentsOf: libraryFile),
           let list = try? JSONDecoder().decode([LocalBook].self, from: data) {
            books = list
            return
        }
        // 主文件损坏：先把损坏文件另存，再试备份；内存里已有的书一律保留，
        // 绝不能像以前那样直接 books = []。
        preserveCorruptCopy()
        if let backupData = try? Data(contentsOf: backupFile),
           let backupList = try? JSONDecoder().decode([LocalBook].self, from: backupData) {
            books = backupList
            loadError = "本地书库主文件已损坏，已从备份恢复 \(backupList.count) 本；损坏文件已另存，请检查书是否齐全。"
            return
        }
        loadError = "本地书库文件已损坏，书暂时无法读取；损坏文件已另存（library.json.corrupt-*），请勿删除。"
        // 内存为空时绝不能让接下来的 save() 用空数组覆盖损坏文件。
        corruptLoadFailed = books.isEmpty
    }

    private func save() {
        // 上次读取因损坏失败、且内存里没书：跳过写盘，等用户处理。
        guard !(corruptLoadFailed && books.isEmpty) else { return }
        // 编码 + 写盘都在磁盘队列上做（主线程只等结果），且与后台进度保存串行，
        // 不会出现“后台写了旧快照、覆盖刚保存的新数据”。
        let snapshot = books
        let main = libraryFile
        let backup = backupFile
        diskQueue.sync {
            Self.writeLibrary(snapshot, main: main, backup: backup)
        }
        corruptLoadFailed = false
    }

    /// 写盘前先备份：只有当前主文件还能正常解码时才刷新备份，
    /// 损坏的主文件绝不能覆盖掉好的备份。
    static func writeLibrary(_ books: [LocalBook], main: URL, backup: URL) {
        if let current = try? Data(contentsOf: main),
           (try? JSONDecoder().decode([LocalBook].self, from: current)) != nil {
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: main, to: backup)
        }
        guard let data = try? JSONEncoder().encode(books) else { return }
        try? data.write(to: main, options: .atomic)
    }

    /// 把损坏的主文件另存一份（library.json.corrupt-<时间>），只留最近 3 份。
    private func preserveCorruptCopy() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let target = root.appendingPathComponent("library.json.corrupt-\(formatter.string(from: Date()))")
        try? FileManager.default.copyItem(at: libraryFile, to: target)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        let corrupt = urls
            .filter { $0.lastPathComponent.hasPrefix("library.json.corrupt-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in corrupt.dropLast(3) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 用户在书架横幅上点“知道了”后清掉损坏提示。
    func clearLoadError() {
        loadError = nil
    }

    func coverURL(for book: LocalBook) -> URL? {
        guard let name = book.coverFile else { return nil }
        let url = coversFolder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    /// 解析结果：书 + 封面（EPUB/DOCX 是原始封面数据，PDF 是首页缩略图；
    /// 封面写盘在主线程提交时做）。
    private struct ParsedLocalBook {
        var book: LocalBook
        var coverData: Data? = nil
        var coverImage: UIImage? = nil
    }

    @discardableResult
    func importFile(url: URL) async throws -> LocalBook {
        // 解析在后台线程做，只把结果回主线程提交，避免几十 MB 的文件导入卡住界面。
        let parsed = try await Task.detached(priority: .userInitiated) {
            try Self.parseFile(url: url)
        }.value
        var book = parsed.book
        if let coverData = parsed.coverData, !coverData.isEmpty,
           let name = saveCoverData(coverData) {
            book.coverFile = name
        } else if let coverImage = parsed.coverImage,
                  let jpeg = UserAvatarStore.resizedJPEG(coverImage, maxSide: 1200, quality: 0.86),
                  let name = saveCoverData(jpeg) {
            book.coverFile = name
        }
        books.insert(book, at: 0)
        save()
        return book
    }

    /// 后台解析入口：文件读取、解码、分章都在调用线程做，不碰 @MainActor 状态；
    /// 安全域访问也在同一任务内开关。
    private nonisolated static func parseFile(url: URL) throws -> ParsedLocalBook {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }
        switch url.pathExtension.lowercased() {
        case "epub":
            return try parseEpub(url: url)
        case "docx":
            return try parseDocx(url: url)
        case "pdf":
            return try parsePdf(url: url)
        case "mobi", "azw3", "azw":
            return try parseMobi(url: url)
        default:
            return try parseTxt(url: url)
        }
    }

    private nonisolated static func parseTxt(url: URL) throws -> ParsedLocalBook {
        let data = try Data(contentsOf: url)
        guard let text = Self.decodeText(data), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalLibraryError.message("读不出文本内容，可能不是 TXT 或编码不受支持")
        }
        let name = url.deletingPathExtension().lastPathComponent
        return ParsedLocalBook(book: Self.makeBook(title: name, text: text))
    }

    private nonisolated static func parseEpub(url: URL) throws -> ParsedLocalBook {
        let data = try Data(contentsOf: url)
        let parsed = try EpubParser.parse(data: data)
        let chapters = parsed.chapters.enumerated().map { offset, entry in
            LocalChapter(index: offset, title: entry.title, content: entry.text)
        }
        let book = LocalBook(
            id: UUID().uuidString,
            title: parsed.title,
            author: parsed.author,
            intro: chapters.first?.content.prefix(120).description ?? "",
            coverFile: nil,
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
        return ParsedLocalBook(book: book, coverData: parsed.coverData)
    }

    private nonisolated static func parseDocx(url: URL) throws -> ParsedLocalBook {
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
            coverFile: nil,
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
        return ParsedLocalBook(book: book, coverData: parsed.cover)
    }

    private nonisolated static func parsePdf(url: URL) throws -> ParsedLocalBook {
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
        let coverImage = document.page(at: 0)?.thumbnail(of: CGSize(width: 480, height: 640), for: .cropBox)
        let fallback = url.deletingPathExtension().lastPathComponent
        let book = LocalBook(
            id: UUID().uuidString,
            title: (title?.isEmpty == false) ? title! : fallback,
            author: author ?? "",
            intro: String(text.prefix(120)),
            coverFile: nil,
            chapters: chapters,
            progressIndex: 0,
            progressChars: 0,
            createdAt: Date().timeIntervalSince1970
        )
        return ParsedLocalBook(book: book, coverImage: coverImage)
    }

    private nonisolated static func parseMobi(url: URL) throws -> ParsedLocalBook {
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
        return ParsedLocalBook(book: book)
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
        // 进度只改内存、节流写盘：阅读中这里每 1.2 秒调一次，
        // 以前每次都在主线程全量编码 + 写盘，书大时会掉帧。
        scheduleProgressSave()
    }

    /// 停顿 0.8 秒后在后台写一次盘；连续阅读时反复推迟，只写最后一次。
    private func scheduleProgressSave() {
        progressSaveTask?.cancel()
        progressSaveTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            let snapshot = books
            let main = libraryFile
            let backup = backupFile
            diskQueue.async {
                Self.writeLibrary(snapshot, main: main, backup: backup)
            }
        }
    }

    func reload() {
        // 先把待写入的进度落盘再读文件，否则会读到旧文件、覆盖内存里的新进度。
        progressSaveTask?.cancel()
        progressSaveTask = nil
        save()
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

    private nonisolated static func makeBook(title: String, text: String) -> LocalBook {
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

    nonisolated static func splitChapters(_ text: String) -> [LocalChapter] {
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

    nonisolated static func decodeText(_ data: Data) -> String? {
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
