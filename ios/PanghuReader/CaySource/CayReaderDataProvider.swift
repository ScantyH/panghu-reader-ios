import Foundation

/// 把 Cay Source v1 书源接进胖虎的 `ReaderDataProvider`：
/// 阅读器（`ReaderView`）、段评气泡、段评面板、本章说、作者说、楼中楼全部复用现有 UI，
/// 差异只在数据侧——这里用 `CaySourceEngine` 执行 `.cay` 的 Operation / comments。
@MainActor
final class CayReaderDataProvider: ReaderDataProvider {

    let kind: ReaderProviderKind = .local
    private(set) var book: Book
    let source: CayBookSource
    let bookMeta: CayBookMeta
    private let engine: CaySourceEngine
    private let defaults = UserDefaults.standard

    private var cachedChapters: [Chapter] = []
    private var chapterMetas: [CayChapterMeta] = []
    private var loadedChapters = false

    init(source: CayBookSource, bookMeta: CayBookMeta) {
        self.source = source
        self.bookMeta = bookMeta
        self.engine = CaySourceEngine(source: source)
        let url = CayReaderDataProvider.bookURL(sourceId: source.id, bookId: bookMeta.id)
        self.book = Book(
            bookUrl: url,
            name: bookMeta.name,
            author: bookMeta.author,
            kind: bookMeta.kind,
            intro: bookMeta.intro,
            coverUrl: bookMeta.cover,
            origin: source.id,
            originName: source.name,
            tocUrl: bookMeta.url,
            totalChapterNum: 0,
            latestChapterTitle: bookMeta.lastChapter
        )
        syncProgress()
    }

    static func bookURL(sourceId: String, bookId: String) -> String {
        "cay://\(sourceId)/\(bookId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? bookId)"
    }

    // MARK: - 能力

    var supportsRemoteProgress: Bool { false }
    var supportsSourceLines: Bool { false }
    var hasNativeComments: Bool { engine.supportsComments }
    var commentsUnavailableMessage: String { "这个书源没有声明 comments（段评/本章说/作者说）配置" }
    var commentCapabilityState: SourceCapabilityState {
        engine.supportsComments ? .supported : .unsupported
    }
    var commentsUnsupportedReason: String? {
        engine.supportsComments ? nil : commentsUnavailableMessage
    }
    var commentCacheIdentity: String { "cay|\(source.id)|\(bookMeta.id)" }
    var supportsCommentReplies: Bool { engine.hasReplies }
    var supportsChapterInteraction: Bool { engine.hasChapter || engine.hasAuthorNote }

    // MARK: - 目录 / 正文

    func chapters() async throws -> [Chapter] {
        try await loadChapterMetas()
        return cachedChapters
    }

    func refreshChapters() async throws -> [Chapter] {
        loadedChapters = false
        return try await chapters()
    }

    @discardableResult
    private func loadChapterMetas() async throws -> [CayChapterMeta] {
        if loadedChapters { return chapterMetas }
        let metas = try await engine.toc(book: bookMeta)
        chapterMetas = metas
        cachedChapters = metas.enumerated().map { index, meta in
            Chapter(index: index, title: meta.title, url: meta.id)
        }
        book.totalChapterNum = cachedChapters.count
        book.latestChapterTitle = cachedChapters.last?.title ?? book.latestChapterTitle
        loadedChapters = true
        return metas
    }

    private func meta(at index: Int) async throws -> CayChapterMeta {
        let metas = try await loadChapterMetas()
        guard metas.indices.contains(index) else {
            throw CaySourceError.missingField("chapter[\(index)]")
        }
        return metas[index]
    }

    func content(index: Int, convert: String?) async throws -> String {
        let meta = try await meta(at: index)
        let result = try await engine.content(book: bookMeta, chapter: meta)
        var lines: [String] = []
        if let title = result.title, !title.isEmpty, result.title != meta.title {
            lines.append(title)
        }
        for paragraph in result.paragraphs {
            if let text = paragraph.text, !text.isEmpty { lines.append(text) }
            if let image = paragraph.image, !image.isEmpty {
                lines.append("<img src=\"\(image)\">")
            }
        }
        if lines.isEmpty, !result.text.isEmpty { lines.append(result.text) }
        return lines.joined(separator: "\n")
    }

