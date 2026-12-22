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
    /// 后端与本地书源都有线路检测（后端是服务端测，本地是本机测）。
    var supportsSourceLines: Bool { get }
    /// 后端能直接返回原生段评；本地书源通常只有段评网页。
    var hasNativeComments: Bool { get }
    var commentsUnavailableMessage: String { get }
    /// 优化6 段评/本章说能力标注：支持/不支持/未验证。
    /// 不支持时界面明确显示原因，不用空列表冒充；
    /// 未验证时按实际标记走，不冒充支持也不冒充不支持。
    var commentCapabilityState: SourceCapabilityState { get }
    /// 不支持时的原因文案；支持/未验证为 nil。
    var commentsUnsupportedReason: String? { get }
    /// 评论缓存的来源身份：provider 类型、书源/线路、后端地址与书籍共同决定。
    /// 本地、后端、本地文件即使 bookUrl 相同也不能共用 DP/讨论/面板缓存。
    var commentCacheIdentity: String { get }
    /// 本地首屏 HTML 没有楼中楼数据时为 false，UI 不展示可点的空回复入口。
    var supportsCommentReplies: Bool { get }
    /// 作者说/本章说独立接口是否已到位：后端暂无
    /// getChapterComments/getAuthorNoteComments，恒 false 时
    /// App 侧开关/结构保留但真不发请求、不占整章等待；
    /// 接口到位后 provider 改 true 并实现 chapterInteraction。
    var supportsChapterInteraction: Bool { get }

    func chapters() async throws -> [Chapter]
    /// CT-B05：绕过后端目录缓存强制重抓（目录页下拉刷新、后台目录复核时用）。
    /// 默认实现就是 chapters()，后端模式见 BackendReaderDataProvider。
    func refreshChapters() async throws -> [Chapter]
    func content(index: Int, convert: String?) async throws -> String
    /// 带优先级的正文（孤岛分组口径）：本地书源 preload 走 preload lane、
    /// current/allComments 走 content lane，预加载不抢当前章的 runtime；
    /// 后端正文走 APIClient 不占 runtime lane，优先级仅作调用方意图标记。
    /// 旧签名默认按 .current 转发到这里，现有调用点不用改；
    /// ReaderView 集成方后续对邻章预加载传 .preload。
    func content(index: Int, convert: String?,
                 priority: CommentFetchPriority) async throws -> String
    func progress() async -> Progress?
    func saveProgress(index: Int, position: Int, chapterTitle: String) async
    func saveReadingTime(seconds: Int, chapters: Int) async
    func saveBookmark(index: Int, title: String, paragraph: Int, excerpt: String) async throws

    func chapterNotes() async throws -> [ChapterNote]
    func saveChapterNote(chapterIndex: Int, quote: String, note: String) async throws -> ChapterNote
    func deleteChapterNote(id: String) async throws

    func paragraphComments(index: Int) async throws -> DpCommentsResult
    /// 带优先级的段评标记：后端直拉 content() 在 markers lane 跑
    /// （preload 优先级走 preload lane），在本组 JS 内建段落 key 映射，
    /// 不与正文/面板/热评共用 WKWebView；旧签名默认 .current。
    func paragraphComments(index: Int,
                           priority: CommentFetchPriority) async throws -> DpCommentsResult
    /// 整章热评批量拉取：后端一次请求带回全部段热评首条；
    /// 本地书源优化1起各段并行 qget /qddp/api?sort=1 精确取
    /// 全段最热，单段失败进 failedParagraphs 留空。
    /// 默认实现抛错，调用方回退到逐段拉取。
    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult
    /// 带优先级的整章批量：预加载传 .preload 分道记账，不占当前章名额。
    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int,
                            priority: CommentFetchPriority) async throws -> ChapterHotCommentsResult
    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult
    func commentReplies(index: Int, paragraph: Int, rootReviewId: String, page: Int) async throws -> DpRepliesResult
    /// 四组互动的本章说/作者说预留组（孤岛 chapter/authorNote）：
    /// 后端新接口未到前默认实现返回空，单项失败留空、不阻塞整章；
    /// 接口到位后在具体 provider 里实现，ReaderView 不再改。
    func chapterInteraction(index: Int) async -> ChapterInteractionResult
    /// 带优先级的本章说/作者说预留组：接口到位后 qget 走 author lane
    /// （preload 优先级走 preload lane）；无接口时仍返回空、单项失败
    /// 留空不阻塞整章。旧签名默认 .current。
    func chapterInteraction(index: Int,
                            priority: CommentFetchPriority) async -> ChapterInteractionResult
    /// 三期 本章说独立分页（孤岛 chapter 操作）：page 从 1 起，
    /// hasMore 判定顺序 hasMore→!isEnd→条数×page<total→非空
    /// （ChapterCommentsPage.hasMore 已按此口径）。后端接口未到前
    /// 默认返回 nil，UI 回退现有 discussions 拆分分页，不造假数据；
    /// 接口到位后在具体 provider 实现（/reader3 只加不改，
    /// 预留 POST getChapterComments / getAuthorNoteComments）。
    func chapterCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage?
    /// 三期 作者说评论独立分页（孤岛 authorNoteComments，起点
    /// paragraphId=-10）：口径同上，默认 nil 回退四组预留结果。
    func authorNoteCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage?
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
    /// 新签名默认实现转发旧签名：只实现了旧签名的 conformer 行为不变；
    /// 本工程两个 provider 都实现新签名并让旧签名按 .current 转发过来，
    /// 协议 requirement 保证经协议调用时走动态派发、不落到默认实现。
    func content(index: Int, convert: String?,
                 priority: CommentFetchPriority) async throws -> String {
        _ = priority
        return try await content(index: index, convert: convert)
    }

    func paragraphComments(index: Int,
                           priority: CommentFetchPriority) async throws -> DpCommentsResult {
        _ = priority
        return try await paragraphComments(index: index)
    }

    func chapterInteraction(index: Int,
                            priority: CommentFetchPriority) async -> ChapterInteractionResult {
        _ = priority
        return await chapterInteraction(index: index)
    }

    func refreshChapters() async throws -> [Chapter] {
        try await chapters()
    }

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult {
        throw ReaderProviderError.unsupported
    }

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int,
                            priority: CommentFetchPriority) async throws -> ChapterHotCommentsResult {
        try await chapterHotComments(index: index, paragraphs: paragraphs, limit: limit)
    }

    var supportsChapterInteraction: Bool { false }

    /// 默认能力标注：有原生段评算支持；否则未验证
    /// （本地文件/规则源在各自 provider 里覆盖为不支持）。
    var commentCapabilityState: SourceCapabilityState {
        hasNativeComments ? .supported : .unverified
    }

    var commentsUnsupportedReason: String? { nil }

    func chapterInteraction(index: Int) async -> ChapterInteractionResult {
        .empty
    }

    func chapterCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? { nil }

    func authorNoteCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? { nil }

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


