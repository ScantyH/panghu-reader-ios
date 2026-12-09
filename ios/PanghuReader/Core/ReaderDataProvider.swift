import Foundation

enum CommentFetchPriority: Int, Comparable {
    case preload = 0
    case allComments = 1
    case current = 2

    static func < (lhs: CommentFetchPriority, rhs: CommentFetchPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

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
    /// 评论缓存的来源身份：provider 类型、书源/线路、后端地址与书籍共同决定。
    /// 本地、后端、本地文件即使 bookUrl 相同也不能共用 DP/讨论/面板缓存。
    var commentCacheIdentity: String { get }
    /// 本地首屏 HTML 没有楼中楼数据时为 false，UI 不展示可点的空回复入口。
    var supportsCommentReplies: Bool { get }

    func chapters() async throws -> [Chapter]
    /// CT-B05：绕过后端目录缓存强制重抓（目录页下拉刷新、后台目录复核时用）。
    /// 默认实现就是 chapters()，后端模式见 BackendReaderDataProvider。
    func refreshChapters() async throws -> [Chapter]
    func content(index: Int, convert: String?) async throws -> String
    func progress() async -> Progress?
    func saveProgress(index: Int, position: Int, chapterTitle: String) async
    func saveReadingTime(seconds: Int, chapters: Int) async
    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws

    func chapterNotes() async throws -> [ChapterNote]
    func saveChapterNote(chapterIndex: Int, quote: String, note: String) async throws -> ChapterNote
    func deleteChapterNote(id: String) async throws

    func paragraphComments(index: Int) async throws -> DpCommentsResult
    /// 整章热评批量拉取（后端模式）：一次请求带回全部段的热评首条。
    /// 默认实现抛错，调用方回退到逐段拉取；本地书源没有批量接口，走默认实现。
    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult
    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult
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

extension ReaderDataProvider {
    func refreshChapters() async throws -> [Chapter] {
        try await chapters()
    }

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult {
        throw ReaderProviderError.unsupported
    }

    /// 兼容既有调用点的默认不强制刷新；需要绕过 raw 面板缓存时显式传 true。
    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?) async throws -> DpPanelResult {
        try await paragraphCommentPanel(
            index: index, paragraph: paragraph, offset: offset, limit: limit,
            tab: tab, sort: sort, panelURLHint: panelURLHint,
            forceRefresh: false, priority: .current
        )
    }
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
    case unsupported

    var errorDescription: String? {
        switch self {
        case .needKey: return "这个书源需要密钥，请到书源管理填写后再阅读"
        case .unsupported: return "当前书源不支持这个操作"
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
    let supportsCommentReplies = true
    private var sourceLineURL = ""

    var commentCacheIdentity: String {
        "server|\(client.baseURL.absoluteString)|\(book.origin)|\(book.bookUrl)|\(sourceLineURL)"
    }

    init(book: Book, client: APIClient) {
        self.book = book
        self.client = client
    }

    func chapters() async throws -> [Chapter] {
        do {
            return try await client.chapters(book: book)
        } catch let error as APIError where book.isLocalUpload
            && error.message.contains("书源不存在") {
            // 本地上传书：服务端目录缓存丢了（比如清过本书缓存），getChapterList
            // 会拿 local:// 去建书源规则引擎，必然报“书源不存在”；改走服务端
            // 本地重识别（与后端 chapter-title.js 同规则），再取一次目录。
            _ = try await client.reparseBookToc(bookUrl: book.bookUrl)
            return try await client.chapters(book: book)
        }
    }

    func refreshChapters() async throws -> [Chapter] {
        if book.isLocalUpload {
            // 本地书的目录只来自本地文件，不会像书源那样新增章节；
            // refresh=true 会让后端跳过缓存、拿 local:// 去建书源规则引擎，
            // 本地书永远走不通，所以直接取缓存目录，不重识别。
            return try await client.chapters(book: book)
        }
        return try await client.chapters(book: book, refresh: true)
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

    /// 已知的服务端时间（毫秒，取自最近一次进度回包的 updatedAt）。
    /// 服务端拒写“clientUpdatedAt <= 已存时间”的旧写入；设备时钟比服务端慢时，
    /// 直接用设备时间会一直被拒。这里按 Lamport 时钟发 max(设备时间, 服务端时间 + 1)：
    /// 被拒一次后就学到了服务端时间，下一次写一定能通过。
    private var lastKnownServerTimeMs = 0
    /// 最近一次已提示的拒写（位置 + 时间）：同一服务端位置只提示一次。
    private var lastRejectionNotice: (index: Int, position: Int, at: Date)?

    func saveProgress(index: Int, position: Int, chapterTitle: String) async {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let stamp = max(nowMs, lastKnownServerTimeMs + 1)
        do {
            let result = try await client.saveProgress(
                book: book,
                index: index,
                position: position,
                chapterTitle: chapterTitle,
                clientUpdatedAt: stamp
            )
            if result.updatedAt > 0 {
                lastKnownServerTimeMs = max(lastKnownServerTimeMs, result.updatedAt)
            }
            if result.accepted == false {
                noteRejectedProgress(result)
            }
        } catch {
            // 阅读中频繁保存，失败不打断阅读；只记一条诊断。
            Diagnostics.shared.record("SYNC", "保存进度失败：\(error.localizedDescription)")
        }
    }

    /// 服务端拒写了本次进度：被拒的回包里带的是服务端权威位置，
    /// 发通知让阅读器直接采用它；同一位置 2 分钟内只提示一次。
    private func noteRejectedProgress(_ progress: Progress) {
        if let last = lastRejectionNotice,
           last.index == progress.index, last.position == progress.position,
           Date().timeIntervalSince(last.at) < 120 {
            return
        }
        lastRejectionNotice = (progress.index, progress.position, Date())
        Diagnostics.shared.record(
            "SYNC",
            "进度被服务端拒绝，已采用服务端位置 index=\(progress.index) pos=\(progress.position)"
        )
        NotificationCenter.default.post(name: .phProgressRejected, object: progress)
    }

    func saveReadingTime(seconds: Int, chapters: Int) async {
        try? await client.saveReadingTime(bookUrl: book.bookUrl, seconds: seconds, chapters: chapters)
    }

    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws {
        try await client.saveBookmark(book: book, index: index, title: title, paragraph: paragraph, excerpt: excerpt)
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

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult {
        try await client.chapterHotComments(book: book, index: index, paragraphs: paragraphs, limit: limit)
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult {
        _ = forceRefresh
        _ = priority // 后端面板本身不走本地 raw 缓存，强制刷新由调用方清展示缓存。
        return try await client.paragraphCommentPanel(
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
        let result = try await client.sourceLines(url: book.origin)
        sourceLineURL = result.current
        return result
    }

    func setSourceLine(_ lineURL: String) async throws {
        try await client.setSourceLine(url: book.origin, lineURL: lineURL)
        sourceLineURL = lineURL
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
        sourceLineURL = ""
        return switched
    }

    func readerWebURL() -> URL? {
        client.readerWebURL(book: book)
    }
}