    func content(index: Int, convert: String?, priority: CommentFetchPriority) async throws -> String {
        if priority == .preload {
            // 预载走同一引擎；真正的 lane 隔离交给项目的 Task 调度
            return try await content(index: index, convert: convert)
        }
        return try await content(index: index, convert: convert)
    }

    // MARK: - 进度

    private var progressKey: String { "cay.progress.\(book.bookUrl)" }

    func progress() async -> Progress? {
        guard let raw = defaults.dictionary(forKey: progressKey) else { return nil }
        return Progress(
            bookUrl: book.bookUrl,
            index: raw["index"] as? Int ?? 0,
            position: raw["position"] as? Int ?? 0,
            chapterTitle: raw["chapterTitle"] as? String ?? "",
            updatedAt: raw["updatedAt"] as? Int ?? 0,
            device: "ios"
        )
    }

    private func syncProgress() {
        guard let raw = defaults.dictionary(forKey: progressKey) else { return }
        book.durChapterIndex = raw["index"] as? Int ?? 0
        book.durChapterPos = raw["position"] as? Int ?? 0
        book.durChapterTitle = raw["chapterTitle"] as? String ?? ""
        book.durChapterTime = raw["updatedAt"] as? Int ?? 0
    }

    func saveProgress(index: Int, position: Int, chapterTitle: String) async {
        let now = Int(Date().timeIntervalSince1970)
        defaults.set(["index": index, "position": position,
                      "chapterTitle": chapterTitle, "updatedAt": now], forKey: progressKey)
        book.durChapterIndex = index
        book.durChapterPos = position
        book.durChapterTitle = chapterTitle
        book.durChapterTime = now
    }

    func saveReadingTime(seconds: Int, chapters: Int) async { _ = (seconds, chapters) }

    // MARK: - 书签 / 笔记

    private var bookmarksKey: String { "cay.bookmarks.\(book.bookUrl)" }

    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws {
        var list = defaults.array(forKey: bookmarksKey) as? [[String: Any]] ?? []
        list.removeAll { ($0["index"] as? Int) == index && ($0["paragraph"] as? Int) == paragraph }
        list.append(["index": index, "title": title, "paragraph": paragraph,
                     "excerpt": excerpt, "createdAt": Int(Date().timeIntervalSince1970)])
        defaults.set(list, forKey: bookmarksKey)
    }

    private var notesKey: String { "cay.notes.\(book.bookUrl)" }

    func chapterNotes() async throws -> [ChapterNote] {
        guard let data = defaults.data(forKey: notesKey) else { return [] }
        return (try? JSONDecoder().decode([ChapterNote].self, from: data)) ?? []
    }

