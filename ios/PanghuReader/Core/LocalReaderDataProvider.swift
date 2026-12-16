import Foundation

/// 本地网络书（导入书源搜索出来的书）的数据提供者。
/// 正文、目录、段评网页都走离屏书源运行时；进度/书签/笔记落在本机，
/// 但界面和交互与后端模式共用同一个 `ReaderView`。
@MainActor
final class LocalReaderDataProvider: ReaderDataProvider {
    private let store: OfflineSourceStore
    private let shelf: LocalSourceShelf
    private let bookmarkStore: LocalBookmarksStore

    private var localBook: OfflineSearchBook
    private(set) var book: Book

    private var cachedChapters: [Chapter] = []
    private var markersByChapter: [Int: [DpMarker]] = [:]
    private var cardsByChapter: [Int: [DpCard]] = [:]
    /// 问题7：本会话实际解析到过段评标记。静态能力判定
    /// （规则源/html 缺失）误判不支持时，实际材料推翻静态
    /// 判定——有标记就必须显示气泡/热评/本章说。
    private var observedCommentMarkers = false
    /// 问题7：markers 未知时自拉正文解析的在途合并（同章
    /// 只拉一次，段评组/热评组/作者说组共用同一份结果）。
    private var markersFetchTasks: [Int: Task<DpCommentsResult, Error>] = [:]
    private var markersFetchTokens: [Int: UUID] = [:]
    private var textByChapter: [Int: String] = [:]
    private var switchResults: [String: OfflineSearchBook] = [:]

    let kind: ReaderProviderKind = .local
    let supportsRemoteProgress = false
    let supportsSourceLines = true
    let hasNativeComments = false
    /// 优化6：按书源实际能力给文案。不支持就明说不支持及原因；
    /// 支持/未验证时拿不到数据才说「没有返回」，不混为一谈。
    var commentsUnavailableMessage: String {
        if let reason = commentsUnsupportedReason {
            return "该书源不支持段评/本章说：\(reason)"
        }
        return "这个书源没有返回段评/本章说数据"
    }
    /// 优化6：规则源不支持、WebView+qget 支持、WebView 无
    /// qget 未验证（判定口径见 OfflineSource.commentCapability）。
    /// 书源已被删时无从判定，标未验证不冒充。
    var commentCapabilityState: SourceCapabilityState {
        // 问题7：实际材料推翻静态判定。正文/缓存里真有段评
        // 标记时一律按支持，静态误判（规则源带标记、同步
        // 下来的 html 字段缺失）不许把评论整组压掉。
        if observedCommentMarkers { return .supported }
        return localSource?.commentCapability.state ?? .unverified
    }
    var commentsUnsupportedReason: String? {
        guard !observedCommentMarkers,
              let capability = localSource?.commentCapability,
              capability.state == .unsupported else { return nil }
        return capability.reason
    }
    /// 楼中楼本地直连：面板内嵌优先，没有内嵌按 marker 地址拼
    /// review 接口直拉（与后端模式同一套，不经后端转发）。
    let supportsCommentReplies = true
    /// 本章说/作者说本地直连（逐段面板合并 + paragraphId=-10/-11），
    /// 后端模式委托本 provider 后两模式同一套。
    let supportsChapterInteraction = true

    var commentCacheIdentity: String {
        let line = localSource.map { LocalSourceLineProbe.currentLine(for: $0) } ?? ""
        return "local-source|\(localBook.sourceID)|\(localSource?.bookSourceUrl ?? "")|\(line)|\(book.bookUrl)"
    }

    private var localSource: OfflineSource? {
        store.sources.first { $0.id == localBook.sourceID }
    }

    private var progressKey: String { "offline.progress.\(book.bookUrl)" }
    private var progressUpdatedKey: String { "offline.progressUpdatedAt.\(book.bookUrl)" }
    private var positionKey: String { "offline.reader.position.\(book.bookUrl)" }
    private var notesKey: String { "offline.chapterNotes.\(book.bookUrl)" }

    nonisolated static func makeBook(for localBook: OfflineSearchBook) -> Book {
        let defaults = UserDefaults.standard
        let index = defaults.object(forKey: "offline.progress.\(localBook.bookUrl)") as? Int ?? 0
        let position = defaults.object(forKey: "offline.reader.position.\(localBook.bookUrl)") as? Int ?? 0
        // 问题1：补真实保存时间（毫秒）。旧版恒 0，恢复目标
        // 竞选里任何本地快照恒胜书架 progressIndex，卡片显
        // 第1章、继续阅读进快照章。
        let updatedAt = defaults.integer(
            forKey: "offline.progressUpdatedAt.\(localBook.bookUrl)")
        return Book(
            bookUrl: localBook.bookUrl,
            name: localBook.name,
            author: localBook.author,
            kind: localBook.kind,
            intro: localBook.intro,
            coverUrl: localBook.coverUrl,
            origin: localBook.sourceID,
            originName: localBook.sourceName,
            tocUrl: localBook.tocUrl,
            totalChapterNum: 0,
            durChapterIndex: max(0, index),
            durChapterPos: max(0, position),
            durChapterTime: max(0, updatedAt),
            durChapterTitle: "",
            latestChapterTitle: localBook.lastChapter
        )
    }

    init(localBook: OfflineSearchBook) {
        self.store = OfflineSourceStore.shared
        self.shelf = LocalSourceShelf.shared
        self.bookmarkStore = LocalBookmarksStore.shared
        self.localBook = localBook
        self.book = Self.makeBook(for: localBook)
        if let saved = shelf.book(byUrl: localBook.bookUrl) {
            if UserDefaults.standard.object(forKey: "offline.progress.\(localBook.bookUrl)") == nil {
                book.durChapterIndex = max(0, saved.progressIndex)
            }
            book.durChapterTitle = saved.progressTitle
            book.totalChapterNum = saved.chapterCount
        }
    }

    // MARK: - 目录 / 正文

    func chapters() async throws -> [Chapter] {
        // 目录归 content lane（孤岛主链路组），不占预加载/评论组。
        let runtime = try await store.runtime(forBook: localBook, lane: .content)
        let rawList = try await store.chapters(for: localBook, runtime: runtime)
        guard !rawList.isEmpty else { throw LocalReaderProviderError.emptyTOC }
        // 五期模块：toc 后处理（只挂本地书源；失败回退原目录，不白屏）。
        let list = await SourceModuleEngine.transformTOC(
            chapters: rawList, sourceID: localBook.sourceID, book: localBook)
        cachedChapters = list.enumerated().map { offset, chapter in
            Chapter(index: offset, title: chapter.title, url: chapter.url)
        }
        book.totalChapterNum = cachedChapters.count
        return cachedChapters
    }

    func content(index: Int, convert: String?) async throws -> String {
        try await content(index: index, convert: convert, priority: .current)
    }

    func content(index: Int, convert: String?,
                 priority: CommentFetchPriority) async throws -> String {
        try await content(index: index, convert: convert,
                          priority: priority, laneOverride: nil)
    }

    /// laneOverride：段评组 markers 未知时自拉正文走 markers
    /// lane（与正文 content lane 并行、互不抢 WKWebView，
    /// 孤岛分组口径），其余与正文拉取完全同路。
    func content(index: Int, convert: String?,
                 priority: CommentFetchPriority,
                 laneOverride: OfflineRuntimeLane?) async throws -> String {
        // 孤岛分组：当前章正文走 content lane，邻章预加载走 preload lane，
        // 预加载的 content() 不抢当前章的 WKWebView、组内各自串行。
        let lane: OfflineRuntimeLane = laneOverride
            ?? (priority == .preload ? .preload : .content)
        if cachedChapters.isEmpty {
            // 断网时 ReaderView 会从 ReaderCache 恢复目录，这里沿用同一份目录，
            // 不再重复请求书源。
            if let cached = ReaderCache.loadTOC(bookUrl: book.bookUrl), !cached.isEmpty {
                cachedChapters = cached
            } else {
                _ = try await chapters()
            }
        }
        guard cachedChapters.indices.contains(index) else {
            throw LocalReaderProviderError.missingChapter
        }
        var chapter = cachedChapters[index]
        var runtime = try await store.runtime(forBook: localBook, lane: lane)
        var raw = try await runtime.content(chapterUrl: chapter.url)
        // 书源运行时第一次请求可能在密钥/登录态就绪前返回占位页；重置运行时并重试，
        // 避免第一章永远显示“请先登录书源密钥”，而第二章正常。
        if ReaderKeyPrompt.isPrompt(raw) {
            ReaderCache.clearChapter(bookUrl: book.bookUrl, index: index, identity: commentCacheIdentity)
            // 密钥占位=密钥失效信号（目标10）：先标记失效并尝试从后端
            // 重拉轮换后的新钥（本地模式拉不到则跳过，靠用户手填），
            // 重拉到新钥时 Store 已重置运行时；没拉到再按原口径重置
            // 全部 lane 后重试当前章。
            if let source = localSource {
                OfflineSourceVars.markKeyInvalid(sourceURL: source.bookSourceUrl)
                _ = await store.refreshSourceKey(sourceURL: source.bookSourceUrl)
            }
            store.resetRuntime(localBook.sourceID)
            try? await Task.sleep(nanoseconds: 500_000_000)
            runtime = try await store.runtime(forBook: localBook, lane: lane)
            if let fresh = try? await chapters(), fresh.indices.contains(index) {
                chapter = fresh[index]
            }
            raw = try await runtime.content(chapterUrl: chapter.url)
            if ReaderKeyPrompt.isPrompt(raw) {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                raw = try await runtime.content(chapterUrl: chapter.url)
            }
        }
        if ReaderKeyPrompt.isPrompt(raw) {
            throw ReaderProviderError.needKey
        }
        ReaderCache.saveRawChapter(bookUrl: book.bookUrl, index: index, raw: raw,
                                   identity: commentCacheIdentity)
        let parsed = await Task.detached(priority: .userInitiated) {
            LocalDpParser.parse(raw)
        }.value
        markersByChapter[index] = DpMarker.normalized(parsed.markers.map {
            DpMarker(paragraph: $0.paragraph, count: $0.count, url: $0.url)
        })
        if !(markersByChapter[index] ?? []).isEmpty {
            observedCommentMarkers = true
        }
        cardsByChapter[index] = await Task.detached(priority: .utility) {
            LocalDpParser.extractCards(raw)
        }.value
        // 五期模块：content 后处理作用在解析后的正文上（段评标记已抽走，
        // 不会被脚本误伤；ctx.raw 附带书源原始返回）。失败回退原文。
        let moduleText = await SourceModuleEngine.transformContent(
            text: parsed.text, raw: raw, chapter: chapter,
            sourceID: localBook.sourceID, book: localBook)
        let text = await Task.detached(priority: .userInitiated) { [self] in
            convertText(moduleText, mode: convert)
        }.value
        textByChapter[index] = text
        return text
    }

