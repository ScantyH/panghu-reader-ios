import Foundation

/// 导入到本机的 TXT / EPUB / DOCX / MOBI / AZW3 / PDF 书。
/// 正文和目录来自 `LocalLibrary`，阅读界面与后端/本地书源网络书共用 `ReaderView`。
@MainActor
final class LocalFileReaderDataProvider: ReaderDataProvider {
    private let bookID: String
    private var cachedBook: LocalBook
    private let bookmarkStore: LocalBookmarksStore

    private(set) var book: Book

    let kind: ReaderProviderKind = .local
    let supportsRemoteProgress = false
    let supportsSourceLines = false
    let hasNativeComments = false
    let commentsUnavailableMessage = "该书为本地文件，不支持段评/本章说：本地文件没有对应书源，没有评论数据"
    /// 优化6：本地文件评论能力明确标不支持，界面显示原因，
    /// 不用空列表冒充「本章还没有段评」。
    let commentCapabilityState: SourceCapabilityState = .unsupported
    let commentsUnsupportedReason: String? = LocalFileCapability.commentReason
    let supportsCommentReplies = false
    var commentCacheIdentity: String { "local-file|\(bookID)|\(book.bookUrl)" }

    private var notesKey: String { "local.file.notes.\(bookID)" }

    static func makeBook(for localBook: LocalBook) -> Book {
        ShelfBridge.book(from: localBook, groupIdByName: [:])
    }

    init(localBook: LocalBook) {
        self.bookID = localBook.id
        self.cachedBook = LocalLibrary.shared.book(byID: localBook.id) ?? localBook
        self.bookmarkStore = LocalBookmarksStore.shared
        self.book = Self.makeBook(for: localBook)
        syncBookProgress()
    }

    // MARK: - 目录 / 正文

    func chapters() async throws -> [Chapter] {
        let latest = LocalLibrary.shared.book(byID: bookID) ?? cachedBook
        cachedBook = latest
        let list = latest.chapters.enumerated().map { offset, chapter in
            Chapter(index: offset, title: chapter.title, url: "")
        }
        guard !list.isEmpty else { throw LocalFileReaderError.emptyBook }
        book.totalChapterNum = list.count
        return list
    }

    func content(index: Int, convert: String?) async throws -> String {
        // PF-10：目录里的书只有标题，正文按书从章节文件懒加载。
        let chapters = LocalLibrary.shared.fullChapters(for: bookID)
        guard chapters.indices.contains(index) else {
            throw LocalFileReaderError.missingChapter
        }
        return convertText(chapters[index].content, mode: convert)
    }

    // MARK: - 进度

    func progress() async -> Progress? {
        let latest = LocalLibrary.shared.book(byID: bookID) ?? cachedBook
        let index = min(max(0, latest.progressIndex), max(0, latest.chapters.count - 1))
        let chapters = LocalLibrary.shared.fullChapters(for: bookID)
        let text = chapters.indices.contains(index) ? chapters[index].content : ""
        let position: Int
        if latest.progressChars > 0 {
            position = latest.progressChars
        } else {
            position = Self.characterOffset(
                forParagraph: latest.progressParagraph ?? 0,
                in: text
            )
        }
        return Progress(
            bookUrl: book.bookUrl,
            index: index,
            position: max(0, position),
            chapterTitle: latest.chapters.indices.contains(index) ? latest.chapters[index].title : "",
            // 问题1：毫秒口径 + 真实最近阅读时间。旧版写秒
            // 且冒充当前时间，与基准毫秒时间戳比恒为旧、
            // 纠偏永不触发，恢复目标与记录对不上无从核对。
            updatedAt: Int((latest.lastReadAt ?? 0) * 1000),
            device: "app:ios-localfile",
            accepted: true
        )
    }

    func saveProgress(index: Int, position: Int, chapterTitle: String) async {
        let latest = LocalLibrary.shared.book(byID: bookID) ?? cachedBook
        let chapters = LocalLibrary.shared.fullChapters(for: bookID)
        let text = chapters.indices.contains(index) ? chapters[index].content : ""
        let paragraph = Self.paragraphIndex(for: position, in: text)
        LocalLibrary.shared.saveProgress(
            bookID,
            index: index,
            chars: max(0, position),
            paragraph: paragraph
        )
        cachedBook = LocalLibrary.shared.books.first(where: { $0.id == bookID }) ?? latest
        book.durChapterIndex = index
        book.durChapterPos = max(0, position)
        book.durChapterTitle = chapterTitle
        book.totalChapterNum = cachedBook.chapters.count
    }

