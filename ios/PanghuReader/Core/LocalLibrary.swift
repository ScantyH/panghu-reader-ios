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
///
/// PF-10：正文与书目分离存储。`library.json` 是 v2 目录文件，只存书目
/// （章节标题/数量/进度/封面名，正文 content 为空），启动只解码目录；
/// 每本书的章节正文单独存在 `chapters/<bookID>.json`，用时按书懒加载
/// （`fullChapters(for:)`）。旧版 v1 文件（正文全在 library.json 里）
/// 首次启动时在后台迁移，迁移前保留 `library.json.v1-backup` 回滚副本；
/// 迁移失败绝不丢书：内存里继续用旧版全量数据，写盘也走旧格式。
@MainActor
final class LocalLibrary: ObservableObject {
    static let shared = LocalLibrary()

    @Published private(set) var books: [LocalBook] = [] {
        didSet { bookByIDCache = nil }
    }
    @Published private(set) var groups: [String] = []
    /// 上次读取 library.json 失败时的说明（损坏/已从备份恢复），书架用来弹错。
    @Published private(set) var loadError: String?
    /// 上次读取因损坏失败、且内存里没书：save() 必须跳过，
    /// 绝不能用空数组覆盖损坏文件。
    private var corruptLoadFailed = false
    /// 所有写盘操作共用一条串行队列：同步 save() 与后台进度保存不会互相覆盖。
    private let diskQueue = DispatchQueue(label: "panghu.localLibrary.disk", qos: .utility)
    /// 合并写盘的待处理任务：save() 只排队，停顿 0.4 秒后才真正落盘；
    /// 切后台/退出时由 flushPendingSave() 兜底，reload() 保留同步屏障。
    private var pendingSaveTask: Task<Void, Never>?
    /// 内存中已知“上次写入成功”：writeLibraryV2 只在它为真时才刷新备份，
    /// 不再每次全量读回解码当前文件做校验。
    private var lastWriteSucceeded = false
    /// 旧版 v1 文件迁移失败时为真：内存里是全量旧数据，写盘走旧格式，
    /// 下次启动再试迁移，绝不能用剥离正文的目录覆盖旧文件。
    private var migrationFailed = false
    /// bookID -> 本地书的懒建字典：查书不再线性扫全库。
    private var bookByIDCache: [String: LocalBook]?
    /// 最近按书懒加载的章节正文（最多留 3 本），避免每次读章都解码文件。
    private var contentCache: [String: [LocalChapter]] = [:]
    private var contentCacheOrder: [String] = []
    /// 内存里正文被改过、尚未写回章节文件的书（导入/重识别/恢复/更新时记）。
    /// save() 只写目录 + 这些脏书的章节文件，不动其它书的正文文件。
    private var dirtyContentBookIDs = Set<String>()

    /// v2 目录文件：只存书目，章节 content 一律为空。
    private struct LibraryFileV2: Codable {
        var version: Int
        var books: [LocalBook]
    }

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
    private var chaptersFolder: URL { root.appendingPathComponent("chapters", isDirectory: true) }
    /// 迁移前的旧版文件原样副本：迁移失败/新格式读不出时可手动拷回。
    private var v1BackupFile: URL { root.appendingPathComponent("library.json.v1-backup") }

    private init() {
        createFolders()
        groups = UserDefaults.standard.stringArray(forKey: groupsKey) ?? []
        if Self.fileLooksLikeV2(libraryFile) {
            // v2 目录很小（只有书目），同步解码即可，首帧不被正文拖住。
            load()
        } else if FileManager.default.fileExists(atPath: libraryFile.path) {
            // 旧版大文件：首帧先出空态，后台解码 + 迁移，完事再发布书目。
            Task { await migrateInBackground() }
        }
    }

    private func createFolders() {
        try? FileManager.default.createDirectory(at: coversFolder, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: chaptersFolder, withIntermediateDirectories: true)
    }

    // MARK: - 书目 / 正文分离读写