    // MARK: - 进度

    func progress() async -> Progress? {
        let defaults = UserDefaults.standard
        let index = defaults.object(forKey: progressKey) as? Int ?? book.durChapterIndex
        var position = defaults.object(forKey: positionKey) as? Int ?? 0
        if defaults.object(forKey: positionKey) == nil {
            // 老版本只存了段落号，迁移成字符偏移，交给统一阅读器还原。
            let paragraph = defaults.integer(forKey: progressKey + ".p")
            if paragraph > 0 {
                position = characterOffset(forParagraph: paragraph, chapterIndex: index)
                defaults.set(position, forKey: positionKey)
            }
        }
        let title = cachedChapters.indices.contains(index)
            ? cachedChapters[index].title
            : book.durChapterTitle
        return Progress(
            bookUrl: book.bookUrl,
            index: index,
            position: max(0, position),
            chapterTitle: title,
            // 真实保存时间（毫秒，与后端 Progress.updatedAt 同单位），
            // 双向同步按它比新旧；老数据没存过为 0，不冒充最新。
            updatedAt: defaults.integer(forKey: progressUpdatedKey),
            device: "app:ios-local",
            accepted: true
        )
    }

    func saveProgress(index: Int, position: Int, chapterTitle: String) async {
        let defaults = UserDefaults.standard
        defaults.set(index, forKey: progressKey)
        defaults.set(position, forKey: positionKey)
        defaults.set(Int(Date().timeIntervalSince1970 * 1000),
                     forKey: progressUpdatedKey)
        let paragraph = paragraphIndex(for: position, chapterIndex: index)
        shelf.updateProgress(
            bookUrl: book.bookUrl,
            index: index,
            title: chapterTitle,
            chapterCount: cachedChapters.isEmpty ? book.totalChapterNum : cachedChapters.count,
            paragraph: paragraph
        )
        book.durChapterIndex = index
        book.durChapterPos = position
        book.durChapterTitle = chapterTitle
    }

    func saveReadingTime(seconds: Int, chapters: Int) async {
        guard seconds > 0 else { return }
        let defaults = UserDefaults.standard
        let totalKey = "offline.readingSeconds.total"
        defaults.set(defaults.integer(forKey: totalKey) + seconds, forKey: totalKey)
        let bookKey = "offline.readingSeconds.\(book.bookUrl)"
        defaults.set(defaults.integer(forKey: bookKey) + seconds, forKey: bookKey)
        let chapterKey = "offline.readChapters.total"
        defaults.set(defaults.integer(forKey: chapterKey) + max(0, chapters), forKey: chapterKey)
    }

    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws {
        bookmarkStore.add(LocalBookmark(
            id: UUID().uuidString,
            bookID: book.bookUrl,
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
        let legacyKey = "offline.notes.\(book.bookUrl)"
        let legacy = UserDefaults.standard.stringArray(forKey: legacyKey) ?? []
        guard !legacy.isEmpty else { return [] }
        let now = Int(Date().timeIntervalSince1970)
        let migrated = legacy.enumerated().map { offset, value in
            ChapterNote(chapterIndex: 0, quote: "", note: value, createdAt: now - offset)
        }
        saveNotes(migrated)
        return migrated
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
        try await paragraphComments(index: index, priority: .current)
    }

    func paragraphComments(index: Int,
                           priority: CommentFetchPriority) async throws -> DpCommentsResult {
        // 问题7 三态：确证真空（本次正文/raw 解析为空）才回
        // 空成功；未知（正文还没解析、raw 缺失、只有纯文本
        // 章节缓存或空 DP 缓存）绝不回空成功冒充真空——旧
        // 写法在冷章正文到达前被并行预取调用，空结果被结算
        // 成真空并权威落盘，整章气泡/热评/本章说全无且不
        // 恢复。未知时走 markers lane 自拉正文解析（孤岛
        // 分组：段评组与正文组并行、各占 lane），拉不到抛错
        // 留空明示、统一重试，不 settled。
        if let markers = markersByChapter[index] {
            return DpCommentsResult(
                markers: markers, cards: cardsByChapter[index] ?? [])
        }
        if let task = markersFetchTasks[index] {
            return try await task.value
        }
        let token = UUID()
        let task = Task {
            try await self.resolveParagraphComments(
                index: index, priority: priority)
        }
        markersFetchTasks[index] = task
        markersFetchTokens[index] = token
        defer {
            if markersFetchTokens[index] == token {
                markersFetchTasks[index] = nil
                markersFetchTokens[index] = nil
            }
        }
        return try await task.value
    }

    private func resolveParagraphComments(
        index: Int, priority: CommentFetchPriority
    ) async throws -> DpCommentsResult {
        if let markers = markersByChapter[index] {
            return DpCommentsResult(
                markers: markers, cards: cardsByChapter[index] ?? [])
        }
        let identity = commentCacheIdentity
        // 1) raw 原始正文重新解析（后台），结果覆盖旧 DP 缓存。
        //    章节文本缓存是清洗后的纯文本、标记已被抽走，拿它
        //    解析必然为空，不能作真空证据；只有仍带 dp 标记
        //    的原始形态才认。
        var raw = await ReaderCache.loadRawChapterAsync(
            bookUrl: book.bookUrl, index: index, identity: identity)
        if raw == nil,
           let cachedText = ReaderCache.loadChapter(
               bookUrl: book.bookUrl, index: index)?.text,
           cachedText.contains("src=\"dp:")
               || cachedText.contains("src='dp:") {
            raw = cachedText
        }
        if let raw {
            let parsed = await Task.detached(priority: .utility) {
                LocalDpParser.parse(raw)
            }.value
            let markers = DpMarker.normalized(parsed.markers.map {
                DpMarker(paragraph: $0.paragraph, count: $0.count, url: $0.url)
            })
            markersByChapter[index] = markers
            if !markers.isEmpty { observedCommentMarkers = true }
            let cards = await Task.detached(priority: .utility) {
                LocalDpParser.extractCards(raw)
            }.value
            cardsByChapter[index] = cards
            return DpCommentsResult(markers: markers, cards: cards)
        }
        // 2) DP 缓存非空作种子，并带原始写入时间，调用方不得
        //    自续期；空 DP 缓存不是真空证据（可能是旧版正文
        //    到达前假空落盘的毒包），不认、继续往下确证。
        if let cached = await ReaderCache.loadDPAsync(
            bookUrl: book.bookUrl, index: index, identity: identity
        ), !cached.markers.isEmpty || !cached.cards.isEmpty {
            markersByChapter[index] = cached.markers
            cardsByChapter[index] = cached.cards
            if !cached.markers.isEmpty { observedCommentMarkers = true }
            return DpCommentsResult(markers: cached.markers, cards: cached.cards,
                                    cacheSavedAt: cached.savedAt)
        }
        // 3) 未知：自拉正文解析确证。markers lane 与正文
        //    content lane 并行，冷章段评组不再等正文组结算
        //    也不再抢正文的 WKWebView；预加载走 preload lane。
        Diagnostics.shared.record(
            "LOAD",
            "第\(index + 1)章段评标记未知（无 raw/非空缓存），自拉正文解析确证")
        _ = try await content(
            index: index, convert: nil, priority: priority,
            laneOverride: priority == .preload ? .preload : .markers)
        guard let markers = markersByChapter[index] else {
            throw LocalReaderProviderError.markersUnknown
        }
        return DpCommentsResult(
            markers: markers, cards: cardsByChapter[index] ?? [])
    }

    // MARK: - 本章说 / 作者说（本地直连，两模式共用）

    /// 上游没有整章本章说接口：逐段面板（qget 签名直连 /qddp/api，
    /// 失败落面板 HTML 首屏）合并真分页，与原后端 getChapterComments
    /// 同口径搬到 App 本地执行，不再经后端转发。
    /// 作者说评论走起点系特殊段 paragraphId=-10（无内容再试 -11），
    /// 作者说正文多路提取：面板 payload 明确字段深搜/标记对象 →
    /// 正文 alt 明说作者说的图片卡；都没有如实为空，不拿普通评论冒充。
    func chapterInteraction(index: Int) async -> ChapterInteractionResult {
        await chapterInteraction(index: index, priority: .current)
    }

    func chapterInteraction(index: Int,
                            priority: CommentFetchPriority) async -> ChapterInteractionResult {
        // 作者说组只拉作者说（author lane，preload 走 preload
        // lane），失败留空并带失败原因，不阻塞整章、不用空结果
        // 冒充真空。本章说 Top-3 派生自 discussions、「查看全部」
        // 打开时按需拉 chapterCommentsPage；此前这里并行拉本章说
        // 等齐后结果零消费者直接丢弃，作者说白等（修复③）。
        let author = await authorNoteOutcome(
            index: index, page: 1, priority: priority)
        var result = ChapterInteractionResult()
        result.authorNote = author.note
        result.authorNoteComments = author.page
        result.authorError = author.error
        return result
    }

    func chapterCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        await chapterCommentsOutcome(
            index: index, page: page, priority: .current).page
    }

    func authorNoteCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        await authorNoteOutcome(
            index: index, page: page, priority: .current).page
    }

