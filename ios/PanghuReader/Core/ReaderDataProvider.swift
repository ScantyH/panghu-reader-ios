import Foundation

/// 阅读器的数据来源。后端模式和本地书源模式共用同一套 `ReaderView`，
/// 差异全部收敛在这里：章节、正文、进度、书签、笔记、段评、换源。
@MainActor
protocol ReaderDataProvider: AnyObject {
    var kind: ReaderProviderKind { get }
    var book: Book { get }
    /// 后端有跨设备进度推送 / 轮询；本地书源没有。
    var supportsRemoteProgress: Bool { get }
    /// 后端书源有线路检测；本地书源没有。
    var supportsSourceLines: Bool { get }
    /// 后端能直接返回原生段评；本地书源通常只有段评网页。
    var hasNativeComments: Bool { get }
    var commentsUnavailableMessage: String { get }

    func chapters() async throws -> [Chapter]
    func content(index: Int, convert: String?) async throws -> String
    func progress() async -> Progress?
    func saveProgress(index: Int, position: Int, chapterTitle: String) async
    func saveReadingTime(seconds: Int, chapters: Int) async
    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws

    func chapterNotes() async throws -> [ChapterNote]
    func saveChapterNote(chapterIndex: Int, quote: String, note: String) async throws -> ChapterNote
    func deleteChapterNote(id: String) async throws

    func paragraphComments(index: Int) async throws -> DpCommentsResult
    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?) async throws -> DpPanelResult
    func commentReplies(index: Int, paragraph: Int, rootReviewId: String, page: Int) async throws -> DpRepliesResult
    func mediaURL(_ src: String) -> URL?
    func dpPageURL(panelURL: String, theme: String, background: String) -> URL?

    func sourceLines() async throws -> SourceLinesResult?
    func setSourceLine(_ lineURL: String) async throws
    func availableSources() async throws -> [SwitchCandidate]
    func switchSource(_ candidate: SwitchCandidate) async throws -> Book
    func readerWebURL() -> URL?
}

enum ReaderProviderKind: Equatable {
    case server
    case local
}

enum ReaderKeyPrompt {
    static func isPrompt(_ text: String) -> Bool {
        let compact = text
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
        if compact.contains("请先登录书源密钥") { return true }
        if compact.contains("需要先填写书源密钥") { return true }
        return compact.contains("登录") && compact.contains("书源密钥")
    }
}

enum ReaderProviderError: LocalizedError {
    case needKey

    var errorDescription: String? {
        switch self {
        case .needKey: return "这个书源需要密钥，请到书源管理填写后再阅读"
        }
    }
}

/// 后端模式：现有 `APIClient` 的薄封装。
@MainActor
final class BackendReaderDataProvider: ReaderDataProvider {
    private let client: APIClient
    private(set) var book: Book

    let kind: ReaderProviderKind = .server
    let supportsRemoteProgress = true
    let supportsSourceLines = true
    let hasNativeComments = true
    let commentsUnavailableMessage = "没有取到段评内容"

    init(book: Book, client: APIClient) {
        self.book = book
        self.client = client
    }

    func chapters() async throws -> [Chapter] {
        try await client.chapters(book: book)
    }

    func content(index: Int, convert: String?) async throws -> String {
        var text = try await client.content(book: book, index: index, convert: convert)
        // 服务端可能缓存了“请先登录书源密钥”的占位正文。清掉该书缓存并重试，
        // 避免密钥已经配好、第一章仍一直显示占位提示。
        if ReaderKeyPrompt.isPrompt(text) {
            try? await client.deleteBookCache(bookUrl: book.bookUrl)
            try? await Task.sleep(nanoseconds: 500_000_000)
            text = try await client.content(book: book, index: index, convert: convert)
            if ReaderKeyPrompt.isPrompt(text) {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                text = try await client.content(book: book, index: index, convert: convert)
            }
        }
        if ReaderKeyPrompt.isPrompt(text) {
            throw ReaderProviderError.needKey
        }
        return text
    }

    func progress() async -> Progress? {
        try? await client.bookProgress(book: book)
    }

    func saveProgress(index: Int, position: Int, chapterTitle: String) async {
        _ = try? await client.saveProgress(
            book: book,
            index: index,
            position: position,
            chapterTitle: chapterTitle
        )
    }

    func saveReadingTime(seconds: Int, chapters: Int) async {
        try? await client.saveReadingTime(bookUrl: book.bookUrl, seconds: seconds, chapters: chapters)
    }

    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws {
        try await client.saveBookmark(book: book, index: index, title: title)
    }

    func chapterNotes() async throws -> [ChapterNote] {
        try await client.chapterNotes(bookUrl: book.bookUrl)
    }

    func saveChapterNote(chapterIndex: Int, quote: String, note: String) async throws -> ChapterNote {
        try await client.saveChapterNote(
            bookUrl: book.bookUrl,
            chapterIndex: chapterIndex,
            quote: quote,
            note: note
        )
    }

    func deleteChapterNote(id: String) async throws {
        try await client.deleteChapterNote(bookUrl: book.bookUrl, id: id)
    }

    func paragraphComments(index: Int) async throws -> DpCommentsResult {
        try await client.paragraphComments(book: book, index: index)
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?) async throws -> DpPanelResult {
        try await client.paragraphCommentPanel(
            book: book,
            index: index,
            paragraph: paragraph,
            offset: offset,
            limit: limit,
            tab: tab,
            sort: sort
        )
    }

    func commentReplies(index: Int, paragraph: Int, rootReviewId: String, page: Int) async throws -> DpRepliesResult {
        try await client.commentReplies(
            book: book,
            index: index,
            paragraph: paragraph,
            rootReviewId: rootReviewId,
            page: page
        )
    }

    func mediaURL(_ src: String) -> URL? {
        client.mediaURL(src)
    }

    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        client.dpPageURL(panelURL: panelURL, theme: theme, background: background)
    }

    func sourceLines() async throws -> SourceLinesResult? {
        guard !book.origin.isEmpty, !book.origin.hasPrefix("local://") else { return nil }
        return try await client.sourceLines(url: book.origin)
    }

    func setSourceLine(_ lineURL: String) async throws {
        try await client.setSourceLine(url: book.origin, lineURL: lineURL)
    }

    func availableSources() async throws -> [SwitchCandidate] {
        try await client.availableSources(name: book.name, author: book.author, origin: book.origin)
    }

    func switchSource(_ candidate: SwitchCandidate) async throws -> Book {
        let switched = try await client.switchSource(
            bookUrl: book.bookUrl,
            newUrl: candidate.bookUrl,
            bookSourceUrl: candidate.origin
        )
        book = switched
        return switched
    }

    func readerWebURL() -> URL? {
        client.readerWebURL(book: book)
    }
}