    func saveChapterNote(chapterIndex: Int, quote: String, note: String) async throws -> ChapterNote {
        var list = try await chapterNotes()
        let created = ChapterNote(chapterIndex: chapterIndex, quote: quote, note: note)
        list.append(created)
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: notesKey) }
        return created
    }

    func deleteChapterNote(id: String) async throws {
        var list = try await chapterNotes()
        list.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: notesKey) }
    }

    // MARK: - 段评 / 本章说 / 作者说 / 楼中楼

    func paragraphComments(index: Int) async throws -> DpCommentsResult {
        let meta = try await meta(at: index)
        guard engine.hasParagraphCounts else {
            throw ReaderProviderError.unsupported
        }
        let counts = await engine.paragraphCounts(book: bookMeta, chapter: meta)
        return DpCommentsResult(markers: CayCommentAdapter.markers(counts), cards: [])
    }

    func paragraphComments(index: Int, priority: CommentFetchPriority) async throws -> DpCommentsResult {
        try await paragraphComments(index: index)
    }

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult {
        let meta = try await meta(at: index)
        guard engine.hasHot else { return ChapterHotCommentsResult(discussions: [], failedParagraphs: []) }
        let hot = await engine.hotComments(book: bookMeta, chapter: meta)
        let counts = await engine.paragraphCounts(book: bookMeta, chapter: meta)
        let wanted = Set(paragraphs)
        let filtered = wanted.isEmpty ? hot : hot.filter { wanted.contains($0.paragraph) }
        let discussions = CayCommentAdapter.hotDiscussions(
            filtered, counts: counts, emoji: engine.emojiConfig
        )
        return ChapterHotCommentsResult(discussions: discussions, failedParagraphs: [])
    }

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int,
                            priority: CommentFetchPriority) async throws -> ChapterHotCommentsResult {
        try await chapterHotComments(index: index, paragraphs: paragraphs, limit: limit)
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult {
        _ = (tab, sort, panelURLHint, forceRefresh, priority)
        let meta = try await meta(at: index)
        guard engine.hasParagraphList else { throw ReaderProviderError.unsupported }
        let pageSize = max(1, limit)
        let pageNumber = max(1, offset / pageSize + 1)
        let page = await engine.paragraphList(
            book: bookMeta, chapter: meta, paragraph: paragraph,
            key: nil, page: pageNumber, cursor: nil
        )
        return CayCommentAdapter.panel(page, pageNumber: pageNumber, offset: offset, limit: limit,
                                       paragraph: paragraph, emoji: engine.emojiConfig)
    }

    func commentReplies(index: Int, paragraph: Int, rootReviewId: String, page: Int) async throws -> DpRepliesResult {
        let meta = try await meta(at: index)
        guard engine.hasReplies else { throw ReaderProviderError.unsupported }
        let parent = CayCommentAdapter.parentComment(id: rootReviewId, user: "", paragraph: paragraph)
        let result = await engine.replies(book: bookMeta, chapter: meta, parent: parent,
                                          paragraph: paragraph, page: max(1, page))
        return CayCommentAdapter.replies(result, emoji: engine.emojiConfig)
    }

    func chapterInteraction(index: Int) async -> ChapterInteractionResult {
        await chapterInteraction(index: index, priority: .current)
    }

    func chapterInteraction(index: Int, priority: CommentFetchPriority) async -> ChapterInteractionResult {
        _ = priority
        guard engine.supportsComments, let meta = try? await meta(at: index) else { return .empty }
        var note: CayAuthorNote?
        var noteComments: CayCommentPage?
        if engine.hasAuthorNote {
            note = await engine.authorNote(book: bookMeta, chapter: meta)
        }
        if engine.hasAuthorNoteComments {
            noteComments = await engine.authorNoteComments(book: bookMeta, chapter: meta, page: 1)
        }
        return CayCommentAdapter.chapterInteraction(
            authorNote: note, authorNoteComments: noteComments, emoji: engine.emojiConfig
        )
    }

    func chapterCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        guard engine.hasChapter, let meta = try? await meta(at: index) else { return nil }
        let pageNumber = max(1, page)
        let result = await engine.chapterComments(book: bookMeta, chapter: meta, page: pageNumber)
        return CayCommentAdapter.chapterCommentsPage(result, pageNumber: pageNumber,
                                                     emoji: engine.emojiConfig)
    }

    func authorNoteCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        guard engine.hasAuthorNoteComments, let meta = try? await meta(at: index) else { return nil }
        let pageNumber = max(1, page)
        guard let result = await engine.authorNoteComments(book: bookMeta, chapter: meta,
                                                           page: pageNumber) else { return nil }
        return CayCommentAdapter.chapterCommentsPage(result, pageNumber: pageNumber,
                                                     emoji: engine.emojiConfig)
    }

    // MARK: - 媒体 / 线路 / 换源

    func mediaURL(_ src: String) -> URL? {
        URL(string: CayHTML.absolute(src, baseUrl: source.baseUrl))
    }

    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        _ = (theme, background)
        return panelURL.isEmpty ? nil : URL(string: panelURL)
    }

    func sourceLines() async throws -> SourceLinesResult? { nil }
    func setSourceLine(_ lineURL: String) async throws { throw ReaderProviderError.unsupported }
    func availableSources() async throws -> [SwitchCandidate] { [] }
    func switchSource(_ candidate: SwitchCandidate) async throws -> Book {
        throw ReaderProviderError.unsupported
    }
    func readerWebURL() -> URL? { nil }
}
