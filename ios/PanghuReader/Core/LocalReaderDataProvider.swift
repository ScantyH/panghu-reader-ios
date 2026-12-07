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
    private var textByChapter: [Int: String] = [:]
    private var switchResults: [String: OfflineSearchBook] = [:]

    let kind: ReaderProviderKind = .local
    let supportsRemoteProgress = false
    let supportsSourceLines = true
    let hasNativeComments = false
    let commentsUnavailableMessage = "这个书源没有提供段评/本章说数据"

    private var localSource: OfflineSource? {
        store.sources.first { $0.id == localBook.sourceID }
    }

    private var progressKey: String { "offline.progress.\(book.bookUrl)" }
    private var positionKey: String { "offline.reader.position.\(book.bookUrl)" }
    private var notesKey: String { "offline.chapterNotes.\(book.bookUrl)" }

    nonisolated static func makeBook(for localBook: OfflineSearchBook) -> Book {
        let defaults = UserDefaults.standard
        let index = defaults.object(forKey: "offline.progress.\(localBook.bookUrl)") as? Int ?? 0
        let position = defaults.object(forKey: "offline.reader.position.\(localBook.bookUrl)") as? Int ?? 0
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
        let runtime = try await store.runtime(forBook: localBook)
        let list = try await store.chapters(for: localBook, runtime: runtime)
        guard !list.isEmpty else { throw LocalReaderProviderError.emptyTOC }
        cachedChapters = list.enumerated().map { offset, chapter in
            Chapter(index: offset, title: chapter.title, url: chapter.url)
        }
        book.totalChapterNum = cachedChapters.count
        return cachedChapters
    }

    func content(index: Int, convert: String?) async throws -> String {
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
        var runtime = try await store.runtime(forBook: localBook)
        var raw = try await runtime.content(chapterUrl: chapter.url)
        // 书源运行时第一次请求可能在密钥/登录态就绪前返回占位页；重置运行时并重试，
        // 避免第一章永远显示“请先登录书源密钥”，而第二章正常。
        if ReaderKeyPrompt.isPrompt(raw) {
            ReaderCache.clearChapter(bookUrl: book.bookUrl, index: index)
            store.resetRuntime(localBook.sourceID)
            try? await Task.sleep(nanoseconds: 500_000_000)
            runtime = try await store.runtime(forBook: localBook)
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
        ReaderCache.saveRawChapter(bookUrl: book.bookUrl, index: index, raw: raw)
        let parsed = LocalDpParser.parse(raw)
        markersByChapter[index] = parsed.markers.map {
            DpMarker(paragraph: $0.paragraph, count: $0.count, url: $0.url)
        }
        let text = convertText(parsed.text, mode: convert)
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
            updatedAt: Int(Date().timeIntervalSince1970),
            device: "app:ios-local",
            accepted: true
        )
    }

    func saveProgress(index: Int, position: Int, chapterTitle: String) async {
        let defaults = UserDefaults.standard
        defaults.set(index, forKey: progressKey)
        defaults.set(position, forKey: positionKey)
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
        if let cached = ReaderCache.loadDP(bookUrl: book.bookUrl, index: index),
           !cached.markers.isEmpty {
            markersByChapter[index] = cached.markers
            return DpCommentsResult(markers: cached.markers, cards: cached.cards)
        }
        if let markers = markersByChapter[index], !markers.isEmpty {
            return DpCommentsResult(markers: markers, cards: [])
        }
        // 正文从 ReaderCache 直接命中时（例如“缓存后 20 章”之后断网阅读），
        // 清洗后的缓存不含段评标记，需要从原始正文里重新解析一次。
        let raw = ReaderCache.loadRawChapter(bookUrl: book.bookUrl, index: index)
            ?? ReaderCache.loadChapter(bookUrl: book.bookUrl, index: index)?.text
        if let raw {
            let parsed = LocalDpParser.parse(raw)
            let markers = parsed.markers.map {
                DpMarker(paragraph: $0.paragraph, count: $0.count, url: $0.url)
            }
            markersByChapter[index] = markers
            if !markers.isEmpty {
                return DpCommentsResult(markers: markers, cards: [])
            }
        }
        return DpCommentsResult(markers: [], cards: [])
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?) async throws -> DpPanelResult {
        var url = panelURLHint ?? ""
        if url.isEmpty {
            url = markersByChapter[index]?.first { $0.paragraph == paragraph }?.url ?? ""
        }
        if url.isEmpty {
            let raw = ReaderCache.loadRawChapter(bookUrl: book.bookUrl, index: index)
                ?? ReaderCache.loadChapter(bookUrl: book.bookUrl, index: index)?.text
            if let raw {
                let parsed = LocalDpParser.parse(raw)
                markersByChapter[index] = parsed.markers.map {
                    DpMarker(paragraph: $0.paragraph, count: $0.count, url: $0.url)
                }
                url = parsed.markers.first { $0.paragraph == paragraph }?.url ?? ""
            }
        }
        guard !url.isEmpty else {
            return DpPanelResult(limit: limit)
        }
        // 需求 1：本地书源书的段评走面板 HTML 解析（链路 a），绝不调后端接口。
        // 解析出评论就返回原生列表；解析失败/无评论时退回 panelURL，
        // 走原有 WebView 面板，不报错。
        if let parsed = await localPanelComments(index: index, paragraph: paragraph, url: url) {
            let filtered = applyPanelView(parsed.comments, tab: tab, sort: sort)
            let page = Array(filtered.dropFirst(max(0, offset)).prefix(max(1, limit)))
            return DpPanelResult(
                comments: page,
                total: parsed.total,
                offset: offset,
                limit: limit,
                hasMore: offset + page.count < filtered.count,
                panelURL: url
            )
        }
        return DpPanelResult(panelURL: url)
    }

    /// 取某段面板的首屏评论（原始顺序、未分页）：先读面板缓存，再用隐藏
    /// WKWebView 加载面板页取 HTML 解析。返回 nil 表示没有可解析的评论。
    private func localPanelComments(index: Int, paragraph: Int, url: String) async -> LocalDpPanelParser.ParsedPanel? {
        // 面板缓存的 canonical key 固定为 ("raw","default")：缓存里存的是解析后
        // 的原始顺序首屏，tab/sort 在读出后由 applyPanelView 再算，同一份缓存
        // 服务所有 tab/sort 组合。用 "raw" 作 tab 是为了与 DpPanelView 按请求
        // (tab,sort) 写的展示页缓存分开，避免它把累计页覆盖进来、污染原始首屏。
        if let cached = ReaderCache.loadDpPanel(
            bookUrl: book.bookUrl, index: index, paragraph: paragraph, tab: "raw", sort: "default"
        ), !cached.comments.isEmpty {
            return LocalDpPanelParser.ParsedPanel(
                comments: cached.comments,
                total: max(cached.total, cached.comments.count),
                counts: DpCounts(all: cached.all, img: cached.img, audio: cached.audio)
            )
        }
        guard !Task.isCancelled else { return nil }
        guard let pageURL = dpPageURL(panelURL: url, theme: "light", background: "") else { return nil }
        guard let html = await DpWebPrefetcher.shared.fetchHTML(for: pageURL) else { return nil }
        guard !Task.isCancelled else { return nil }
        guard let parsed = LocalDpPanelParser.parse(html: html) else { return nil }
        ReaderCache.saveDpPanel(
            bookUrl: book.bookUrl, index: index, paragraph: paragraph,
            tab: "raw", sort: "default",
            comments: parsed.comments, total: parsed.total, counts: parsed.counts, hasMore: false
        )
        return parsed
    }

    /// 面板首屏数据的客户端视图：tab 过滤 + sort 重排。
    /// __QD_BOOT__ 只有首屏一页，服务端排序/分页无法复现，只在首屏内做
    /// 最有把握的变换：hot 取首屏内点赞倒序（不是全段最热），new 取时间倒序。
    private func applyPanelView(_ comments: [DpComment], tab: String, sort: String) -> [DpComment] {
        var list = comments
        if tab == "img" {
            list = list.filter { !$0.images.isEmpty }
        } else if tab == "audio" {
            list = list.filter { !$0.audio.isEmpty }
        }
        if sort == "hot" {
            list = list.sorted {
                if $0.agree != $1.agree { return $0.agree > $1.agree }
                return $0.time > $1.time
            }
        } else if sort == "new" {
            list = list.sorted { $0.time > $1.time }
        }
        return list
    }

    func commentReplies(index: Int, paragraph: Int, rootReviewId: String, page: Int) async throws -> DpRepliesResult {
        DpRepliesResult()
    }

    func mediaURL(_ src: String) -> URL? {
        guard !src.isEmpty else { return nil }
        if src.hasPrefix("//") { return URL(string: "https:" + src) }
        if let url = URL(string: src), url.scheme != nil { return url }
        return URL(string: src, relativeTo: URL(string: localBook.bookUrl))?.absoluteURL
    }

    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        guard !panelURL.isEmpty else { return nil }
        if let url = URL(string: panelURL), url.scheme != nil { return url }
        return URL(string: panelURL, relativeTo: URL(string: localBook.bookUrl))?.absoluteURL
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
        var lines: [SourceLine] = []
        for item in items {
            let result = await LocalSourceLineProbe.measure(item.url, key: key)
            lines.append(SourceLine(
                name: item.name,
                url: item.url,
                latency: result.ms ?? -1,
                ok: result.ms != nil
            ))
        }
        return SourceLinesResult(sourceName: source.name, current: current, lines: lines)
    }

    func setSourceLine(_ lineURL: String) async throws {
        guard let source = localSource else {
            throw LocalReaderProviderError.missingBookSource
        }
        var cache = UserDefaults.standard.dictionary(forKey: "offline.cache.\(source.bookSourceUrl)") ?? [:]
        cache["qdBaseOverride"] = lineURL
        UserDefaults.standard.set(cache, forKey: "offline.cache.\(source.bookSourceUrl)")
        store.resetRuntime(source.id)
    }

    func availableSources() async throws -> [SwitchCandidate] {
        let (results, _) = await store.search(book.name)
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
        localBook = target
        let saved = shelf.add(target)
        cachedChapters = []
        markersByChapter = [:]
        textByChapter = [:]
        switchResults = [:]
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

    private func convertText(_ text: String, mode: String?) -> String {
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

    var errorDescription: String? {
        switch self {
        case .emptyTOC: return "书源没有返回目录"
        case .missingChapter: return "找不到这一章的地址，请刷新目录"
        case .missingSource: return "换源结果已失效，请重新搜索"
        case .missingBookSource: return "找不到当前书源，无法切换线路"
        case .noSourceLines: return "本地书源没有线路切换"
        }
    }
}