/// 三种本地书源到阅读 provider 的唯一出口。只查 APP 本地池，
/// 不读取或请求后端源、密钥；调用方负责决定是否需要后端用户数据。
@MainActor
enum LocalSourceReaderFactory {
    static func make(
        origin: String, bookUrl: String, name: String, author: String,
        tocUrl: String = "", coverUrl: String = "", intro: String = "",
        kind: String = "", lastChapter: String = "", sourceName: String = ""
    ) -> (any ReaderDataProvider)? {
        guard !origin.isEmpty,
              let source = OfflineSourceStore.shared.sources.first(
                where: { $0.bookSourceUrl == origin }) else {
            Diagnostics.shared.record("SOURCE", "APP 本地未找到书源，无法阅读：\(origin)")
            return nil
        }
        if source.isCaySource {
            guard let data = source.rawJSON.data(using: .utf8),
                  let root = try? CayJSON.parse(data),
                  let caySource = try? CayBookSource.decode(root) else {
                Diagnostics.shared.record("SOURCE", "Cay 本地书源定义无法解析：\(source.name)")
                return nil
            }
            let meta: CayBookMeta
            if let decoded = try? CayOfflineURLCodec.decodeBook(
                bookUrl, sourceID: caySource.id) {
                meta = decoded
            } else {
                // 兼容后端书架里只保存了 Cay 真实书籍 ID/原始 URL 的旧记录。
                let identifier = CaySourceBridge.numericBookID(from: bookUrl) ?? bookUrl
                meta = CayBookMeta(
                    id: identifier, name: name, author: author,
                    cover: coverUrl, intro: intro, kind: kind,
                    lastChapter: lastChapter, url: bookUrl)
            }
            return CayReaderDataProvider(source: caySource, bookMeta: meta)
        }
        let referer: String = {
            guard let url = URL(string: origin),
                  let scheme = url.scheme, let host = url.host else { return "" }
            return "\(scheme)://\(host)/"
        }()
        let localBook = OfflineSearchBook(
            name: name, author: author, bookUrl: bookUrl,
            tocUrl: tocUrl, coverUrl: coverUrl, intro: intro, kind: kind,
            lastChapter: lastChapter, sourceID: source.id,
            sourceName: sourceName.isEmpty ? source.name : sourceName,
            referer: referer,
            mediaType: source.mediaType)
        return LocalReaderDataProvider(localBook: localBook)
    }
}