    private struct PanelOutcome {
        var comments: [DpComment] = []
        var total = 0
        var counts = DpCounts.zero
        var authorNote: AuthorNote?
        var failed = false
    }

    /// 单段面板一页：qget 带签名直连 /qddp/api 优先（真分页），
    /// qget 不通且 offset=0 时落面板 HTML 首屏解析兜底。
    private func panelOutcome(chapterIndex: Int, markerURL: String,
                              offset: Int, limit: Int,
                              tab: String, sort: String,
                              priority: CommentFetchPriority,
                              lane: OfflineRuntimeLane) async -> PanelOutcome {
        var outcome = PanelOutcome()
        if let apiURL = Self.panelAPIURL(
            markerURL: markerURL, offset: offset, limit: limit,
            tab: tab, sort: sort),
           let runtime = try? await store.runtime(forBook: localBook, lane: lane) {
            let text = (try? await runtime.qget(apiURL.absoluteString)) ?? nil
            if text == nil, runtime.isPoisoned { runtime.markPoisoned() }
            if let text,
               let parsed = LocalDpPanelParser.parseAPI(
                jsonText: text, baseURL: apiURL) {
                outcome.comments = Array(parsed.comments.prefix(limit))
                outcome.total = max(parsed.total, outcome.comments.count)
                outcome.counts = parsed.counts
                if let data = text.data(using: .utf8),
                   let payload = try? JSONSerialization.jsonObject(with: data) {
                    outcome.authorNote = Self.extractAuthorNote(
                        from: payload, fallbackUser: book.author)
                }
                return outcome
            }
        }
        // HTML 首屏兜底只认第一页；翻页拿不到如实记失败，不造假页。
        guard offset == 0 else {
            outcome.failed = true
            return outcome
        }
        // 面板 HTML 缓存按段号索引；作者说特殊段记 -11/-12，
        // 与普通段缓存天然分开，不互相污染。
        let paragraph = Self.paragraphID(of: markerURL).map { $0 - 1 } ?? 0
        if paragraph >= -12,
           let parsed = await localPanelComments(
            index: chapterIndex, paragraph: paragraph, url: markerURL,
            forceRefresh: false, priority: priority,
            directTimeout: 4, allowWK: true) {
            let filtered = applyPanelView(parsed.comments, tab: tab, sort: sort)
            outcome.comments = Array(filtered.prefix(limit))
            outcome.total = max(parsed.total, outcome.comments.count)
            outcome.counts = parsed.counts
            return outcome
        }
        outcome.failed = true
        return outcome
    }

    private static func paragraphID(of markerURL: String) -> Int? {
        guard let components = URLComponents(string: markerURL) else { return nil }
        return components.queryItems?
            .first { $0.name == "paragraphId" }?.value.flatMap(Int.init)
    }

    private static func panelAPIURL(markerURL: String, offset: Int, limit: Int,
                                    tab: String, sort: String) -> URL? {
        guard var components = URLComponents(string: markerURL) else { return nil }
        if components.path.hasSuffix("/qddp") {
            components.path += "/api"
        } else if components.path.hasSuffix("/qddp/") {
            components.path += "api"
        } else {
            return nil
        }
        var items = components.queryItems ?? []
        items.removeAll { ["tab", "pg", "pz", "offset", "sort"].contains($0.name) }
        items.append(URLQueryItem(name: "tab", value: tab))
        items.append(URLQueryItem(
            name: "pg", value: String(offset / max(1, limit) + 1)))
        items.append(URLQueryItem(name: "pz", value: String(limit)))
        items.append(URLQueryItem(name: "offset", value: String(offset)))
        if sort == "new" { items.append(URLQueryItem(name: "sort", value: "0")) }
        if sort == "hot" { items.append(URLQueryItem(name: "sort", value: "1")) }
        components.queryItems = items
        return components.url
    }

    /// nil = markers 未知（正文还没确证/拉取失败），与确证
    /// 真空的空数组严格区分：未知不许当真空结算本章说/
    /// 作者说（问题7 冷章并行组先于正文结算的毒链）。
    private func chapterMarkers(index: Int,
                                priority: CommentFetchPriority) async -> [DpMarker]? {
        if let markers = markersByChapter[index], !markers.isEmpty {
            return markers
        }
        let result = try? await paragraphComments(index: index, priority: priority)
        if let result { return result.markers }
        return markersByChapter[index]
    }

    private func chapterCommentsOutcome(
        index: Int, page: Int, priority: CommentFetchPriority
    ) async -> (page: ChapterCommentsPage?, error: String?) {
        let pageSize = 20
        let safePage = max(1, page)
        guard let knownMarkers = await chapterMarkers(
            index: index, priority: priority) else {
            // markers 未知：本章说失败留空明示，不冒充真空。
            return (nil, "本章说加载失败，可重试")
        }
        let markers = knownMarkers.filter { !($0.url ?? "").isEmpty }
        guard !markers.isEmpty else {
            // 本章确证没有段评标记：本章说真空，不算失败。
            return (ChapterCommentsPage(
                comments: [], total: 0, page: safePage, hasMore: false), nil)
        }
        let needed = safePage * pageSize
        let lane: OfflineRuntimeLane = priority == .preload ? .preload : .author
        var groups: [[DpComment]] = []
        var failed: [Int] = []
        var total = 0
        // 每段并发拉（限流器管并发），段内按 20 一片续拉到 needed。
        await withTaskGroup(
            of: (paragraph: Int, comments: [DpComment], panelTotal: Int, failed: Bool).self
        ) { group in
            for marker in markers {
                group.addTask { @MainActor in
                    guard let lease = await CommentRequestLimiter.qget
                        .acquireLease(priority: priority) else {
                        return (marker.paragraph, [], 0, true)
                    }
                    defer { lease.release() }
                    guard !lease.isCancelled, let url = marker.url else {
                        return (marker.paragraph, [], 0, true)
                    }
                    let want = min(needed, marker.count > 0 ? marker.count : needed)
                    var comments: [DpComment] = []
                    var panelTotal = 0
                    var offset = 0
                    var failed = false
                    while offset < want {
                        let limit = min(20, want - offset)
                        let outcome = await self.panelOutcome(
                            chapterIndex: index, markerURL: url,
                            offset: offset, limit: limit,
                            tab: "all", sort: "hot",
                            priority: priority, lane: lane)
                        if outcome.failed { failed = true; break }
                        panelTotal = max(panelTotal, outcome.total)
                        comments.append(contentsOf: outcome.comments)
                        offset += outcome.comments.count
                        if outcome.comments.isEmpty
                            || offset >= max(panelTotal, comments.count) { break }
                    }
                    return (marker.paragraph, comments, panelTotal, failed)
                }
            }
            for await entry in group {
                if entry.failed { failed.append(entry.paragraph) }
                groups.append(entry.comments)
                let markerCount = markers
                    .first { $0.paragraph == entry.paragraph }?.count ?? 0
                total += max(markerCount, entry.panelTotal)
            }
        }
        var seen = Set<String>()
        var merged: [DpComment] = []
        for comment in groups.flatMap({ $0 }) {
            let key = comment.id.isEmpty
                ? "\(comment.user)|\(comment.content)|\(comment.time)|\(comment.floor)"
                : comment.id
            if seen.insert(key).inserted { merged.append(comment) }
        }
        merged.sort {
            if $0.agree != $1.agree { return $0.agree > $1.agree }
            if $0.replyCount != $1.replyCount { return $0.replyCount > $1.replyCount }
            return $0.time > $1.time
        }
        let start = (safePage - 1) * pageSize
        let slice = Array(merged.dropFirst(start).prefix(pageSize))
        let safeTotal = max(total, merged.count)
        let failedSorted = Array(Set(failed)).sorted()
        if slice.isEmpty, !failedSorted.isEmpty, safePage == 1 {
            return (nil, "本章说加载失败，可重试")
        }
        return (ChapterCommentsPage(
            comments: slice, total: safeTotal, page: safePage,
            hasMore: start + slice.count < safeTotal,
            failedParagraphs: failedSorted), nil)
    }

