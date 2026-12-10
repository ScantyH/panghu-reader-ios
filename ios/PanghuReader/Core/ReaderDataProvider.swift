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
    /// 本章 markers（带 2.0.17 后端给的 panel URL）：段评面板与内嵌回复
    /// 找 panel 地址用，不走后端接口；切源后清空。
    private var markersByChapter: [Int: [DpMarker]] = [:]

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
        let result = try await client.paragraphComments(book: book, index: index)
        // 1.9.129：后端图卡（DpCard）自带白底，直接丢掉，只留 markers；
        // 像本地模式一样 cards 恒空，Top-3 成为唯一的本章说。清洗逻辑不动。
        markersByChapter[index] = result.markers
        return DpCommentsResult(markers: result.markers, cards: [], cacheSavedAt: result.cacheSavedAt)
    }

    /// 1.9.129：不再走批量分支。直接抛错，触发 ReaderView
    /// fetchHotFirstsBatch 里已有的回退逻辑（批量失败后走逐段 fetchHotFirsts）。
    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult {
        _ = index
        _ = paragraphs
        _ = limit
        throw ReaderProviderError.unsupported
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult {
        // 1.9.129：有 panel 地址走本地直拉链路，无地址回退后端接口。
        // 地址来源：调用方传的 marker.url（2.0.17 起后端在 markers 里带上
        // 干净的 panel URL）→ 本章已取到的 markers → DP 缓存里的 markers。
        // 注意：后端模式没有带 marker 的 raw 正文，本地那步“raw 重解析”
        // 在这里没有对应物，直接跳过。
        var url = panelURLHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if url.isEmpty {
            url = markersByChapter[index]?.first { $0.paragraph == paragraph }?.url ?? ""
        }
        if url.isEmpty,
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: book.bookUrl, index: index, identity: commentCacheIdentity
           ) {
            url = cached.markers.first { $0.paragraph == paragraph }?.url ?? ""
        }
        guard !url.isEmpty else {
            // 无 marker 地址（后端 2.0.17 之前 markers 不带 url）：回退后端接口。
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
        guard dpPageURL(panelURL: url, theme: "light", background: "") != nil else {
            return DpPanelResult(limit: limit, unavailableReason: "unsupported")
        }
        // 后端模式的段评只走面板 HTML 解析（与本地模式同款）。
        if let parsed = await localPanelComments(
            index: index, paragraph: paragraph, url: url,
            forceRefresh: forceRefresh, priority: priority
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

    /// 取某段面板首屏评论：raw 缓存（TTL+身份+URL）→ WKWebView 池取 HTML
    /// → 后台解析。刷新失败时可用过期缓存兜底并标记 stale。
    /// 与 LocalReaderDataProvider.localPanelComments 同款实现。
    private func localPanelComments(index: Int, paragraph: Int, url: String,
                                    forceRefresh: Bool,
                                    priority: CommentFetchPriority) async -> LocalDpPanelParser.ParsedPanel? {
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
        guard !Task.isCancelled,
              let pageURL = dpPageURL(panelURL: url, theme: "light", background: "") else {
            return stalePanel(cached)
        }
        let html = await DpWebPrefetcher.shared.fetchHTML(
            for: pageURL, timeout: 15, priority: priority, forceRefresh: forceRefresh
        )
        guard !Task.isCancelled, let html else { return stalePanel(cached) }
        let parsed = await Task.detached(priority: .utility) {
            LocalDpPanelParser.parse(html: html, baseURL: pageURL)
        }.value
        guard let parsed else { return stalePanel(cached) }
        ReaderCache.saveDpPanel(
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
    /// 与 LocalReaderDataProvider.applyPanelView 同款实现。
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
        // 1.9.129：本地同款——面板首屏若内嵌楼中楼则直接返回；没有内嵌
        // 数据时返回空，不再调后端 /reader3/getCommentReplies。
        var url = markersByChapter[index]?.first { $0.paragraph == paragraph }?.url ?? ""
        if url.isEmpty,
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: book.bookUrl, index: index, identity: commentCacheIdentity
           ) {
            url = cached.markers.first { $0.paragraph == paragraph }?.url ?? ""
        }
        guard !url.isEmpty,
              let parsed = await localPanelComments(
                  index: index, paragraph: paragraph, url: url,
                  forceRefresh: false, priority: .current
              ),
              let comment = parsed.comments.first(where: { $0.id == rootReviewId }),
              !comment.replies.isEmpty else {
            return DpRepliesResult()
        }
        let pageSize = 20
        let start = max(0, page - 1) * pageSize
        let slice = Array(comment.replies.dropFirst(start).prefix(pageSize))
        return DpRepliesResult(
            replies: slice,
            total: comment.replies.count,
            hasMore: start + slice.count < comment.replies.count
        )
    }

    func mediaURL(_ src: String) -> URL? {
        client.mediaURL(src)
    }

    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        // 1.9.129：本地同款——直接解析 panel 地址，不走 /reader3/dpPage。
        _ = theme
        _ = background
        return resolveSafeURL(panelURL, allowDataMedia: false)
    }

    /// 只放行 http/https（媒体另放行 data:image/audio）；相对地址按书籍/
    /// 书源地址解析；私网地址只允许与书籍/书源同 host，防异常书源把
    /// 面板/媒体指向内网其它服务。
    /// 与 LocalReaderDataProvider.resolveSafeURL 同款，基地址换成后端模式的
    /// 书籍地址（book.bookUrl）与书源地址（book.origin）。
    private func resolveSafeURL(_ raw: String, allowDataMedia: Bool) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if allowDataMedia,
           trimmed.hasPrefix("data:image/") || trimmed.hasPrefix("data:audio/") {
            return URL(string: trimmed)
        }
        let bases = [book.bookUrl, book.origin]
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
        markersByChapter = [:]
        return switched
    }

    func readerWebURL() -> URL? {
        client.readerWebURL(book: book)
    }
}