/// 后端模式适配器：APP 本地书源执行 + 后端用户数据。
///
/// 书源、密钥、替换规则、目录、正文、段评/热评/本章说全部使用
/// APP 本地已导入的书源；这里的 `client` 只负责后端书架元数据、
/// 后端 TXT 正文、用户书签/笔记/阅读时长和阅读进度双向同步。
/// 两种阅读模式共用同一份本地书源能力，不存在“后端源副本”。
@MainActor
final class BackendReaderDataProvider: ReaderDataProvider {
    private let client: APIClient
    private(set) var book: Book
    /// 本地书源委托（非 TXT 书）：规则源 / WebView 走
    /// LocalReaderDataProvider，Cay 走原生 CayReaderDataProvider。
    /// 只按 book.origin 在当前 APP 本地书源中精确查找，换源后重建。
    /// 后端 TXT 导入书没有书源，恒为 nil。
    private var local: (any ReaderDataProvider)?
    private var localOrigin = ""

    let kind: ReaderProviderKind = .server
    let supportsRemoteProgress = true
    let supportsSourceLines = true
    let hasNativeComments = true
    let commentsUnavailableMessage = "没有取到段评内容"
    let supportsCommentReplies = true
    let supportsChapterInteraction = true

    var commentCapabilityState: SourceCapabilityState {
        if book.isLocalUpload { return .unsupported }
        return local?.commentCapabilityState ?? .unverified
    }

    var commentsUnsupportedReason: String? {
        if book.isLocalUpload { return "导入的本地书没有段评" }
        return local?.commentsUnsupportedReason
    }

    /// 评论缓存身份与本地模式同一套（本地 provider 的 identity）：
    /// 同一本书同一书源两模式共用 App 本地缓存，不与后端缓存混。
    var commentCacheIdentity: String {
        if let local { return local.commentCacheIdentity }
        return "server|\(client.baseURL.absoluteString)|\(book.origin)|\(book.bookUrl)"
    }

    init(book: Book, client: APIClient) {
        self.book = book
        self.client = client
    }

    /// 在当前 APP 本地书源中查找并构建委托。这里绝不访问后端，
    /// 也不得用后端书源补齐；本地没有安装对应源时返回 nil，
    /// 调用方明确提示用户导入或启用书源。
    @discardableResult
    private func resolveLocal() async -> (any ReaderDataProvider)? {
        guard !book.isLocalUpload, !book.origin.isEmpty else { return nil }
        if let local, localOrigin == book.origin { return local }
        guard let provider = LocalSourceReaderFactory.make(
            origin: book.origin, bookUrl: book.bookUrl, name: book.name,
            author: book.author, tocUrl: book.tocUrl, coverUrl: book.coverUrl,
            intro: book.intro, kind: book.kind,
            lastChapter: book.latestChapterTitle, sourceName: book.originName
        ) else { return nil }
        local = provider
        localOrigin = book.origin
        return provider
    }

    private func requireLocal() async throws -> any ReaderDataProvider {
        guard let local = await resolveLocal() else {
            let name = book.originName.isEmpty ? book.origin : book.originName
            throw APIError(
                message: "APP 本地没有找到书源「\(name)」。请先在书源管理导入或启用对应书源；后端不提供书源。")
        }
        return local
    }

    // MARK: - 目录 / 正文（APP 本地书源；仅后端 TXT 从后端取）