    /// 文件头是不是 v2 目录（`{"version":2,...}`）。只读前 64 字节，不解码。
    private static func fileLooksLikeV2(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 64)) ?? Data()
        for byte in head where byte != 0x20 && byte != 0x0A && byte != 0x0D && byte != 0x09 {
            return byte == UInt8(ascii: "{")
        }
        return false
    }

    /// 文件头是不是合法 JSON（`{` 或 `[`）。备份校验只看文件头，不全量解码。
    private nonisolated static func fileLooksLikeJSON(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 64)) ?? Data()
        for byte in head where byte != 0x20 && byte != 0x0A && byte != 0x0D && byte != 0x09 {
            return byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[")
        }
        return false
    }

    /// 解码书库文件：v2 目录与 v1 全量数组都认。返回（书，是否 v2）。
    private nonisolated static func decodeLibraryFile(_ data: Data) -> (books: [LocalBook], isV2: Bool)? {
        if let v2 = try? JSONDecoder().decode(LibraryFileV2.self, from: data) {
            return (v2.books, true)
        }
        if let list = try? JSONDecoder().decode([LocalBook].self, from: data) {
            return (list, false)
        }
        return nil
    }

    private nonisolated static func stripped(_ book: LocalBook) -> LocalBook {
        var copy = book
        copy.chapters = book.chapters.map { LocalChapter(index: $0.index, title: $0.title, content: "") }
        return copy
    }

    private nonisolated static func safeChapterFileName(_ bookID: String) -> String {
        let kept = bookID.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
        let name = String(String.UnicodeScalarView(kept))
        return name.isEmpty ? "book" : name
    }

    /// 后台迁移：解码旧版大文件 → 写 v2 目录 + 按书分文件 → 回主线程发布。
    /// 任一步失败都保留旧文件原样，内存里用旧版全量数据兜底，不丢书。
    private func migrateInBackground() async {
        let main = libraryFile
        let backup = backupFile
        let chaptersDir = chaptersFolder
        let v1Backup = v1BackupFile
        enum Outcome {
            case migrated([LocalBook])
            case alreadyV2([LocalBook])
            case failedFull([LocalBook])
            case failed
        }
        let outcome = await Task.detached(priority: .userInitiated) { () -> Outcome in
            guard let data = try? Data(contentsOf: main),
                  let decoded = Self.decodeLibraryFile(data) else { return .failed }
            if decoded.isV2 { return .alreadyV2(decoded.books) }
            // 先留一份旧文件原样副本，再写新格式；写失败时旧文件还在。
            try? FileManager.default.removeItem(at: v1Backup)
            try? FileManager.default.copyItem(at: main, to: v1Backup)
            let dirty = Set(decoded.books.map(\.id))
            let ok = Self.writeLibraryV2(
                decoded.books, main: main, backup: backup,
                chaptersDir: chaptersDir, dirtyIDs: dirty, lastWriteOK: true
            )
            if ok { return .migrated(decoded.books.map { Self.stripped($0) }) }
            return .failedFull(decoded.books)
        }.value
        switch outcome {
        case .migrated(let list):
            books = list
            lastWriteSucceeded = true
        case .alreadyV2(let list):
            books = list
            lastWriteSucceeded = true
        case .failedFull(let list):
            books = list
            migrationFailed = true
        case .failed:
            load()
        }
    }

    /// 按书懒加载章节正文：内存里已有全量就直接用，否则读该书的章节文件。
    /// 目录里的书只有标题，content 为空，不代表书没内容。
    func fullChapters(for bookID: String) -> [LocalChapter] {
        if let book = books.first(where: { $0.id == bookID }),
           book.chapters.contains(where: { !$0.content.isEmpty }) {
            return book.chapters
        }
        if let cached = contentCache[bookID] { return cached }
        let url = chaptersFolder.appendingPathComponent(Self.safeChapterFileName(bookID) + ".json")
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([LocalChapter].self, from: data) else {
            return books.first(where: { $0.id == bookID })?.chapters ?? []
        }
        cacheContent(bookID: bookID, chapters: list)
        return list
    }

    private func cacheContent(bookID: String, chapters: [LocalChapter]) {
        if contentCache[bookID] == nil {
            contentCacheOrder.append(bookID)
            while contentCacheOrder.count > 3, let oldest = contentCacheOrder.first {
                contentCacheOrder.removeFirst()
                contentCache.removeValue(forKey: oldest)
            }
        }
        contentCache[bookID] = chapters
    }

    /// 返回带完整正文的书（标题/进度等不变，只补 chapters 的 content）。
    func fullBook(_ book: LocalBook) -> LocalBook {
        var copy = book
        let full = fullChapters(for: book.id)
        if !full.isEmpty { copy.chapters = full }
        return copy
    }

    /// 字典查表取书（懒建，随 books 变化失效），替代线性扫全库。
    func book(byID id: String) -> LocalBook? {
        if bookByIDCache == nil {
            bookByIDCache = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        }
        return bookByIDCache?[id]
    }

    private func load() {
        loadError = nil
        corruptLoadFailed = false
        migrationFailed = false
        guard FileManager.default.fileExists(atPath: libraryFile.path) else {
            // 还没有书库文件（首次启动）：不是损坏，内存保持原样。
            return
        }
        if let data = try? Data(contentsOf: libraryFile),
           let decoded = Self.decodeLibraryFile(data) {
            if decoded.isV2 {
                // v2 目录只有书目，解码量小；正文按书懒加载。
                books = decoded.books
                lastWriteSucceeded = true
                return
            }
            // 旧版全量文件（reload 路径）：同步迁移，失败则内存用全量兜底。
            try? FileManager.default.removeItem(at: v1BackupFile)
            try? FileManager.default.copyItem(at: libraryFile, to: v1BackupFile)
            let dirty = Set(decoded.books.map(\.id))
            if Self.writeLibraryV2(
                decoded.books, main: libraryFile, backup: backupFile,
                chaptersDir: chaptersFolder, dirtyIDs: dirty, lastWriteOK: true
            ) {
                books = decoded.books.map { Self.stripped($0) }
                lastWriteSucceeded = true
                return
            }
            books = decoded.books
            migrationFailed = true
            return
        }
        // 主文件损坏：先把损坏文件另存，再试备份；内存里已有的书一律保留，
        // 绝不能像以前那样直接 books = []。
        preserveCorruptCopy()
        if let backupData = try? Data(contentsOf: backupFile),
           let decoded = Self.decodeLibraryFile(backupData) {
            if decoded.isV2 {
                books = decoded.books
            } else if Self.writeLibraryV2(
                decoded.books, main: libraryFile, backup: backupFile,
                chaptersDir: chaptersFolder,
                dirtyIDs: Set(decoded.books.map(\.id)), lastWriteOK: false
            ) {
                // 备份是旧版全量：恢复后顺手迁成 v2（主文件已损坏，写新文件无风险）。
                books = decoded.books.map { Self.stripped($0) }
                lastWriteSucceeded = true
            } else {
                books = decoded.books
                migrationFailed = true
            }
            loadError = "本地书库主文件已损坏，已从备份恢复 \(books.count) 本；损坏文件已另存，请检查书是否齐全。"
            return
        }
        loadError = "本地书库文件已损坏，书暂时无法读取；损坏文件已另存（library.json.corrupt-*），请勿删除。"
        // 内存为空时绝不能让接下来的 save() 用空数组覆盖损坏文件。
        corruptLoadFailed = books.isEmpty
    }

    /// 合并写盘：只排队，停顿 0.4 秒后真正落盘；连续调用只写最后一次。
    /// 进度保存也走这里（原来 0.8 秒节流的独立任务已合并进来），
    /// 全库只有这一条写盘路径，不会出现旧快照覆盖新数据。
    private func save() {
        // 上次读取因损坏失败、且内存里没书：跳过写盘，等用户处理。
        guard !(corruptLoadFailed && books.isEmpty) else { return }
        pendingSaveTask?.cancel()
        pendingSaveTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            saveSync()
        }
    }

    /// 立即把待写入的落盘（同步屏障）：切后台/退出时与 reload() 用。
    func flushPendingSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        saveSync()
    }

    /// 同步写盘：目录 + 脏书的章节文件都在磁盘队列上串行写。
    private func saveSync() {
        guard !(corruptLoadFailed && books.isEmpty) else { return }
        let snapshot = books
        let dirty = dirtyContentBookIDs
        let main = libraryFile
        let backup = backupFile
        let chaptersDir = chaptersFolder
        if migrationFailed {
            // 旧格式兜底：沿用旧的全量写盘（自带全量解码备份校验）。
            diskQueue.sync {
                Self.writeLibrary(snapshot, main: main, backup: backup)
            }
            lastWriteSucceeded = true
        } else {
            let ok = diskQueue.sync {
                Self.writeLibraryV2(
                    snapshot, main: main, backup: backup,
                    chaptersDir: chaptersDir, dirtyIDs: dirty, lastWriteOK: lastWriteSucceeded
                )
            }
            if ok {
                dirtyContentBookIDs.subtract(dirty)
                lastWriteSucceeded = true
            }
        }
        corruptLoadFailed = false
    }

    /// 写盘前先备份：只有当前主文件还能正常解码时才刷新备份，
    /// 损坏的主文件绝不能覆盖掉好的备份。
    /// 旧格式专用（仅迁移失败兜底时用）：保留原来的全量解码校验。
    static func writeLibrary(_ books: [LocalBook], main: URL, backup: URL) {
        if let current = try? Data(contentsOf: main),
           (try? JSONDecoder().decode([LocalBook].self, from: current)) != nil {
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: main, to: backup)
        }
        guard let data = try? JSONEncoder().encode(books) else { return }
        try? data.write(to: main, options: .atomic)
    }

    /// v2 写盘：先写脏书的章节文件，再写只含书目的目录。
    /// 备份校验只看文件头 + 内存中“上次写入成功”标记，不再每次全量解码。
    /// 目录写失败时旧目录仍指向已写好的章节文件，不丢书。
    @discardableResult
    nonisolated static func writeLibraryV2(
        _ books: [LocalBook], main: URL, backup: URL,
        chaptersDir: URL, dirtyIDs: Set<String>, lastWriteOK: Bool
    ) -> Bool {
        if lastWriteOK, fileLooksLikeJSON(main) {
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: main, to: backup)
        }
        try? FileManager.default.createDirectory(at: chaptersDir, withIntermediateDirectories: true)
        for book in books where dirtyIDs.contains(book.id) {
            let target = chaptersDir.appendingPathComponent(safeChapterFileName(book.id) + ".json")
            if book.chapters.contains(where: { !$0.content.isEmpty }) {
                if let data = try? JSONEncoder().encode(book.chapters) {
                    try? data.write(to: target, options: .atomic)
                }
            }
            // 空正文不删已有章节文件：没有任何合法「清空正文」操作，
            // 删分支只会误伤（空正文老备份恢复曾清掉本机正文）。
        }
        let catalog = LibraryFileV2(version: 2, books: books.map { stripped($0) })
        guard let data = try? JSONEncoder().encode(catalog) else { return false }
        do {
            try data.write(to: main, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// 把损坏的主文件另存一份（library.json.corrupt-<时间>），只留最近 3 份。
    private func preserveCorruptCopy() {
        let target = root.appendingPathComponent("library.json.corrupt-\(SharedDateFormatters.fileTimestamp())")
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
        // 自动分组：新导入的书按规则归组（只对新书；手动移组不受影响）。
        if let name = ShelfGroupRuleStore.shared.targetGroupName(
            for: book.ruleSubject, groups: groups, scope: "local") {
            book.group = name
        }
        books.insert(book, at: 0)
        dirtyContentBookIDs.insert(book.id)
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
        // 目录里的章节只有标题：重识别必须先按书读回完整正文。
        let full = fullBook(book)
        let oldCount = full.chapters.count
        let text = full.chapters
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

        var updated = full
        updated.chapters = chapters
        updated.progressIndex = index
        updated.progressChars = 0
        updated.progressParagraph = nil
        if let position = books.firstIndex(where: { $0.id == book.id }) {
            books[position] = updated
            dirtyContentBookIDs.insert(book.id)
            save()
        }
        return (updated, oldCount, chapters.count)
    }

    func delete(_ book: LocalBook) {
        books.removeAll { $0.id == book.id }
        if let cover = book.coverFile {
            try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent(cover))
        }
        try? FileManager.default.removeItem(
            at: chaptersFolder.appendingPathComponent(Self.safeChapterFileName(book.id) + ".json"))
        contentCache.removeValue(forKey: book.id)
        dirtyContentBookIDs.remove(book.id)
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
        // 节流与 save() 的 0.4 秒合并窗口共用一条写盘路径。
        save()
    }

    func reload() {
        // 先把待写入的进度落盘再读文件，否则会读到旧文件、覆盖内存里的新进度。
        // 这里保留同步屏障：落盘 + 读盘都完成后才返回。
        flushPendingSave()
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
        var incoming = book
        let existing = books[position]
        if incoming.chapters.allSatisfy({ $0.content.isEmpty }),
           existing.chapters.contains(where: { !$0.content.isEmpty }) {
            // 编辑页传回的书只有标题：保留内存里已有的完整正文。
            incoming.chapters = existing.chapters
        } else if incoming.chapters.contains(where: { !$0.content.isEmpty }) {
            dirtyContentBookIDs.insert(book.id)
        }
        books[position] = incoming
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
        // 只把带正文的书记脏落盘；备份里正文为空的书（老备份缺陷）
        // 不记脏，保留本机已有章节文件，恢复不清空正文。
        // 不在新书库里的旧章节文件清掉，避免占空间。
        dirtyContentBookIDs = Set(newBooks.filter { book in
            book.chapters.contains { !$0.content.isEmpty }
        }.map(\.id))
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: chaptersFolder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            let alive = Set(newBooks.map { Self.safeChapterFileName($0.id) + ".json" })
            for url in urls where !alive.contains(url.lastPathComponent) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        contentCache.removeAll()
        contentCacheOrder.removeAll()
        flushPendingSave()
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