    private func authorNoteOutcome(
        index: Int, page: Int, priority: CommentFetchPriority
    ) async -> (page: ChapterCommentsPage?, note: AuthorNote?, error: String?) {
        let pageSize = 20
        let safePage = max(1, page)
        let markers = await chapterMarkers(index: index, priority: priority)
        let cardNote = authorNoteCard(index: index)
        guard let markers else {
            // markers 未知：作者说失败留空明示，不冒充真空
            // 结算（有图片卡先回图片卡，不带失败）。
            if let cardNote {
                return (ChapterCommentsPage(
                    comments: [], total: 0, page: safePage, hasMore: false),
                    cardNote, nil)
            }
            return (nil, nil, "作者说加载失败，可重试")
        }
        guard let base = markers.first(where: { !($0.url ?? "").isEmpty })?.url else {
            // 确证没有段评标记定位不到作者说段；有图片卡就只回图片卡。
            if let cardNote {
                return (ChapterCommentsPage(
                    comments: [], total: 0, page: safePage, hasMore: false),
                    cardNote, nil)
            }
            return (ChapterCommentsPage(
                comments: [], total: 0, page: safePage, hasMore: false), nil, nil)
        }
        let lane: OfflineRuntimeLane = priority == .preload ? .preload : .author
        var chosen: PanelOutcome?
        var anyFailure = false
        for paragraphId in [-10, -11] {
            guard var components = URLComponents(string: base) else { continue }
            var items = components.queryItems ?? []
            items.removeAll { $0.name == "paragraphId" }
            items.append(URLQueryItem(
                name: "paragraphId", value: String(paragraphId)))
            components.queryItems = items
            guard let url = components.url?.absoluteString else { continue }
            let outcome = await panelOutcome(
                chapterIndex: index, markerURL: url,
                offset: (safePage - 1) * pageSize,
                limit: pageSize, tab: "all", sort: "hot",
                priority: priority, lane: lane)
            if outcome.failed {
                anyFailure = true
                continue
            }
            let empty = outcome.comments.isEmpty
                && outcome.authorNote == nil && outcome.total <= 0
            if empty {
                if chosen == nil { chosen = outcome }
                continue
            }
            chosen = outcome
            break
        }
        guard let chosen else {
            if let cardNote {
                return (ChapterCommentsPage(
                    comments: [], total: 0, page: safePage, hasMore: false),
                    cardNote, nil)
            }
            return (nil, nil, anyFailure ? "作者说加载失败，可重试" : nil)
        }
        let note = chosen.authorNote ?? cardNote
        let total = max(chosen.total, (safePage - 1) * pageSize + chosen.comments.count)
        return (ChapterCommentsPage(
            comments: chosen.comments, total: total, page: safePage,
            hasMore: safePage * pageSize < total), note, nil)
    }

    /// 正文图片卡里 alt 明说作者说的 → 图片型作者说（直连原图）。
    private func authorNoteCard(index: Int) -> AuthorNote? {
        let pattern = "作者说|作者的话|作家的话|作者感言|作家感言|作者寄语|作者留言|章末感言|写在章末"
        guard let card = (cardsByChapter[index] ?? []).first(where: {
            $0.alt.range(of: pattern, options: .regularExpression) != nil
        }), !card.src.isEmpty else { return nil }
        return AuthorNote(
            text: "", images: [card.src], user: book.author)
    }

    /// 面板 payload 作者说提取（与原后端 extractAuthorNoteDetailed
    /// 同口径）：明确字段深搜（跳过评论列表）→ 带标记对象。
    private static func extractAuthorNote(from payload: Any,
                                          fallbackUser: String) -> AuthorNote? {
        let keys = [
            "AuthorNote", "authorNote", "AuthorSay", "authorSay",
            "WriterNote", "writerNote", "WriterSay", "writerSay",
            "AuthorWords", "authorWords", "AuthorNoteContent",
            "authorNoteContent", "ChapterAuthorNote", "chapterAuthorNote",
            "AuthorRemark", "authorRemark", "AuthorMessage",
            "authorMessage", "AuthorNoteInfo", "authorNoteInfo",
        ]
        let skip: Set<String> = [
            "DataList", "dataList", "list", "List", "comments", "Comments",
            "Replies", "replies", "ReviewList", "Children", "children",
            "TitleInfoList",
        ]
        func walk(_ node: Any, depth: Int) -> AuthorNote? {
            guard depth <= 5 else { return nil }
            if let list = node as? [Any] {
                for item in list.prefix(20) {
                    if let hit = walk(item, depth: depth + 1) { return hit }
                }
                return nil
            }
            guard let dict = node as? [String: Any] else { return nil }
            for key in keys {
                guard let value = dict[key], !(value is NSNull) else { continue }
                if let note = normalizeAuthorNote(value, fallbackUser: fallbackUser) {
                    return note
                }
            }
            let flagged = (dict["IsAuthorNote"] as? Bool) == true
                || (dict["isAuthorNote"] as? Bool) == true
                || (dict["AuthorNoteFlag"] as? Bool) == true
                || ["authornote", "author_note", "作者说"].contains(
                    ((dict["Type"] as? String) ?? (dict["type"] as? String) ?? "")
                        .lowercased())
            if flagged,
               let note = normalizeAuthorNote(dict, fallbackUser: fallbackUser) {
                return note
            }
            for (key, child) in dict where !skip.contains(key) {
                if child is [String: Any] || child is [Any],
                   let hit = walk(child, depth: depth + 1) {
                    return hit
                }
            }
            return nil
        }
        return walk(payload, depth: 0)
    }