    func chapters() async throws -> [Chapter] {
        if book.isLocalUpload {
            do {
                return try await client.chapters(book: book)
            } catch let error as APIError where error.message.contains("书源不存在") {
                // 本地上传书目录缓存丢了：服务端本地重识别后再取。
                _ = try await client.reparseBookToc(bookUrl: book.bookUrl)
                return try await client.chapters(book: book)
            }
        }
        let list = try await requireLocal().chapters()
        book.totalChapterNum = list.count
        return list
    }

    func refreshChapters() async throws -> [Chapter] {
        // 本地直连每次都现拉书源目录，refresh 与 chapters 同路；
        // TXT 目录只来自文件，直接取后端缓存目录。
        try await chapters()
    }

    func content(index: Int, convert: String?) async throws -> String {
        try await content(index: index, convert: convert, priority: .current)
    }

    func content(index: Int, convert: String?,
                 priority: CommentFetchPriority) async throws -> String {
        if book.isLocalUpload {
            return try await client.content(
                book: book, index: index, convert: convert)
        }
        // 正文和替换规则都完全由 APP 本地书源能力处理。
        return try await requireLocal().content(
            index: index, convert: convert, priority: priority)
    }

    // MARK: - 阅读进度（双向同步，新进度为准）

    /// 已知的服务端时间（毫秒）：服务端拒写旧时间戳，设备时钟慢时
    /// 按 Lamport 发 max(设备时间, 服务端时间 + 1)。
    private var lastKnownServerTimeMs = 0
    private var lastRejectionNotice: (index: Int, position: Int, at: Date)?

    func progress() async -> Progress? {
        let server = try? await client.bookProgress(book: book)
        if let server, server.updatedAt > 0 {
            lastKnownServerTimeMs = max(lastKnownServerTimeMs, server.updatedAt)
        }
        let localSnap = ReaderCache.loadLocalProgress(bookUrl: book.bookUrl)
        // 同一本小说以阅读的新进度为准：本地更新就把本地推回后端，
        // 后端更新就落本地快照；两边一样新直接用后端那份。
        if let localSnap, localSnap.updatedAt > (server?.updatedAt ?? 0) {
            let local = Progress(
                bookUrl: book.bookUrl, index: localSnap.index,
                position: localSnap.position,
                chapterTitle: localSnap.chapterTitle,
                updatedAt: localSnap.updatedAt, device: "app:ios",
                accepted: true)
            Task { await pushProgress(local) }
            return local
        }
        if let server {
            ReaderCache.saveLocalProgress(
                bookUrl: book.bookUrl, index: server.index,
                position: server.position, chapterTitle: server.chapterTitle,
                updatedAt: server.updatedAt)
            return server
        }
        if let localSnap {
            return Progress(
                bookUrl: book.bookUrl, index: localSnap.index,
                position: localSnap.position,
                chapterTitle: localSnap.chapterTitle,
                updatedAt: localSnap.updatedAt, device: "app:ios",
                accepted: true)
        }
        return nil
    }

    private func pushProgress(_ progress: Progress) async {
        // 问题1：推回后端保留快照原时间戳。旧写法走
        // saveProgress 把 updatedAt 重刷为当前时间，一份旧
        // 快照每次开章都被刷新成「最新」，长期压过书架
        // 记录、恢复目标跳章且自我 perpetuating。
        await saveProgress(
            index: progress.index, position: progress.position,
            chapterTitle: progress.chapterTitle,
            preservingUpdatedAt: progress.updatedAt)
    }

    func saveProgress(index: Int, position: Int, chapterTitle: String) async {
        await saveProgress(
            index: index, position: position,
            chapterTitle: chapterTitle, preservingUpdatedAt: nil)
    }