    func saveReadingTime(seconds: Int, chapters: Int) async {
        guard seconds > 0 else { return }
        let defaults = UserDefaults.standard
        let key = "local.file.readingSeconds.\(bookID)"
        defaults.set(defaults.integer(forKey: key) + seconds, forKey: key)
    }

    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws {
        bookmarkStore.add(LocalBookmark(
            id: UUID().uuidString,
            bookID: bookID,
            chapterIndex: index,
            chapterTitle: title,
            paragraph: paragraph,
            excerpt: excerpt,
            createdAt: Date().timeIntervalSince1970
        ))
    }

    // MARK: - 笔记

    /// PF-41：笔记内存缓存，读盘只做一次，增删后随 saveNotes 更新。
    private var notesCache: [ChapterNote]?

    func chapterNotes() async throws -> [ChapterNote] {
        if let cached = notesCache { return cached }
        if let data = UserDefaults.standard.data(forKey: notesKey),
           let list = try? JSONDecoder().decode([ChapterNote].self, from: data) {
            notesCache = list
            return list
        }
        return []
    }

    func saveChapterNote(chapterIndex: Int, quote: String, note: String) async throws -> ChapterNote {
        var list = (try? await chapterNotes()) ?? []
        let item = ChapterNote(chapterIndex: chapterIndex, quote: quote, note: note)
        list.insert(item, at: 0)
        saveNotes(list)
        return item
    }

    func deleteChapterNote(id: String) async throws {
        var list = (try? await chapterNotes()) ?? []
        list.removeAll { $0.id == id }
        saveNotes(list)
    }

    private func saveNotes(_ list: [ChapterNote]) {
        notesCache = list
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: notesKey)
    }

    // MARK: - 段评

    func paragraphComments(index: Int) async throws -> DpCommentsResult {
        DpCommentsResult(markers: [], cards: [])
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult {
        // 优化6：明确标 unsupported，不用空结果冒充「共 0 条」。
        DpPanelResult(limit: limit, unavailableReason: "unsupported")
    }

    func commentReplies(index: Int, paragraph: Int, rootReviewId: String, page: Int) async throws -> DpRepliesResult {
        DpRepliesResult()
    }

    func mediaURL(_ src: String) -> URL? {
        guard !src.isEmpty else { return nil }
        if src.hasPrefix("//") { return URL(string: "https:" + src) }
        return URL(string: src)
    }

    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        nil
    }

    // MARK: - 换源

    func sourceLines() async throws -> SourceLinesResult? { nil }

    func setSourceLine(_ lineURL: String) async throws {
        throw LocalFileReaderError.unsupported
    }

    func availableSources() async throws -> [SwitchCandidate] { [] }

    func switchSource(_ candidate: SwitchCandidate) async throws -> Book {
        throw LocalFileReaderError.unsupported
    }

    func readerWebURL() -> URL? { nil }

    // MARK: - 辅助

    private func syncBookProgress() {
        let latest = LocalLibrary.shared.book(byID: bookID) ?? cachedBook
        book.durChapterIndex = max(0, latest.progressIndex)
        book.durChapterPos = max(0, latest.progressChars)
        book.totalChapterNum = latest.chapters.count
        if latest.chapters.indices.contains(book.durChapterIndex) {
            book.durChapterTitle = latest.chapters[book.durChapterIndex].title
        }
        book.latestChapterTitle = latest.chapters.last?.title ?? ""
    }

    nonisolated private static func paragraphs(from text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    nonisolated static func characterOffset(forParagraph paragraph: Int, in text: String) -> Int {
        paragraphs(from: text).prefix(max(0, paragraph)).reduce(0) { $0 + $1.count }
    }

    nonisolated static func paragraphIndex(for position: Int, in text: String) -> Int {
        let list = paragraphs(from: text)
        guard !list.isEmpty else { return 0 }
        var accumulated = 0
        for (index, paragraph) in list.enumerated() {
            accumulated += paragraph.count
            if accumulated >= position { return index }
        }
        return max(0, list.count - 1)
    }

    private func convertText(_ text: String, mode: String?) -> String {
        guard let mode, !mode.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, (mode == "tw" ? "Hans-Hant" : "Hant-Hans") as CFString, false)
        return mutable as String
    }
}

enum LocalFileReaderError: LocalizedError {
    case emptyBook
    case missingChapter
    case unsupported

    var errorDescription: String? {
        switch self {
        case .emptyBook: return "这本书没有可阅读的章节"
        case .missingChapter: return "找不到这一章"
        case .unsupported: return "本地文件不支持这个操作"
        }
    }
}