    private static func normalizeAuthorNote(_ value: Any,
                                            fallbackUser: String,
                                            depth: Int = 0) -> AuthorNote? {
        guard depth <= 4 else { return nil }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
               let data = trimmed.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data),
               let note = normalizeAuthorNote(
                parsed, fallbackUser: fallbackUser, depth: depth + 1) {
                return note
            }
            let stripped = stripTags(text)
            return stripped.isEmpty ? nil : AuthorNote(
                text: stripped, user: fallbackUser)
        }
        if let list = value as? [Any] {
            let notes = list.compactMap {
                normalizeAuthorNote($0, fallbackUser: fallbackUser, depth: depth + 1)
            }
            guard !notes.isEmpty else { return nil }
            var images: [String] = []
            for note in notes {
                for image in note.images where !images.contains(image) {
                    images.append(image)
                }
            }
            return AuthorNote(
                text: notes.map(\.text).filter { !$0.isEmpty }
                    .joined(separator: "\n"),
                time: notes.first { $0.time > 0 }?.time ?? 0,
                timeText: notes.first { !$0.timeText.isEmpty }?.timeText ?? "",
                images: Array(images.prefix(6)),
                user: notes.first { !$0.user.isEmpty }?.user ?? fallbackUser,
                avatar: notes.first { !$0.avatar.isEmpty }?.avatar ?? "")
        }
        guard let dict = value as? [String: Any] else { return nil }
        func firstText(_ names: [String]) -> String {
            for name in names {
                if let text = dict[name] as? String {
                    let stripped = stripTags(text)
                    if !stripped.isEmpty { return stripped }
                }
            }
            return ""
        }
        let text = firstText([
            "Text", "text", "Content", "content", "AuthorNote", "authorNote",
            "Note", "note", "Html", "html", "Body", "body", "Desc",
            "Description", "Remark", "remark", "Say", "Words", "Message",
            "message",
        ])
        var images: [String] = []
        func collectImages(_ raw: Any?) {
            guard let raw else { return }
            if let list = raw as? [Any] {
                list.forEach(collectImages)
                return
            }
            if let item = raw as? [String: Any] {
                if let nested = item["List"] ?? item["list"]
                    ?? item["Items"] ?? item["items"] {
                    collectImages(nested)
                    return
                }
                collectImages(item["Url"] ?? item["url"] ?? item["Src"]
                    ?? item["src"] ?? item["ImageUrl"] ?? item["PicUrl"])
                return
            }
            if let url = raw as? String,
               url.hasPrefix("http://") || url.hasPrefix("https://"),
               !images.contains(url) {
                images.append(url)
            }
        }
        collectImages(dict["Images"] ?? dict["images"] ?? dict["PicList"]
            ?? dict["ImageList"] ?? dict["Pics"] ?? dict["PictureList"]
            ?? dict["ImgList"] ?? dict["PicUrl"] ?? dict["ImageUrl"]
            ?? dict["Image"] ?? dict["Pic"] ?? dict["Img"])
        if text.isEmpty, images.isEmpty {
            for key in ["Data", "data", "Info", "info", "Detail", "detail",
                        "NoteInfo", "AuthorNoteInfo"] {
                if let nested = dict[key],
                   let note = normalizeAuthorNote(
                    nested, fallbackUser: fallbackUser, depth: depth + 1) {
                    return note
                }
            }
            return nil
        }
        var time = 0
        for name in ["CreateTime", "createTime", "time", "Time",
                     "PublishTime", "PostTime", "CreatedAt", "createdAt"] {
            if let number = dict[name] as? NSNumber, number.doubleValue > 0 {
                let raw = number.doubleValue
                time = Int(raw > 1e12 ? raw / 1000 : raw)
                break
            }
        }
        let avatarRaw = firstText([
            "UserHeadIcon", "HeadIcon", "headIcon", "HeadImg",
            "Avatar", "avatar", "UserAvatar",
        ])
        let user = firstText([
            "UserName", "userName", "AuthorName", "WriterName",
            "NickName", "nickname", "Author", "author", "user",
        ])
        return AuthorNote(
            text: text, time: time,
            timeText: firstText([
                "CreateTimeText", "TimeText", "timeText", "PublishTimeText"]),
            images: Array(images.prefix(6)),
            user: user.isEmpty ? fallbackUser : user,
            avatar: avatarRaw.hasPrefix("http") ? avatarRaw : "")
    }

    private static func stripTags(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(
                of: "(?i)</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(
                of: "<[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func chapterHotComments(index: Int, paragraphs: [Int],
                            limit: Int) async throws -> ChapterHotCommentsResult {
        try await chapterHotComments(
            index: index, paragraphs: paragraphs, limit: limit, priority: .current)
    }

    /// 优化1 本地书源本章说 Top-3 精确化：各段并行经书源 qget
    /// 带签名直拉 /qddp/api?sort=1，服务端对全段评论按热度排序，
    /// 每段取最热 limit 条回 discussions，调用方再全局按 agree
    /// 取 Top-3（ChapterCommentBundle.top3Items）。不再拿面板
    /// 首屏 HTML 客户端排序冒充全段最热。
    /// 单段失败（无 marker 地址/qget 失败/解析不出/回空）只记
    /// failedParagraphs 留空，不拖垮整批、不用首屏数据补位；
    /// 整批 qget 通道都不通（书源无 qget）才抛 unsupported，
    /// 调用方回退原逐段面板 HTML 路径，无 qget 的源不回归。
    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int,
                            priority: CommentFetchPriority) async throws -> ChapterHotCommentsResult {
        var seen = Set<Int>()
        let requested = paragraphs.filter { seen.insert($0).inserted }
        guard !requested.isEmpty else {
            return ChapterHotCommentsResult(discussions: [], failedParagraphs: [])
        }
        if markersByChapter[index] == nil {
            _ = try? await paragraphComments(index: index, priority: priority)
        }
        let markerByParagraph = Dictionary(
            (markersByChapter[index] ?? []).map { ($0.paragraph, $0) },
            uniquingKeysWith: { first, _ in first })
        let lane: OfflineRuntimeLane = priority == .preload ? .preload : .hot
        let runtime: any OfflineBookRuntime
        do {
            runtime = try await store.runtime(forBook: localBook, lane: lane)
        } catch {
            throw ReaderProviderError.unsupported
        }
        let safeLimit = max(1, limit)
        var discussions: [ParagraphDiscussion] = []
        var failed: [Int] = []
        var channelOK = false
        await withTaskGroup(
            of: (Int, ParagraphDiscussion?, Bool).self
        ) { group in
            for paragraph in requested {
                guard let marker = markerByParagraph[paragraph],
                      let markerURL = marker.url, !markerURL.isEmpty,
                      let apiURL = Self.hotAPIURL(markerURL: markerURL,
                                                  limit: safeLimit) else {
                    failed.append(paragraph)
                    continue
                }
                group.addTask { @MainActor in
                    guard let lease = await CommentRequestLimiter.qget
                        .acquireLease(priority: priority) else {
                        return (paragraph, nil, false)
                    }
                    guard !lease.isCancelled else {
                        lease.release()
                        return (paragraph, nil, false)
                    }
                    let text = (try? await runtime.qget(apiURL.absoluteString)) ?? nil
                    if text == nil, runtime.isPoisoned {
                        runtime.markPoisoned()
                    }
                    lease.release()
                    guard let text,
                          let parsed = LocalDpPanelParser.parseAPI(
                              jsonText: text, baseURL: apiURL),
                          !parsed.comments.isEmpty else {
                        // qget 有响应文本算通道通：单段失败留空；
                        // 无响应可能是无 qget，整批无一通才回退。
                        return (paragraph, nil, text != nil)
                    }
                    // 服务端 sort=1 已按热度排；本地再按 agree
                    // 确定性重排兜底，首条必为该段最热。
                    let hot = Array(parsed.comments.sorted {
                        if $0.agree != $1.agree { return $0.agree > $1.agree }
                        if $0.time != $1.time { return $0.time > $1.time }
                        return $0.id < $1.id
                    }.prefix(safeLimit))
                    let discussion = ParagraphDiscussion(
                        marker: DpMarker(
                            paragraph: paragraph,
                            count: max(marker.count, parsed.total, hot.count, 1),
                            url: marker.url, hot: marker.hot, key: marker.key),
                        comments: hot)
                    return (paragraph, discussion, true)
                }
            }
            for await (paragraph, discussion, ok) in group {
                if ok { channelOK = true }
                if let discussion {
                    discussions.append(discussion)
                } else {
                    failed.append(paragraph)
                }
            }
        }
        if discussions.isEmpty, !channelOK {
            throw ReaderProviderError.unsupported
        }
        return ChapterHotCommentsResult(
            discussions: discussions,
            failedParagraphs: Array(Set(failed)).sorted())
    }

    /// marker 面板地址改 /qddp/api 热评接口（与后端
    /// fetchParagraphPanel / 后端模式 directPanelRaw 同口径）：
    /// tab=all、pg=1、pz=limit、offset=0、sort=1（服务端热度序）。
    private static func hotAPIURL(markerURL: String, limit: Int) -> URL? {
        guard var components = URLComponents(string: markerURL) else { return nil }
        if components.path.hasSuffix("/qddp") {
            components.path += "/api"
        } else if components.path.hasSuffix("/qddp/") {
            components.path += "api"
        } else {
            return nil
        }
        var items = components.queryItems ?? []
        items.removeAll {
            ["tab", "pg", "pz", "offset", "sort"].contains($0.name)
        }
        items.append(URLQueryItem(name: "tab", value: "all"))
        items.append(URLQueryItem(name: "pg", value: "1"))
        items.append(URLQueryItem(name: "pz", value: String(limit)))
        items.append(URLQueryItem(name: "offset", value: "0"))
        items.append(URLQueryItem(name: "sort", value: "1"))
        components.queryItems = items
        return components.url
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult {
        var url = panelURLHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if url.isEmpty {
            url = markersByChapter[index]?.first { $0.paragraph == paragraph }?.url ?? ""
        }
        if url.isEmpty {
            // 问题7：只认 raw 原始正文；纯文本章节缓存标记已被
            // 清洗，解析出的空不许写回 markersByChapter 毒化
            // 后续段评组。raw 缺失走 paragraphComments 确证。
            let identity = commentCacheIdentity
            if let raw = await ReaderCache.loadRawChapterAsync(
                bookUrl: book.bookUrl, index: index, identity: identity) {
                let parsed = await Task.detached(priority: .utility) {
                    LocalDpParser.parse(raw)
                }.value
                let markers = DpMarker.normalized(parsed.markers.map {
                    DpMarker(paragraph: $0.paragraph, count: $0.count, url: $0.url)
                })
                markersByChapter[index] = markers
                if !markers.isEmpty { observedCommentMarkers = true }
                url = markers.first { $0.paragraph == paragraph }?.url ?? ""
            } else if let result = try? await paragraphComments(
                index: index, priority: priority) {
                url = result.markers.first { $0.paragraph == paragraph }?.url ?? ""
            }
        }
        if url.isEmpty,
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: book.bookUrl, index: index, identity: commentCacheIdentity
           ) {
            url = cached.markers.first { $0.paragraph == paragraph }?.url ?? ""
        }
        guard !url.isEmpty, dpPageURL(panelURL: url, theme: "light", background: "") != nil else {
            return DpPanelResult(limit: limit, unavailableReason: "unsupported")
        }
        // 段评面板本地直连，绝不调后端 reader3：用户点开面板先
        // qget 带签名直连 /qddp/api（真分页），不通再落面板 HTML
        // 首屏解析。热评首条（limit=1/offset=0/tab=all/sort=hot）
        // 是整章补齐路径，只走一层 HTML 直拉短 deadline（2.5 秒
        // 封顶、无 WK 慢兜底），失败记 htmlOnly 供上层快速重试。
        let isHotFirst = limit == 1 && offset == 0
            && tab == "all" && sort == "hot" && !forceRefresh
        if !isHotFirst {
            let lane: OfflineRuntimeLane = priority == .preload ? .preload : .panel
            let outcome = await panelOutcome(
                chapterIndex: index, markerURL: url, offset: offset,
                limit: limit, tab: tab, sort: sort,
                priority: priority, lane: lane)
            if !outcome.failed, !outcome.comments.isEmpty {
                return DpPanelResult(
                    comments: outcome.comments,
                    total: max(outcome.total, outcome.comments.count),
                    offset: offset, limit: limit,
                    hasMore: offset + outcome.comments.count < outcome.total,
                    panelURL: url,
                    counts: outcome.counts)
            }
            if offset > 0, outcome.failed {
                return DpPanelResult(
                    limit: limit, panelURL: url,
                    unavailableReason: "htmlOnly")
            }
        }
        if let parsed = await localPanelComments(
            index: index, paragraph: paragraph, url: url,
            forceRefresh: forceRefresh, priority: priority,
            directTimeout: isHotFirst ? 2.5 : 4, allowWK: !isHotFirst
        ) {
            let filtered = applyPanelView(parsed.comments, tab: tab, sort: sort)
            let safeOffset = max(0, offset)
            let safeLimit = max(1, limit)
            let page = Array(filtered.dropFirst(safeOffset).prefix(safeLimit))
            let tabTotal: Int
            switch tab {
            case "img": tabTotal = max(parsed.counts.img, filtered.count)
            case "audio": tabTotal = max(parsed.counts.audio, filtered.count)
            default: tabTotal = max(parsed.total, parsed.counts.all, filtered.count)
            }
            return DpPanelResult(
                comments: page,
                total: tabTotal,
                offset: safeOffset,
                limit: safeLimit,
                hasMore: safeOffset + page.count < filtered.count,
                panelURL: url,
                counts: parsed.counts,
                unavailableReason: parsed.isStaleCache ? "staleCache" : "",
                isStaleCache: parsed.isStaleCache
            )
        }
        return DpPanelResult(limit: limit, panelURL: url, unavailableReason: "htmlOnly")
    }

    /// 1.9.135：面板直拉用的带密钥地址——与后端 fetchParagraphPanel 拼
    /// panelUrl 同款：当前线路 host 改写（有选线时）+ 查询参数 k。
    /// 密钥取本地模式同款 OfflineSourceVars；k 只进这一次网络请求，
    /// 绝不进面板缓存的 panelURL（缓存仍用原始 marker 地址）。
    private func signedPanelPageURL(from rawURL: String) -> URL? {
        guard let pageURL = dpPageURL(panelURL: rawURL, theme: "light", background: "") else { return nil }
        var components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false)
        if let source = localSource {
            let line = LocalSourceLineProbe.currentLine(for: source)
            if !line.isEmpty,
               let lineURL = URL(string: line),
               let lineHost = lineURL.host, !lineHost.isEmpty {
                if let scheme = lineURL.scheme { components?.scheme = scheme }
                components?.host = lineHost
            }
            let key = OfflineSourceVars.key(for: source.bookSourceUrl)
            if !key.isEmpty {
                var items = components?.queryItems ?? []
                items.removeAll { $0.name == "k" }
                items.append(URLQueryItem(name: "k", value: key))
                components?.queryItems = items
            }
        }
        return components?.url ?? pageURL
    }

    /// 取某段面板首屏评论：raw 缓存（TTL+身份+URL）→ URLSession 直拉
    /// HTML（带 k 的签名地址，1.9.135；不再受 2 个 WKWebView worker 限制）
    /// → 后台解析；直拉拿不到/解析不出 __QD_BOOT__ 时回退 WKWebView 池
    /// （需要 JS 渲染的面板仍能出）。刷新失败时可用过期缓存兜底并标记 stale。
    /// directTimeout：HTML 直拉单段 deadline；allowWK=false 时
    /// 直拉失败直接返回（热评补齐单层口径），不叠 WK 慢兜底。
    /// 过期面板种子后台权威刷新登记（同段同身份单飞）：
    /// 种子先上屏，刷新走限流 lease 后台现拉并
    /// saveDpPanelAuthoritative 整份替换，删除如实反映。
    private var panelSeedRefreshTasks: [String: Task<Void, Never>] = [:]
    private func schedulePanelSeedRefresh(
        index: Int, paragraph: Int, url: String,
        priority: CommentFetchPriority, allowWK: Bool
    ) {
        let identity = commentCacheIdentity
        let bookUrl = book.bookUrl
        let key = "\(identity)|\(bookUrl)|\(index)|\(paragraph)|\(url)"
        guard panelSeedRefreshTasks[key] == nil else { return }
        panelSeedRefreshTasks[key] = Task {
            defer { panelSeedRefreshTasks[key] = nil }
            guard book.bookUrl == bookUrl,
                  commentCacheIdentity == identity,
                  let lease = await CommentRequestLimiter.shared
                    .acquireLease(priority: priority) else { return }
            if !lease.isCancelled {
                _ = await localPanelComments(
                    index: index, paragraph: paragraph, url: url,
                    forceRefresh: true, priority: priority,
                    directTimeout: 4, allowWK: allowWK)
            }
            lease.release()
        }
    }

    private func localPanelComments(index: Int, paragraph: Int, url: String,
                                    forceRefresh: Bool,
                                    priority: CommentFetchPriority,
                                    directTimeout: TimeInterval = 4,
                                    allowWK: Bool = true) async -> LocalDpPanelParser.ParsedPanel? {
        let identity = commentCacheIdentity
        let cached = await ReaderCache.loadDpPanelAsync(
            bookUrl: book.bookUrl, index: index, paragraph: paragraph,
            tab: "raw", sort: "default", identity: identity, panelURL: url
        )
        if let cached, !forceRefresh, cached.isFresh(tab: "raw") {
            return LocalDpPanelParser.ParsedPanel(
                comments: cached.comments,
                total: max(cached.total, cached.comments.count),
                counts: DpCounts(all: cached.all, img: cached.img, audio: cached.audio).normalized
            )
        }
        if let cached, !forceRefresh, cached.isUsableAsSeed {
            // 过期种子同帧上屏，后台权威刷新，不前台等网络。
            schedulePanelSeedRefresh(
                index: index, paragraph: paragraph, url: url,
                priority: priority, allowWK: allowWK)
            return stalePanel(cached)
        }
        guard !Task.isCancelled,
              let pageURL = dpPageURL(panelURL: url, theme: "light", background: "") else {
            return stalePanel(cached)
        }
        // 解析用无 k 的原地址作 baseURL：相对地址解析不带 k，不外泄密钥。
        func parse(_ html: String) async -> LocalDpPanelParser.ParsedPanel? {
            await Task.detached(priority: .utility) {
                LocalDpPanelParser.parse(html: html, baseURL: pageURL)
            }.value
        }
        // 面板直拉带 k 签名：密钥为空/过期/失效先重拉再拼地址（目标10），
        // 拉不到按旧钥继续，不阻塞面板。
        if let source = localSource, source.requiresKey,
           OfflineSourceVars.keyNeedsRefresh(sourceURL: source.bookSourceUrl) {
            _ = await store.refreshSourceKey(sourceURL: source.bookSourceUrl)
        }
        let signedURL = signedPanelPageURL(from: url) ?? pageURL
        var parsed: LocalDpPanelParser.ParsedPanel?
        if !Task.isCancelled,
           let directHTML = await DpWebPrefetcher.fetchHTMLDirectly(
               url: signedURL, timeout: directTimeout,
               cacheTTL: forceRefresh ? 0 : nil) {
            parsed = await parse(directHTML)
        }
        if parsed == nil, allowWK, !Task.isCancelled {
            // 直拉失败或 HTML 里没有 __QD_BOOT__：回退 WKWebView（带 JS 渲染），
            // 5 秒封顶。回退只传无 k 的原地址——带 k 的地址绝不进
            // DpWebPrefetcher 的请求表/负缓存（那两处以 URL 字符串作 key）。
            if let html = await DpWebPrefetcher.shared.fetchHTML(
                for: pageURL, timeout: 5, priority: priority, forceRefresh: forceRefresh
            ) {
                parsed = await parse(html)
            }
        }
        guard !Task.isCancelled, let parsed else { return stalePanel(cached) }
        // 整份解析成功才权威写（空也覆盖，删除如实反映）。
        ReaderCache.saveDpPanelAuthoritative(
            bookUrl: book.bookUrl, index: index, paragraph: paragraph,
            tab: "raw", sort: "default",
            comments: parsed.comments, total: parsed.total, counts: parsed.counts,
            hasMore: false, identity: identity, panelURL: url
        )
        return parsed
    }

    private func stalePanel(_ cached: ReaderCache.CachedDpPanel?) -> LocalDpPanelParser.ParsedPanel? {
        guard let cached else { return nil }
        return LocalDpPanelParser.ParsedPanel(
            comments: cached.comments,
            total: max(cached.total, cached.comments.count),
            counts: DpCounts(all: cached.all, img: cached.img, audio: cached.audio).normalized,
            isStaleCache: true
        )
    }

    /// 面板首屏客户端视图：tab 过滤 + sort 重排（只在首屏内）。
    /// hot=点赞倒序，new=时间倒序，floor=楼层升序，default=原始顺序。
    private func applyPanelView(_ comments: [DpComment], tab: String, sort: String) -> [DpComment] {
        var list = DpComment.normalized(comments)
        if tab == "img" {
            list = list.filter { !$0.images.isEmpty }
        } else if tab == "audio" {
            list = list.filter { !$0.audio.isEmpty }
        }
        switch sort {
        case "hot":
            list = list.sorted {
                if $0.agree != $1.agree { return $0.agree > $1.agree }
                if $0.time != $1.time { return $0.time > $1.time }
                return $0.id < $1.id
            }
        case "new":
            list = list.sorted {
                if $0.time != $1.time { return $0.time > $1.time }
                return $0.id < $1.id
            }
        case "floor":
            list = list.sorted {
                if $0.floor != $1.floor { return $0.floor < $1.floor }
                if $0.time != $1.time { return $0.time < $1.time }
                return $0.id < $1.id
            }
        default:
            break
        }
        return list
    }

    func commentReplies(index: Int, paragraph: Int, rootReviewId: String, page: Int) async throws -> DpRepliesResult {
        // 点开才拉，本地直连不经后端：先看面板首屏内嵌楼中楼，
        // 没有就按 marker 里的 bookId/chapterId 拼 review 接口
        // qget 签名直连，拿不到给空态。作者说段（-11/-12）用
        // 任一 marker 改 paragraphId 定位。
        var url = markersByChapter[index]?
            .first { $0.paragraph == paragraph }?.url ?? ""
        if url.isEmpty {
            let markers = await chapterMarkers(index: index, priority: .current) ?? []
            url = markers.first { $0.paragraph == paragraph }?.url ?? ""
            if url.isEmpty, paragraph < 0,
               let base = markers.first(where: { !($0.url ?? "").isEmpty })?.url,
               var components = URLComponents(string: base) {
                var items = components.queryItems ?? []
                items.removeAll { $0.name == "paragraphId" }
                items.append(URLQueryItem(
                    name: "paragraphId", value: String(paragraph + 1)))
                components.queryItems = items
                url = components.url?.absoluteString ?? ""
            }
        }
        guard !url.isEmpty else { return DpRepliesResult() }
        if paragraph >= 0,
           let parsed = await localPanelComments(
            index: index, paragraph: paragraph, url: url,
            forceRefresh: false, priority: .current),
           let comment = parsed.comments.first(where: { $0.id == rootReviewId }),
           !comment.replies.isEmpty {
            let pageSize = 20
            let start = max(0, page - 1) * pageSize
            let slice = Array(comment.replies.dropFirst(start).prefix(pageSize))
            return DpRepliesResult(
                replies: slice,
                total: comment.replies.count,
                hasMore: start + slice.count < comment.replies.count)
        }
        return await fetchReviewListDirectly(
            markerURLString: url, paragraph: paragraph,
            rootReviewId: rootReviewId, page: page)
    }

    /// 从书源直接拉某条评论的回复列表：{marker 源}/book/{bookId}/
    /// chapter/{chapterId}/comments/review?paragraphId=&rootReviewId=
    /// &pg=&pz=20。优先 qget 带签名直连，失败再 URLSession 带 k 直拉；
    /// k 只进这一次请求，不进缓存/日志。
    private func fetchReviewListDirectly(
        markerURLString: String, paragraph: Int,
        rootReviewId: String, page: Int
    ) async -> DpRepliesResult {
        guard !Task.isCancelled,
              let components = URLComponents(string: markerURLString),
              let scheme = components.scheme,
              let host = components.host, !host.isEmpty,
              let bookId = components.queryItems?
                .first(where: { $0.name == "bookId" })?.value, !bookId.isEmpty,
              let chapterId = components.queryItems?
                .first(where: { $0.name == "chapterId" })?.value,
              !chapterId.isEmpty
        else { return DpRepliesResult() }
        let origin = components.port.map { "\(scheme)://\(host):\($0)" }
            ?? "\(scheme)://\(host)"
        guard var reviewComponents = URLComponents(
            string: "\(origin)/book/\(bookId)/chapter/\(chapterId)/comments/review")
        else { return DpRepliesResult() }
        var queryItems = [
            URLQueryItem(name: "paragraphId", value: String(paragraph + 1)),
            URLQueryItem(name: "rootReviewId", value: rootReviewId),
            URLQueryItem(name: "pg", value: String(max(1, page))),
            URLQueryItem(name: "pz", value: "20"),
        ]
        let markerKey = components.queryItems?
            .first(where: { $0.name == "k" })?.value ?? ""
        let key = markerKey.isEmpty
            ? (localSource.map { OfflineSourceVars.key(for: $0.bookSourceUrl) } ?? "")
            : markerKey
        if !key.isEmpty {
            queryItems.append(URLQueryItem(name: "k", value: key))
        }
        reviewComponents.queryItems = queryItems
        guard let reviewURL = reviewComponents.url,
              resolveSafeURL(reviewURL.absoluteString, allowDataMedia: false) != nil
        else { return DpRepliesResult() }

        var text: String?
        if let runtime = try? await store.runtime(forBook: localBook, lane: .panel) {
            text = (try? await runtime.qget(reviewURL.absoluteString)) ?? nil
            if text == nil, runtime.isPoisoned { runtime.markPoisoned() }
        }
        if text == nil {
            var request = URLRequest(url: reviewURL, timeoutInterval: 20)
            request.setValue(
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent")
            request.setValue("\(origin)/", forHTTPHeaderField: "Referer")
            request.setValue(
                "application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                text = String(data: data, encoding: .utf8)
            }
        }
        guard let text,
              let parsed = LocalDpPanelParser.parseAPI(
                jsonText: text, baseURL: reviewURL)
        else { return DpRepliesResult() }
        let replies = parsed.comments.map { comment in
            DpReply(
                id: comment.id, user: comment.user, avatar: comment.avatar,
                content: comment.content, quote: comment.quote,
                agree: comment.agree, time: comment.time, floor: comment.floor,
                titles: comment.titles, isAuthor: comment.isAuthor,
                replyTo: comment.replyTo, timeText: comment.timeText,
                location: comment.location, ip: comment.ip,
                images: comment.images, audio: comment.audio,
                audioTime: comment.audioTime)
        }
        let pageSize = 20
        let total = max(parsed.total, replies.count)
        return DpRepliesResult(
            replies: Array(replies.prefix(pageSize)),
            total: total,
            hasMore: max(1, page) * pageSize < total)
    }

    func mediaURL(_ src: String) -> URL? {
        resolveSafeURL(src, allowDataMedia: true)
    }

    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        _ = theme
        _ = background
        return resolveSafeURL(panelURL, allowDataMedia: false)
    }

    /// 只放行 http/https（媒体另放行 data:image/audio）；相对地址按书籍/
    /// 书源地址解析；私网地址只允许与书籍/书源同 host，防异常书源把
    /// 面板/媒体指向内网其它服务。
    private func resolveSafeURL(_ raw: String, allowDataMedia: Bool) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if allowDataMedia,
           trimmed.hasPrefix("data:image/") || trimmed.hasPrefix("data:audio/") {
            return URL(string: trimmed)
        }
        let bases = [localBook.bookUrl, localSource?.bookSourceUrl ?? ""]
            .compactMap { URL(string: $0) }
        let candidate: URL?
        if trimmed.hasPrefix("//") {
            candidate = URL(string: "https:" + trimmed)
        } else if let absolute = URL(string: trimmed), absolute.scheme != nil {
            candidate = absolute
        } else {
            candidate = bases.lazy.compactMap {
                URL(string: trimmed, relativeTo: $0)?.absoluteURL
            }.first
        }
        guard let url = candidate,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        if DpWebPrefetcher.isPrivateHost(host) {
            let allowedHosts = Set(bases.compactMap { $0.host?.lowercased() })
            guard allowedHosts.contains(host) else { return nil }
        }
        return url
    }

    // MARK: - 换源

    func sourceLines() async throws -> SourceLinesResult? {
        guard let source = localSource else { return nil }
        let items = LocalSourceLineProbe.lines(for: source)
        let current = LocalSourceLineProbe.currentLine(for: source)
        guard !items.isEmpty else {
            return SourceLinesResult(sourceName: source.name, current: current, lines: [])
        }
        let key = OfflineSourceVars.key(for: source.bookSourceUrl)
        // 1.9.133 15：并发测速（原来串行，最坏一条线路 2 候选 × 2 方法 × 8 秒）；
        // measure 本身逻辑（HEAD→GET、8 秒超时、/source/check）不动；结果按
        // 原线路顺序拼回，不乱序。
        let measured = await withTaskGroup(of: (url: String, result: (ms: Int?, reason: String?)).self) { group in
            for item in items {
                group.addTask {
                    (url: item.url, result: await LocalSourceLineProbe.measure(item.url, key: key))
                }
            }
            var byURL: [String: (ms: Int?, reason: String?)] = [:]
            for await entry in group { byURL[entry.url] = entry.result }
            return byURL
        }
        let lines: [SourceLine] = items.map { item in
            let result = measured[item.url] ?? (ms: nil, reason: "不可用")
            return SourceLine(
                name: item.name,
                url: item.url,
                latency: result.ms ?? -1,
                ok: result.ms != nil
            )
        }
        return SourceLinesResult(sourceName: source.name, current: current, lines: lines)
    }

    func setSourceLine(_ lineURL: String) async throws {
        guard let source = localSource else {
            throw LocalReaderProviderError.missingBookSource
        }
        // 1.9.167 阶段1：只换线路不清整书评论缓存。旧缓存按章作种子展示，
        // 新 identity 后台刷新只增不减合并，切线不再让卡片整章消失。
        // 线路覆盖逐键写入共享 cache：多 lane 并发时不整表覆盖，
        // 不抹掉其它 lane 刚写的 deviceID/token。
        OfflineSourceVars.setCacheValue(lineURL, forKey: "qdBaseOverride",
                                       sourceURL: source.bookSourceUrl)
        markersByChapter = [:]
        cardsByChapter = [:]
        textByChapter = [:]
        cachedChapters = []
        // 切线重置全部 lane：各组 JS 里的旧线路状态一并作废、按需重建。
        store.resetRuntime(source.id)
    }

    func availableSources() async throws -> [SwitchCandidate] {
        let (searched, _) = await store.search(book.name)
        // 五期模块：search 后处理按书源分组跑（模块只挂对应本地书源）。
        var results: [OfflineSearchBook] = []
        var seenSources: [String] = []
        for item in searched where !seenSources.contains(item.sourceID) {
            seenSources.append(item.sourceID)
        }
        for sourceID in seenSources {
            let group = searched.filter { $0.sourceID == sourceID }
            results += await SourceModuleEngine.transformBookList(
                books: group, operation: .search, sourceID: sourceID)
        }
        var mapping: [String: OfflineSearchBook] = [:]
        var candidates: [SwitchCandidate] = []
        for item in results {
            guard item.bookUrl != localBook.bookUrl else { continue }
            guard item.mediaType == 0 else { continue }
            let sameName = item.name.caseInsensitiveCompare(book.name) == .orderedSame
            let sameAuthor = !book.author.isEmpty
                && item.author.caseInsensitiveCompare(book.author) == .orderedSame
            guard sameName || sameAuthor else { continue }
            let candidate = SwitchCandidate(
                name: item.name,
                author: item.author,
                bookUrl: item.bookUrl,
                tocUrl: item.tocUrl,
                origin: item.sourceID,
                originName: item.sourceName,
                coverUrl: item.coverUrl
            )
            guard mapping[candidate.id] == nil else { continue }
            mapping[candidate.id] = item
            candidates.append(candidate)
        }
        switchResults = mapping
        return candidates
    }

    func switchSource(_ candidate: SwitchCandidate) async throws -> Book {
        guard let target = switchResults[candidate.id] else {
            throw LocalReaderProviderError.missingSource
        }
        // 先捕获旧进度（书架记录 / UserDefaults / 本地快照取最靠后者，
        // 防抖未落盘靠快照兜），换源不丢进度。
        let oldBookUrl = book.bookUrl
        let oldShelf = shelf.book(byUrl: oldBookUrl)
        let defaults = UserDefaults.standard
        var progressIndex = max(book.durChapterIndex, oldShelf?.progressIndex ?? 0)
        var progressTitle = book.durChapterTitle.isEmpty
            ? (oldShelf?.progressTitle ?? "") : book.durChapterTitle
        var progressParagraph = max(book.durChapterPos, oldShelf?.progressParagraph ?? 0)
        if let snapshot = ReaderCache.loadLocalProgress(bookUrl: oldBookUrl),
           snapshot.index > progressIndex {
            progressIndex = snapshot.index
            progressTitle = snapshot.chapterTitle
            progressParagraph = snapshot.position
        }
        let oldPosition = defaults.object(forKey: "offline.reader.position.\(oldBookUrl)") as? Int ?? 0

        // 先验证新源目录，失败回滚、书架不动，不留半成品/重复书。
        let previousLocalBook = localBook
        let previousBook = book
        localBook = target
        book = Self.makeBook(for: target)
        let toc: [Chapter]
        do {
            toc = try await chapters()
        } catch {
            localBook = previousLocalBook
            book = previousBook
            cachedChapters = []
            throw error
        }
        // 新源章序/分卷行不同：先按同名章对齐，找不到再钳制旧 index。
        var newIndex = min(progressIndex, max(0, toc.count - 1))
        if !progressTitle.isEmpty {
            let wanted = ChapterRecognizer.normalize(progressTitle)
            if let match = toc.first(where: {
                !$0.isVolume && ChapterRecognizer.normalize($0.title) == wanted
            }) {
                newIndex = match.index
            }
        }
        if toc.indices.contains(newIndex) {
            progressTitle = toc[newIndex].title
        }

        ReaderCache.clearAllCommentCaches(bookUrl: oldBookUrl, identity: commentCacheIdentity)
        // 换源重置全部 lane：旧源各组 runtime 释放，新源也不继承
        // 池中可能残留的旧 JS 状态，按需重新建。
        store.resetRuntime(previousLocalBook.sourceID)
        if target.sourceID != previousLocalBook.sourceID {
            store.resetRuntime(target.sourceID)
        }
        // 书架替换（删旧留一本、继承分组）、进度键/书签/笔记/时长改键。
        let saved = shelf.replace(
            oldBookUrl: oldBookUrl, with: target,
            progressIndex: newIndex, progressTitle: progressTitle,
            progressParagraph: progressParagraph, chapterCount: toc.count)
        defaults.set(newIndex, forKey: "offline.progress.\(target.bookUrl)")
        defaults.set(oldPosition, forKey: "offline.reader.position.\(target.bookUrl)")
        for prefix in ["offline.chapterNotes.", "offline.readingSeconds."] {
            if let value = defaults.object(forKey: prefix + oldBookUrl) {
                defaults.set(value, forKey: prefix + target.bookUrl)
                defaults.removeObject(forKey: prefix + oldBookUrl)
            }
        }
        bookmarkStore.rekey(from: oldBookUrl, to: target.bookUrl)
        ReaderCache.saveLocalProgress(
            bookUrl: target.bookUrl, index: newIndex, position: oldPosition,
            chapterTitle: progressTitle,
            updatedAt: Int(Date().timeIntervalSince1970 * 1000))
        markersByChapter = [:]
        cardsByChapter = [:]
        textByChapter = [:]
        observedCommentMarkers = false
        switchResults = [:]
        notesCache = nil
        book = Self.makeBook(for: target)
        book.durChapterIndex = max(0, saved.progressIndex)
        book.durChapterPos = max(0, saved.progressParagraph ?? 0)
        book.durChapterTitle = saved.progressTitle
        book.totalChapterNum = saved.chapterCount
        return book
    }

    func readerWebURL() -> URL? {
        URL(string: localBook.bookUrl)
    }

    // MARK: - 辅助

    private func characterOffset(forParagraph paragraph: Int, chapterIndex: Int) -> Int {
        guard let text = textByChapter[chapterIndex]
                ?? ReaderCache.loadChapter(bookUrl: book.bookUrl, index: chapterIndex)?.text else { return 0 }
        return paragraphs(from: text).prefix(max(0, paragraph)).reduce(0) { $0 + $1.count }
    }

    private func paragraphIndex(for position: Int, chapterIndex: Int) -> Int {
        guard let text = textByChapter[chapterIndex]
                ?? ReaderCache.loadChapter(bookUrl: book.bookUrl, index: chapterIndex)?.text else { return 0 }
        let list = paragraphs(from: text)
        var accumulated = 0
        for (index, paragraph) in list.enumerated() {
            accumulated += paragraph.count
            if accumulated >= position { return index }
        }
        return max(0, list.count - 1)
    }

    private func paragraphs(from text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private nonisolated func convertText(_ text: String, mode: String?) -> String {
        guard let mode, !mode.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, (mode == "tw" ? "Hans-Hant" : "Hant-Hans") as CFString, false)
        return mutable as String
    }
}

enum LocalReaderProviderError: LocalizedError {
    case emptyTOC
    case missingChapter
    case missingSource
    case missingBookSource
    case noSourceLines
    case markersUnknown

    var errorDescription: String? {
        switch self {
        case .emptyTOC: return "书源没有返回目录"
        case .missingChapter: return "找不到这一章的地址，请刷新目录"
        case .missingSource: return "换源结果已失效，请重新搜索"
        case .missingBookSource: return "找不到当前书源，无法切换线路"
        case .noSourceLines: return "本地书源没有线路切换"
        case .markersUnknown: return "段评标记还没取到，可重试"
        }
    }
}