    private func saveProgress(index: Int, position: Int,
                              chapterTitle: String,
                              preservingUpdatedAt: Int?) async {
        // 本地先落快照（ReaderView 已双写，这里再保一份同口径），
        // 本地委托的离线进度键同步更新，两模式同一本书进度一致。
        // preservingUpdatedAt 非空 = 推旧快照：本地快照/离线键
        // 时间戳都不重刷，只把原记录原样推回后端。
        let nowMs = preservingUpdatedAt
            ?? Int(Date().timeIntervalSince1970 * 1000)
        ReaderCache.saveLocalProgress(
            bookUrl: book.bookUrl, index: index, position: position,
            chapterTitle: chapterTitle, updatedAt: nowMs)
        if preservingUpdatedAt == nil, let local = await resolveLocal() {
            await local.saveProgress(
                index: index, position: position, chapterTitle: chapterTitle)
        }
        book.durChapterIndex = index
        book.durChapterPos = position
        book.durChapterTitle = chapterTitle
        let stamp = max(nowMs, lastKnownServerTimeMs + 1)
        do {
            let result = try await client.saveProgress(
                book: book, index: index, position: position,
                chapterTitle: chapterTitle, clientUpdatedAt: stamp)
            if result.updatedAt > 0 {
                lastKnownServerTimeMs = max(lastKnownServerTimeMs, result.updatedAt)
            }
            if result.accepted == false {
                noteRejectedProgress(result)
            }
        } catch {
            Diagnostics.shared.record(
                "SYNC", "保存进度失败：\(error.localizedDescription)")
        }
    }

    private func noteRejectedProgress(_ progress: Progress) {
        if let last = lastRejectionNotice,
           last.index == progress.index, last.position == progress.position,
           Date().timeIntervalSince(last.at) < 120 {
            return
        }
        lastRejectionNotice = (progress.index, progress.position, Date())
        Diagnostics.shared.record(
            "SYNC",
            "进度被服务端拒绝，已采用服务端位置 index=\(progress.index) pos=\(progress.position)")
        // 服务端那份更新：落本地快照，阅读器采用它。
        ReaderCache.saveLocalProgress(
            bookUrl: book.bookUrl, index: progress.index,
            position: progress.position, chapterTitle: progress.chapterTitle,
            updatedAt: progress.updatedAt)
        NotificationCenter.default.post(name: .phProgressRejected, object: progress)
    }

    func saveReadingTime(seconds: Int, chapters: Int) async {
        try? await client.saveReadingTime(
            bookUrl: book.bookUrl, seconds: seconds, chapters: chapters)
    }

    // MARK: - 书签 / 笔记（用户数据同步，非书源转发，保留后端）

    func saveBookmark(index: Int, title: String, paragraph: Int,
                      excerpt: String) async throws {
        try await client.saveBookmark(
            book: book, index: index, title: title,
            paragraph: paragraph, excerpt: excerpt)
    }

    func chapterNotes() async throws -> [ChapterNote] {
        try await client.chapterNotes(bookUrl: book.bookUrl)
    }

    func saveChapterNote(chapterIndex: Int, quote: String,
                         note: String) async throws -> ChapterNote {
        try await client.saveChapterNote(
            bookUrl: book.bookUrl, chapterIndex: chapterIndex,
            quote: quote, note: note)
    }

    func deleteChapterNote(id: String) async throws {
        try await client.deleteChapterNote(bookUrl: book.bookUrl, id: id)
    }

    // MARK: - 评论（全部本地直连委托）

    func paragraphComments(index: Int) async throws -> DpCommentsResult {
        try await paragraphComments(index: index, priority: .current)
    }

    func paragraphComments(index: Int,
                           priority: CommentFetchPriority) async throws -> DpCommentsResult {
        guard !book.isLocalUpload else {
            return DpCommentsResult(markers: [], cards: [])
        }
        return try await requireLocal().paragraphComments(
            index: index, priority: priority)
    }

    func chapterHotComments(index: Int, paragraphs: [Int],
                            limit: Int) async throws -> ChapterHotCommentsResult {
        try await chapterHotComments(
            index: index, paragraphs: paragraphs, limit: limit,
            priority: .current)
    }

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int,
                            priority: CommentFetchPriority) async throws -> ChapterHotCommentsResult {
        guard !book.isLocalUpload else {
            return ChapterHotCommentsResult(
                discussions: [], failedParagraphs: paragraphs)
        }
        return try await requireLocal().chapterHotComments(
            index: index, paragraphs: paragraphs, limit: limit,
            priority: priority)
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int,
                               limit: Int, tab: String, sort: String,
                               panelURLHint: String?, forceRefresh: Bool,
                               priority: CommentFetchPriority) async throws -> DpPanelResult {
        guard !book.isLocalUpload else {
            return DpPanelResult(limit: limit, unavailableReason: "unsupported")
        }
        return try await requireLocal().paragraphCommentPanel(
            index: index, paragraph: paragraph, offset: offset, limit: limit,
            tab: tab, sort: sort, panelURLHint: panelURLHint,
            forceRefresh: forceRefresh, priority: priority)
    }

    func commentReplies(index: Int, paragraph: Int, rootReviewId: String,
                        page: Int) async throws -> DpRepliesResult {
        guard !book.isLocalUpload else { return DpRepliesResult() }
        return try await requireLocal().commentReplies(
            index: index, paragraph: paragraph,
            rootReviewId: rootReviewId, page: page)
    }

    func chapterInteraction(index: Int) async -> ChapterInteractionResult {
        await chapterInteraction(index: index, priority: .current)
    }

    func chapterInteraction(index: Int,
                            priority: CommentFetchPriority) async -> ChapterInteractionResult {
        guard !book.isLocalUpload,
              let local = await resolveLocal() else { return .empty }
        return await local.chapterInteraction(index: index, priority: priority)
    }

    func chapterCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        guard !book.isLocalUpload,
              let local = await resolveLocal() else { return nil }
        return await local.chapterCommentsPage(index: index, page: page)
    }

    func authorNoteCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        guard !book.isLocalUpload,
              let local = await resolveLocal() else { return nil }
        return await local.authorNoteCommentsPage(index: index, page: page)
    }

    // MARK: - 媒体 / 线路 / 换源（APP 本地书源）

    func mediaURL(_ src: String) -> URL? {
        // 正文图片直连原图，不走后端代理；本地上传书的封面等
        // 书籍信息图片仍走后端（相对地址按后端解析）。
        if book.isLocalUpload { return client.mediaURL(src) }
        if let local { return local.mediaURL(src) }
        return URL(string: src)
    }

    func dpPageURL(panelURL: String, theme: String, background: String) -> URL? {
        _ = theme
        _ = background
        guard let url = URL(string: panelURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    func sourceLines() async throws -> SourceLinesResult? {
        guard !book.isLocalUpload else { return nil }
        return try await requireLocal().sourceLines()
    }

    func setSourceLine(_ lineURL: String) async throws {
        try await requireLocal().setSourceLine(lineURL)
    }

    func availableSources() async throws -> [SwitchCandidate] {
        // 换源候选只来自 APP 本地已启用的书源，不经后端同步/搜索。
        return try await requireLocal().availableSources()
    }

    func switchSource(_ candidate: SwitchCandidate) async throws -> Book {
        let local = try await requireLocal()
        let previousBook = book
        let switchedLocal = try await local.switchSource(candidate)
        // 换源由 APP 本地书源执行。后端书仓只保存书籍元数据：先保存
        // 新来源下的书籍记录（保留当前进度），再删除旧记录。不能再调
        // setBookSource：那条路由会要求后端存在同 origin 的书源并由
        // 后端运行规则，而两种模式下执行书源的都是 APP 本地引擎。
        var updated = book
        updated.bookUrl = switchedLocal.bookUrl
        updated.origin = candidate.origin
        updated.originName = candidate.originName
        updated.tocUrl = candidate.tocUrl
        if !candidate.coverUrl.isEmpty { updated.coverUrl = candidate.coverUrl }
        updated.totalChapterNum = switchedLocal.totalChapterNum
        do {
            book = try await client.saveBook(updated)
            // 后端回包可能缺 tocUrl/来源名，以候选的本地信息补齐。
            if book.tocUrl.isEmpty { book.tocUrl = candidate.tocUrl }
            if book.originName.isEmpty { book.originName = candidate.originName }
            if book.bookUrl != previousBook.bookUrl {
                do {
                    try await client.deleteBooks([previousBook])
                } catch {
                    // 新记录已经保存成功；旧记录清理失败不能撤销本地换源。
                    Diagnostics.shared.record(
                        "SYNC", "换源后清理后端旧书籍记录失败：\(error.localizedDescription)")
                }
            }
        } catch {
            // 元数据保存失败不丢本地换源结果：先按本地新源读；如实记诊断。
            Diagnostics.shared.record(
                "SYNC", "换源保存后端书籍元数据失败，先本地阅读：\(error.localizedDescription)")
            book = updated
        }
        self.local = nil
        localOrigin = ""
        _ = await resolveLocal()
        return book
    }

    func readerWebURL() -> URL? {
        URL(string: book.bookUrl)
    }
}
