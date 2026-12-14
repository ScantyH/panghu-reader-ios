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
    /// 后端 2.0.19 已有本章说/作者说独立接口。
    let supportsChapterInteraction = true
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
            let list = try await client.chapters(book: book)
            chapterURLByIndex = Dictionary(list.map { ($0.index, $0.url) },
                                           uniquingKeysWith: { first, _ in first })
            return list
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
        try await content(index: index, convert: convert, priority: .current)
    }

    func content(index: Int, convert: String?,
                 priority: CommentFetchPriority) async throws -> String {
        // 后端正文走 APIClient，不占书源 runtime lane；priority 只标记
        // 当前章/预加载意图（本地 provider 才按它分 content/preload lane）。
        _ = priority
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
        try await paragraphComments(index: index, priority: .current)
    }

    func paragraphComments(index: Int,
                           priority: CommentFetchPriority) async throws -> DpCommentsResult {
        // 1.9.168 孤岛四组并行：段评数直拉（手机跑书源解析）与后端
        // 解析两路同发，先到非空者胜出并取消另一路，不再直拉串行
        // 等满才发后端。两路都空/失败才抛后端错误，调用方按空重试。
        let client = self.client
        let book = self.book
        // 1.9.171 真竞速：先到非空者胜出立刻返回，不再等直拉
        // content() 跑满 60 秒（withTaskGroup 假竞速是开屏一分钟主因）。
        // 落败路被取消，迟到结果被 TrueRace 丢弃不写状态。
        let outcome = try await TrueRace.firstAcceptable(
            seconds: 8,
            operations: [
                { @MainActor in
                    await self.directParagraphComments(index: index, priority: priority)
                },
                { @MainActor in
                    let result = try await client.paragraphComments(book: book, index: index)
                    return DpCommentsResult(
                        markers: result.markers, cards: [],
                        cacheSavedAt: result.cacheSavedAt) as DpCommentsResult?
                }
            ],
            isAcceptable: { $0?.markers.isEmpty == false })
        if let winner = outcome.winner, let result = winner {
            markersByChapter[index] = result.markers
            Task { await ensureSourceKey() }
            return result
        }
        var backendError: Error?
        var emptyResult: DpCommentsResult?
        for settled in outcome.settled {
            switch settled {
            case .success(let result):
                if let result { emptyResult = result }
            case .failure(let error):
                if !(error is CancellationError) { backendError = error }
            }
        }
        if let emptyResult { return emptyResult }
        if let backendError { throw backendError }
        return DpCommentsResult(markers: [], cards: [])
    }

    /// 后端模式书源密钥同步/轮换（目标10）：为空、过期
    /// （7 天）或被标记失效时从后端 getBookSourceKey 重拉，
    /// 与 OfflineSourceStore.refreshSourceKey 同口径——优先
    /// 直接委托它（单飞+60 秒冷却+换钥重置运行时）；本地
    /// 模式/实例未配置时 Store 拉不了，退回本 provider 的
    /// client 直拉（同单飞+冷却+noteKeyRefreshed）。
    /// 密钥只写 OfflineSourceVars，永不进日志/缓存/聊天。
    private var keySyncTask: Task<Void, Never>?
    private var keySyncLastAttempt: Date?
    func ensureSourceKey() async {
        let origin = book.origin
        guard !origin.isEmpty, !origin.hasPrefix("local://"),
              OfflineSourceVars.keyNeedsRefresh(sourceURL: origin)
        else { return }
        if let task = keySyncTask { await task.value; return }
        let oldKey = OfflineSourceVars.key(for: origin)
        let defaults = UserDefaults.standard
        let storeRouteAvailable = !defaults.bool(forKey: "localMode")
            && (defaults.string(forKey: "instance")
                .flatMap { APIClient.normalizeBase($0) } != nil)
        let client = self.client
        let task = Task {
            if storeRouteAvailable {
                _ = await OfflineSourceStore.shared
                    .refreshSourceKey(sourceURL: origin)
            } else {
                // Store 路由不可用时的同口径直拉：非空旧钥
                // 60 秒冷却，防失效标记下连打后端。
                if !oldKey.isEmpty, let last = self.keySyncLastAttempt,
                   Date().timeIntervalSince(last) < 60 {
                    return
                }
                self.keySyncLastAttempt = Date()
                guard let result = try? await client.bookSourceKey(url: origin),
                      result.hasKey, !result.key.isEmpty else { return }
                // 逐键合并写入，不抹掉其它 lane 刚写的 key/token。
                OfflineSourceVars.update(sourceURL: origin) { vars in
                    vars["密钥"] = result.key
                    vars["key"] = result.key
                }
                OfflineSourceVars.noteKeyRefreshed(sourceURL: origin)
                if result.key != oldKey {
                    OfflineSourceStore.shared.resetRuntime(origin)
                }
            }
            // 换钥后本 provider 缓存的直拉 runtime 盒作废，
            // 下次取用按新钥重建；同值只清失效标记不打扰在途。
            let newKey = OfflineSourceVars.key(for: origin)
            if !newKey.isEmpty, newKey != oldKey {
                self.directRuntimeTasks = [:]
                DiagnosticsLog.shared.log(.auth, "书源密钥已轮换 直拉运行时已重置")
            }
        }
        keySyncTask = task
        await task.value
        keySyncTask = nil
    }

// MARK: - 1.9.154 孤岛直拉（手机直连评论接口，后端只兜底）

    private var chapterURLByIndex: [Int: String] = [:]
    /// 按 lane 分开的直拉 runtime 在途/缓存任务（孤岛分组口径）：
    /// markers/panel/hot/author/preload 各用各的 WKWebView，组间并行、
    /// 组内串行；共享登录/Cookie/vars/cache，JS 堆状态不跨组共享。
    /// 用 box 包 Task 才能按身份判断「字典里还是不是我这一份」，
    /// 切线/换源清表后旧任务完成不会误删新任务。
    private final class DirectRuntimeTaskBox {
        let task: Task<(any OfflineBookRuntime)?, Never>
        init(_ task: Task<(any OfflineBookRuntime)?, Never>) { self.task = task }
    }
    private var directRuntimeTasks: [OfflineRuntimeLane: DirectRuntimeTaskBox] = [:]
    /// 切线/换源代次：清表时递增，旧代次的在途取用醒后直接放弃，
    /// 不把旧线路/旧书源的 runtime 交给新身份的调用。
    private var directRuntimeGeneration = 0

    /// 优先级 → lane：预加载一律走 preload lane，不抢当前章的组；
    /// 其余优先级走该组自己的 lane（markers/panel/hot/author）。
    private func directLane(group: OfflineRuntimeLane,
                            priority: CommentFetchPriority) -> OfflineRuntimeLane {
        priority == .preload ? .preload : group
    }

    /// 清全部 lane 的直拉任务并重置池中全部 lane（切线/换源时用）：
    /// markers 映射只活在各 lane 的 JS 里，线路/书源一变全部作废。
    private func resetDirectRuntimes(origin: String) {
        directRuntimeGeneration += 1
        directRuntimeTasks = [:]
        inflightDirectPanels = [:]
        markersByChapter = [:]
        chapterURLByIndex = [:]
        if !origin.isEmpty, !origin.hasPrefix("local://") {
            OfflineSourceStore.shared.resetRuntime(origin)
        }
    }

    /// 在手机上起书源运行时：书源 JSON 从后端取（不含密钥），密钥走
    /// getBookSourceKey 存本地变量表，签名在书源 JS 里完成，与孤岛同路。
    /// lane 决定用哪一组的 WKWebView，同 lane 复用、不同 lane 并行。
    private func directRuntime(lane: OfflineRuntimeLane) async -> (any OfflineBookRuntime)? {
        let generation = directRuntimeGeneration
        if let box = directRuntimeTasks[lane] {
            let runtime = await box.task.value
            // 切线/换源后旧代次结果作废，不交回调用方。
            guard generation == directRuntimeGeneration else { return nil }
            if let runtime, runtime.isReady, !runtime.isPoisoned {
                return runtime
            }
            // 取不到/已毒化（8 秒竞速超时僵尸）不缓存：清掉自己这一份，
            // 落到下面重建；毒化 runtime 由 Store 取用时 dispose 重建。
            if directRuntimeTasks[lane] === box {
                directRuntimeTasks[lane] = nil
            }
            if runtime == nil { return nil }
        }
        let origin = book.origin
        guard !origin.isEmpty, !origin.hasPrefix("local://") else { return nil }
        let client = self.client
        let task = Task<(any OfflineBookRuntime)?, Never> { @MainActor in
            await self.ensureSourceKey()
            guard let raw = try? await client.bookSourceRaw(url: origin),
                  let dict = raw as? [String: Any] else { return nil }
            let html = dict["html"] as? String ?? ""
            let searchUrl = dict["searchUrl"] as? String ?? ""
            guard !html.isEmpty || !searchUrl.isEmpty else { return nil }
            let rawJSON = (try? JSONSerialization.data(withJSONObject: dict))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let source = OfflineSource(
                bookSourceUrl: origin,
                name: dict["bookSourceName"] as? String ?? "",
                group: dict["bookSourceGroup"] as? String ?? "",
                html: html,
                searchUrl: searchUrl,
                loginUrl: dict["loginUrl"] as? String ?? "",
                rawJSON: rawJSON,
                rewrites: [],
                fileID: "",
                fileName: ""
            )
            return try? await OfflineSourceStore.shared.runtime(for: source, lane: lane)
        }
        let box = DirectRuntimeTaskBox(task)
        directRuntimeTasks[lane] = box
        let runtime = await task.value
        guard generation == directRuntimeGeneration else { return nil }
        if runtime == nil, directRuntimeTasks[lane] === box {
            directRuntimeTasks[lane] = nil
        }
        return runtime
    }

    /// 直拉整章标记：手机跑书源 content() 拿原始正文，本地解析 dp 标记。
    /// content() 在 markers lane 跑（preload 优先级走 preload lane），
    /// 段落 key 映射建在本组 JS 内，不借正文组的 JS 堆状态。
    private func directParagraphComments(index: Int,
                                         priority: CommentFetchPriority = .current) async -> DpCommentsResult? {
        var chapterURL = chapterURLByIndex[index] ?? ""
        if chapterURL.isEmpty {
            _ = try? await chapters()
            chapterURL = chapterURLByIndex[index] ?? ""
        }
        let lane = directLane(group: .markers, priority: priority)
        guard !Task.isCancelled, !chapterURL.isEmpty, let runtime = await directRuntime(lane: lane) else { return nil }
        guard let raw = try? await runtime.content(chapterUrl: chapterURL),
              !raw.isEmpty else { return nil }
        let parsed = await Task.detached(priority: .utility) {
            LocalDpParser.parse(raw)
        }.value
        let markers = DpMarker.normalized(parsed.markers.map {
            DpMarker(paragraph: $0.paragraph, count: $0.count, url: $0.url)
        })
        guard !markers.isEmpty, !Task.isCancelled else { return nil }
        markersByChapter[index] = markers
        return DpCommentsResult(markers: markers, cards: [])
    }

    /// 直拉在途合并表：同段同参数并发只发一次 qget（孤岛相同在途
    /// 请求合并）；等待者取消不取消共享任务。entry 记录等待者里
    /// 最高的优先级：低优先级先发、高优先级后加入时可提升——
    /// qget 的 lane 按提升后的优先级选（preload 提升到 current 后
    /// 改走 panel/hot lane，不再占 preload 组）；但限流器排队道
    /// 没有提升 API，已在 qget 闸排队/已发出的请求无法中途换道，
    /// 只能共享其结果（release 仍按 acquire 时的优先级记账）。
    private final class InflightDirectPanel {
        var priority: CommentFetchPriority
        var task: Task<DpPanelResult?, Never>?
        init(priority: CommentFetchPriority) { self.priority = priority }
    }
    private var inflightDirectPanels: [String: InflightDirectPanel] = [:]

    /// group 区分面板组（.panel）；热评兜底已改 HTML 直拉不走 qget，
    /// preload 优先级统一改走 .preload lane。
    private func directPanel(markerURL: String, offset: Int, limit: Int,
                             tab: String, sort: String,
                             priority: CommentFetchPriority = .current,
                             group: OfflineRuntimeLane = .panel) async -> DpPanelResult? {
        // 去重 key 补 bookUrl 与评论缓存 identity（含书源/线路/后端地址）：
        // 换源/切线后同 marker 地址也不与旧身份的在途请求合并；
        // 再带 group，面板与热评兜底不跨组共用一次 qget。
        let key = "\(commentCacheIdentity)|\(book.bookUrl)|\(group.rawValue)"
            + "|\(markerURL)|\(offset)|\(limit)|\(tab)|\(sort)"
        if let existing = inflightDirectPanels[key], let task = existing.task {
            // 等待者优先级提升：只升不降，共享任务在选 lane 前会读到。
            if priority > existing.priority { existing.priority = priority }
            return await task.value
        }
        let entry = InflightDirectPanel(priority: priority)
        let task = Task<DpPanelResult?, Never> { @MainActor in
            defer {
                if self.inflightDirectPanels[key] === entry {
                    self.inflightDirectPanels[key] = nil
                }
            }
            // qget 独立闸分道：预加载直拉最多占 3，当前章恒有空位。
            // acquire 优先级在入队时定死，等待者后提升不改这一道。
            let acquirePriority = entry.priority
            guard await CommentRequestLimiter.qget.acquire(priority: acquirePriority)
            else { return nil }
            // 选 lane 时再读 entry.priority：排队期间被 current 等待者
            // 提升过就走 panel/hot lane，没提升的 preload 走 preload lane。
            let lane = self.directLane(group: group, priority: entry.priority)
            let result = await self.directPanelRaw(
                markerURL: markerURL, offset: offset, limit: limit,
                tab: tab, sort: sort, lane: lane)
            CommentRequestLimiter.qget.release(priority: acquirePriority)
            return result
        }
        entry.task = task
        inflightDirectPanels[key] = entry
        return await task.value
    }

    /// 直拉单段面板：marker 地址改 /qddp/api，qget 带签名直连起点接口。
    /// lane 由调用方按组别/优先级定（panel/hot/preload），组内串行。
    private func directPanelRaw(markerURL: String, offset: Int, limit: Int,
                                tab: String, sort: String,
                                lane: OfflineRuntimeLane) async -> DpPanelResult? {
        guard var components = URLComponents(string: markerURL) else { return nil }
        if components.path.hasSuffix("/qddp") {
            components.path += "/api"
        } else if components.path.hasSuffix("/qddp/") {
            components.path += "api"
        }
        var items = components.queryItems ?? []
        items.removeAll { ["tab", "pg", "pz", "offset", "sort"].contains($0.name) }
        items.append(URLQueryItem(name: "tab", value: tab))
        items.append(URLQueryItem(name: "pg", value: String(offset / max(1, limit) + 1)))
        items.append(URLQueryItem(name: "pz", value: String(limit)))
        items.append(URLQueryItem(name: "offset", value: String(offset)))
        if sort == "new" { items.append(URLQueryItem(name: "sort", value: "0")) }
        if sort == "hot" { items.append(URLQueryItem(name: "sort", value: "1")) }
        components.queryItems = items
        guard let apiURL = components.url,
              let runtime = await directRuntime(lane: lane) else { return nil }
        // qget 8 秒短超时竞速在 runtime 内部（取到组内串行闸后才计时，
        // 排队等待不算超时）：超时它已 markPoisoned 隔离僵尸，这里见
        // 已毒化再幂等确认一次，确保该 lane 下次取用时 dispose 重建、
        // 不还池复用；不按本处耗时误杀只是排队久的正常调用。
        let qgetText: String? = (try? await runtime.qget(apiURL.absoluteString)) ?? nil
        if qgetText == nil, runtime.isPoisoned {
            runtime.markPoisoned()
        }
        guard let text = qgetText,
              let data = text.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let dataDict = payload["Data"] as? [String: Any] ?? payload["data"] as? [String: Any] ?? [:]
        let rawList = dataDict["DataList"] as? [Any] ?? dataDict["dataList"] as? [Any]
            ?? dataDict["data"] as? [Any] ?? dataDict["list"] as? [Any] ?? []
        let comments = rawList.compactMap { ($0 as? [String: Any]).map(mapDirectComment) }
        guard !comments.isEmpty else { return nil }
        let total = max(reviewJSONInt(dataDict["TotalCount"] ?? dataDict["total"]) ?? 0, comments.count)
        let countsDict = dataDict["Counts"] as? [String: Any] ?? payload["Counts"] as? [String: Any] ?? [:]
        let counts = DpCounts(
            all: max(reviewJSONInt(countsDict["all"]) ?? 0, total),
            img: max(0, reviewJSONInt(countsDict["img"]) ?? 0),
            audio: max(0, reviewJSONInt(countsDict["audio"]) ?? 0)
        ).normalized
        return DpPanelResult(
            comments: Array(comments.prefix(limit)),
            total: total,
            offset: offset,
            limit: limit,
            hasMore: offset + min(comments.count, limit) < total,
            panelURL: markerURL,
            counts: counts
        )
    }

    private func mapDirectComment(_ item: [String: Any]) -> DpComment {
        let user = reviewJSONString(item["UserName"] ?? item["userName"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let content = stripReviewHTML(reviewJSONString(item["Content"] ?? item["content"]))
        let time = reviewJSONTime(item["CreateTime"] ?? item["createTime"])
        let floor = max(0, reviewJSONInt(item["Floor"] ?? item["floor"]) ?? 0)
        let images = reviewJSONImages(item)
        let audio = reviewJSONString(item["AudioUrl"] ?? item["audio"] ?? item["Audio"])
        let rawID = reviewJSONString(item["Id"] ?? item["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var titles: [String] = []
        if let list = item["TitleInfoList"] as? [Any] {
            for raw in list {
                let name = (raw as? [String: Any]).map { reviewJSONString($0["TitleName"] ?? $0["title"]) } ?? ""
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !titles.contains(trimmed) { titles.append(trimmed) }
            }
        }
        return DpComment(
            id: rawID.isEmpty
                ? DpComment.stableID(user: user.isEmpty ? "书友" : user, content: content,
                                     time: time, floor: floor, images: images, audio: audio)
                : rawID,
            user: user.isEmpty ? "书友" : user,
            avatar: reviewJSONString(item["UserHeadIcon"] ?? item["HeadIcon"] ?? item["Avatar"] ?? item["UserAvatar"]),
            content: content,
            quote: stripReviewHTML(reviewJSONString(item["RefferContent"] ?? item["quote"])),
            agree: max(0, reviewJSONInt(item["AgreeAmount"] ?? item["agree"]) ?? 0),
            disagree: max(0, reviewJSONInt(item["OpposeAmount"] ?? item["disagree"]) ?? 0),
            ip: reviewJSONString(item["IpLocation"] ?? item["ip"]),
            time: time,
            images: images,
            audio: audio,
            audioTime: max(0, reviewJSONInt(item["AudioTime"] ?? item["audioTime"]) ?? 0),
            floor: floor,
            replyCount: max(0, reviewJSONInt(item["ReviewCount"] ?? item["replyCount"]) ?? 0),
            titles: Array(titles.prefix(3))
        )
    }

    /// 1.9.135：面板直拉用的带密钥地址——与后端 fetchParagraphPanel 拼
    /// panelUrl 同款：当前线路 host 改写（有选线时）+ 查询参数 k。
    /// 返回 nil 时调用方用 dpPageURL 的原地址直拉（无 k）；k 只进这一次
    /// 网络请求，绝不进面板缓存的 panelURL（缓存仍用原始 marker 地址）。
    private func signedPanelPageURL(from rawURL: String) -> URL? {
        guard let pageURL = dpPageURL(panelURL: rawURL, theme: "light", background: "") else { return nil }
        var components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false)
        if !sourceLineURL.isEmpty,
           let lineURL = URL(string: sourceLineURL),
           let lineHost = lineURL.host, !lineHost.isEmpty {
            if let scheme = lineURL.scheme { components?.scheme = scheme }
            components?.host = lineHost
        }
        let key = OfflineSourceVars.key(for: book.origin)
        if !key.isEmpty {
            var items = components?.queryItems ?? []
            items.removeAll { $0.name == "k" }
            items.append(URLQueryItem(name: "k", value: key))
            components?.queryItems = items
        }
        return components?.url ?? pageURL
    }

    func chapterInteraction(index: Int) async -> ChapterInteractionResult {
        await chapterInteraction(index: index, priority: .current)
    }

    func chapterInteraction(index: Int,
                            priority: CommentFetchPriority) async -> ChapterInteractionResult {
        // 本章说/作者说独立成组并行拉（后端 2.0.19），单组失败留空
        // 不阻塞整章；401 不定稿，靠自动重登后重试补齐。
        // 优化2：失败原因随结果带回（不再 try? 吞成空），界面据此
        // 只空失败那一块并显式提示可重试，真空与失败不混淆。
        _ = priority
        let client = self.client
        let book = self.book
        async let chapterTask: Result<ChapterCommentsPage, Error> = {
            do {
                return .success(try await client.chapterComments(
                    book: book, index: index))
            } catch {
                return .failure(error)
            }
        }()
        async let authorTask: Result<AuthorNoteCommentsPage, Error> = {
            do {
                return .success(try await client.authorNoteComments(
                    book: book, index: index))
            } catch {
                return .failure(error)
            }
        }()
        let (chapterResult, authorResult) = await (chapterTask, authorTask)
        var result = ChapterInteractionResult()
        switch chapterResult {
        case .success(let page):
            result.chapterPage = page
        case .failure(let error):
            result.chapterError = error.localizedDescription
            Diagnostics.shared.record(
                "CHAPTER", "第\(index + 1)章本章说独立接口失败：\(error.localizedDescription)")
        }
        switch authorResult {
        case .success(let authorPage):
            result.authorNote = authorPage.authorNote
            result.authorNoteComments = authorPage.page
        case .failure(let error):
            result.authorError = error.localizedDescription
            Diagnostics.shared.record(
                "AUTHOR", "第\(index + 1)章作者说接口失败：\(error.localizedDescription)")
        }
        return result
    }

    func chapterCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        try? await client.chapterComments(book: book, index: index, page: page)
    }

    func authorNoteCommentsPage(index: Int, page: Int) async -> ChapterCommentsPage? {
        (try? await client.authorNoteComments(book: book, index: index, page: page))?.page
    }

    /// 1.9.144 A：恢复批量热评（主人拍板，推翻 1.9.129/130 不回退
    /// 后端口径）——一次请求取整章各段热评首条，照孤岛 hot/chapter
    /// 独立操作一次取回；结果仍只存 App 本地 ChapterPack，不与后端
    /// 同步。批量空/部分/慢/失败在本 provider 内立刻一层并行
    /// 逐段直拉兜底（见 priority 版），不把慢路甩给调用方串行重试。
    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int) async throws -> ChapterHotCommentsResult {
        try await chapterHotComments(
            index: index, paragraphs: paragraphs, limit: limit, priority: .current)
    }

    /// 401/NEED_LOGIN 单独识别：登录失效不是「真无热评」，
    /// 失败段必须保留待重登后补拉，绝不写 complete 定稿。
    private func isAuthError(_ error: Error) -> Bool {
        guard let apiError = error as? APIError else { return false }
        return apiError.statusCode == 401
            || apiError.message == "NEED_LOGIN"
            || apiError.message.contains("NEED_LOGIN")
    }

    /// 整章批量在途登记：同章同段集只发一次批量请求。调用方只短等
    /// （见 chapterHotComments），等不到先走逐段兜底，批量任务不
    /// 取消、后台跑完落盘合并（mergeHotBatchToDisk），下次进章/
    /// 重试直接吃缓存补齐，不再等满后端 25 秒才开始兜底。
    private final class InflightHotBatch {
        let task: Task<ChapterHotCommentsResult, Error>
        var finished = false
        init(task: Task<ChapterHotCommentsResult, Error>) { self.task = task }
    }
    private var inflightHotBatches: [String: InflightHotBatch] = [:]

    private func startHotBatch(index: Int, paragraphs: [Int], limit: Int,
                               markers: [DpMarker]) -> InflightHotBatch {
        let identity = commentCacheIdentity
        let bookUrl = book.bookUrl
        let key = "\(identity)|\(bookUrl)|\(index)|\(limit)|"
            + paragraphs.map(String.init).joined(separator: ",")
        if let existing = inflightHotBatches[key], !existing.finished {
            return existing
        }
        let client = self.client
        let book = self.book
        let task = Task<ChapterHotCommentsResult, Error> { @MainActor in
            try await client.chapterHotComments(
                book: book, index: index, paragraphs: paragraphs, limit: limit)
        }
        let box = InflightHotBatch(task: task)
        inflightHotBatches[key] = box
        // 收尾观察者：摘登记 + 成功结果落盘合并。401/NEED_LOGIN
        // 不落盘、不定稿，只记诊断，失败段由调用方保留待重登补拉。
        Task { @MainActor in
            do {
                let result = try await task.value
                box.finished = true
                if self.inflightHotBatches[key] === box {
                    self.inflightHotBatches[key] = nil
                }
                guard !result.discussions.isEmpty else { return }
                await self.mergeHotBatchToDisk(
                    result, index: index, paragraphs: paragraphs,
                    markers: markers, bookUrl: bookUrl, identity: identity)
            } catch {
                box.finished = true
                if self.inflightHotBatches[key] === box {
                    self.inflightHotBatches[key] = nil
                }
                if self.isAuthError(error) {
                    Diagnostics.shared.record(
                        "HOT", "批量热评401/NEED_LOGIN，不落盘不定稿，待重登补拉")
                }
            }
        }
        return box
    }

    /// 后台批量结果落盘合并：只增不减（saveDiscussions 并集合并），
    /// complete 只认合并后实际覆盖整章 markers 且无失败段；
    /// 已被逐段兜底补齐的段不因批量失败标记重新变失败。
    /// markers 不全（覆盖不了本次请求段）时不落盘，避免子集指纹
    /// 污染整章缓存，靠调用方结果与下次重试补齐。
    private func mergeHotBatchToDisk(_ result: ChapterHotCommentsResult,
                                     index: Int, paragraphs: [Int],
                                     markers: [DpMarker],
                                     bookUrl: String, identity: String) async {
        var fullMarkers = markers
        if book.bookUrl == bookUrl, commentCacheIdentity == identity,
           let current = markersByChapter[index],
           current.count > fullMarkers.count {
            fullMarkers = current
        }
        if !Set(paragraphs).isSubset(of: Set(fullMarkers.map(\.paragraph))),
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: bookUrl, index: index, identity: identity) {
            var byParagraph = Dictionary(
                fullMarkers.map { ($0.paragraph, $0) },
                uniquingKeysWith: { first, _ in first })
            for marker in cached.markers where byParagraph[marker.paragraph] == nil {
                byParagraph[marker.paragraph] = marker
            }
            fullMarkers = DpMarker.normalized(Array(byParagraph.values))
        }
        guard Set(paragraphs).isSubset(
            of: Set(fullMarkers.map(\.paragraph))) else { return }
        let existing = await ReaderCache.loadDiscussionsAsync(
            bookUrl: bookUrl, index: index, identity: identity)
        let existingCovered = ParagraphDiscussion.hotCoveredParagraphs(
            existing?.discussions ?? [])
        let batchCovered = ParagraphDiscussion.hotCoveredParagraphs(result.discussions)
        let effectiveFailed = result.failedParagraphs.filter {
            !existingCovered.contains($0) && !batchCovered.contains($0)
        }
        let complete = Set(fullMarkers.map(\.paragraph))
            .isSubset(of: existingCovered.union(batchCovered))
            && effectiveFailed.isEmpty
        // 批量结果自身覆盖整章且无失败才权威替换；子集结果
        // 只增不减合并，绝不拿子集冒充整章删掉已有卡。
        let batchComplete = result.failedParagraphs.isEmpty
            && Set(fullMarkers.map(\.paragraph)).isSubset(of: batchCovered)
        if batchComplete {
            ReaderCache.saveDiscussionsAuthoritative(
                bookUrl: bookUrl, index: index,
                discussions: result.discussions,
                identity: identity,
                markerFingerprint: ReaderCache.markerFingerprint(fullMarkers),
                complete: true, failedParagraphs: [])
        } else {
            ReaderCache.saveDiscussions(
                bookUrl: bookUrl, index: index,
                discussions: result.discussions,
                identity: identity,
                markerFingerprint: ReaderCache.markerFingerprint(fullMarkers),
                complete: complete, failedParagraphs: effectiveFailed)
        }
    }

    func chapterHotComments(index: Int, paragraphs: [Int], limit: Int,
                            priority: CommentFetchPriority) async throws -> ChapterHotCommentsResult {
        // 一层兜底口径：批量短等（当前章 4 秒/预加载 6 秒），
        // 空/部分/超时/抛错立刻整章一波并行逐段直拉（单层 HTML
        // 直拉，见 localPanelComments allowWK=false），不再串行等
        // 批量跑满 25 秒、也不再叠 qget/后端面板/WK 三路慢兜底。
        // 批量任务后台继续，跑完落盘合并；本波没补齐的段全记
        // failedParagraphs，上层 1/2/3 秒重试补差集，整章三五秒
        // 内要么齐、要么明确失败待重试，绝不缓存有就有没有就没有。
        var seen = Set<Int>()
        let requested = paragraphs.filter { seen.insert($0).inserted }
        guard !requested.isEmpty else {
            return ChapterHotCommentsResult(discussions: [], failedParagraphs: [])
        }
        // 先备齐 markers 地址（内存 + DP 缓存种子合并），兜底与
        // 后台落盘指纹都用它；缺后段/缺 url 时用盘上种子补。
        var markers = markersByChapter[index] ?? []
        let urlCovered = Set(markers.compactMap { marker -> Int? in
            guard let url = marker.url, !url.isEmpty else { return nil }
            return marker.paragraph
        })
        if requested.contains(where: { !urlCovered.contains($0) }),
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: book.bookUrl, index: index, identity: commentCacheIdentity) {
            var byParagraph = Dictionary(markers.map { ($0.paragraph, $0) },
                                         uniquingKeysWith: { first, _ in first })
            for marker in cached.markers {
                if let existing = byParagraph[marker.paragraph],
                   let existingURL = existing.url, !existingURL.isEmpty {
                    continue
                }
                byParagraph[marker.paragraph] = marker
            }
            markers = DpMarker.normalized(Array(byParagraph.values))
            if !markers.isEmpty { markersByChapter[index] = markers }
        }
        let markerByParagraph = Dictionary(markers.map { ($0.paragraph, $0) },
                                           uniquingKeysWith: { first, _ in first })

        var batchDiscussions: [ParagraphDiscussion] = []
        var fallbackParagraphs = requested
        var batchAuthFailed = false
        let batchBox = startHotBatch(
            index: index, paragraphs: requested, limit: limit, markers: markers)
        do {
            let waitSeconds = priority == .preload ? 6.0 : 4.0
            if let batch = try await TrueRace.deadline(seconds: waitSeconds, operation: {
                try await batchBox.task.value
            }) {
                batchDiscussions = batch.discussions
                let covered = ParagraphDiscussion.hotCoveredParagraphs(batch.discussions)
                let batchFailed = Set(batch.failedParagraphs)
                // 未覆盖段 + 后端明报失败段立刻兜底，不漏后段。
                fallbackParagraphs = requested.filter {
                    !covered.contains($0) || batchFailed.contains($0)
                }
                if fallbackParagraphs.isEmpty {
                    return batch
                }
            }
            // 批量超时未回：不等了，整章逐段兜底，批量后台落盘。
        } catch {
            if Task.isCancelled { throw error }
            if isAuthError(error) {
                // 登录失效不是真无热评：仍试手机直拉补齐展示，但
                // 失败段保留全段（见下方），complete 不定稿，
                // 重登后上层重试重新批量确认。通知已由 APIClient 发。
                batchAuthFailed = true
                Diagnostics.shared.record(
                    "HOT", "批量热评401/NEED_LOGIN，保留失败段待重登补拉，不定稿")
            }
            // 其余批量错误同样立刻落到逐段兜底。
        }

        var discussions: [ParagraphDiscussion] = []
        var failed: [Int] = []
        if !fallbackParagraphs.isEmpty {
            // 签名地址要密钥：本地没有时先短等同步一次（1 秒封顶，
            // 后台继续同步）；登录已失效时不重复打后端。
            if !batchAuthFailed {
                _ = try? await TrueRace.deadline(seconds: 1) {
                    await self.ensureSourceKey()
                }
            }
            // 整章一波并行（1.9.180 按段结算）：并发只由 shared
            // 限流器管（当前章 12、预加载 3），单段 deadline 从
            // 拿到 lease 起算（当前章 4 秒/预加载 6 秒）——排队
            // 的后段不再被共享波次预算提前判失败，前段偏置消除。
            let perParagraphSeconds = priority == .preload ? 6.0 : 4.0
            await withTaskGroup(
                of: (Int, ParagraphDiscussion?, Bool).self
            ) { group in
                for paragraph in fallbackParagraphs {
                    guard let marker = markerByParagraph[paragraph],
                          let markerURL = marker.url, !markerURL.isEmpty else {
                        failed.append(paragraph)
                        continue
                    }
                    group.addTask { @MainActor in
                        guard let lease = await CommentRequestLimiter.shared
                            .acquireLease(priority: priority) else {
                            return (paragraph, nil, false)
                        }
                        guard !lease.isCancelled else {
                            lease.release()
                            return (paragraph, nil, false)
                        }
                        let remaining = perParagraphSeconds
                        let parsed = await self.localPanelComments(
                            index: index, paragraph: paragraph, url: markerURL,
                            forceRefresh: false, priority: priority,
                            directTimeout: remaining, allowWK: false)
                        lease.release()
                        guard let parsed, !parsed.comments.isEmpty else {
                            return (paragraph, nil, false)
                        }
                        let hot = Array(self.applyPanelView(
                            parsed.comments, tab: "all", sort: "hot")
                            .prefix(max(1, limit)))
                        guard !hot.isEmpty else { return (paragraph, nil, false) }
                        // 保留原 marker 的 url/hot/key，条数取大；
                        // 过期面板缓存只作种子展示，仍记失败待刷新。
                        let discussion = ParagraphDiscussion(
                            marker: DpMarker(
                                paragraph: paragraph,
                                count: max(marker.count, parsed.total, 1),
                                url: marker.url, hot: marker.hot, key: marker.key),
                            comments: hot)
                        return (paragraph, discussion, parsed.isStaleCache)
                    }
                }
                for await (paragraph, discussion, stale) in group {
                    if let discussion {
                        discussions.append(discussion)
                        if stale { failed.append(paragraph) }
                    } else {
                        failed.append(paragraph)
                    }
                }
            }
        }
        let mergedDiscussions = ParagraphDiscussion.normalized(
            batchDiscussions + discussions)
        let coveredAll = ParagraphDiscussion.hotCoveredParagraphs(mergedDiscussions)
        let stillMissing = requested.filter { !coveredAll.contains($0) }
        // 失败段保留：直拉失败 + 仍未覆盖 + 过期种子段全记；
        // 登录失效时全段记失败，补齐展示也不定稿 complete。
        let failedAll = batchAuthFailed
            ? requested
            : Array(Set(failed + stillMissing)).sorted()
        return ChapterHotCommentsResult(
            discussions: mergedDiscussions,
            failedParagraphs: failedAll)
    }

    func paragraphCommentPanel(index: Int, paragraph: Int, offset: Int, limit: Int,
                               tab: String, sort: String, panelURLHint: String?,
                               forceRefresh: Bool, priority: CommentFetchPriority) async throws -> DpPanelResult {
        // 1.9.130：有 panel 地址走本地直拉链路，无地址给空态，不回退后端接口。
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
            // 1.9.130：缓存边界——App 的小说评论缓存只存在 App 本地，
            // 不与后端同步，不回退后端 panel 接口。无 marker 地址
            // （2.0.17 之前 markers 不带 url，或 marker.url 为空）时
            // 直接给空态；本地缓存（本章 markers、DP 缓存）前面已查过，
            // 面板缓存按 panelURL 索引，无地址无可查的缓存。
            return DpPanelResult(limit: limit, unavailableReason: "unsupported")
        }
        guard dpPageURL(panelURL: url, theme: "light", background: "") != nil else {
            return DpPanelResult(limit: limit, unavailableReason: "unsupported")
        }
        let isHotFirst = limit == 1 && offset == 0
            && tab == "all" && sort == "hot" && !forceRefresh
        // 过期面板种子同帧上屏（offset=0 首屏）：不前台等
        // qget/后端/HTML 竞速，后台权威刷新 raw 面板缓存，
        // 下次打开/重试吃新结果；forceRefresh 绕过种子现拉。
        if !forceRefresh, offset == 0,
           let seed = await ReaderCache.loadDpPanelAsync(
               bookUrl: book.bookUrl, index: index, paragraph: paragraph,
               tab: "raw", sort: "default",
               identity: commentCacheIdentity, panelURL: url),
           seed.isUsableAsSeed, seed.needsRefresh(tab: "raw"),
           let stale = stalePanel(seed) {
            schedulePanelSeedRefresh(
                index: index, paragraph: paragraph, url: url,
                priority: priority, allowWK: !isHotFirst)
            return parsedPanelResult(
                stale, offset: offset, limit: limit,
                tab: tab, sort: sort, url: url)
        }
        // 热评首条（limit=1/offset=0/tab=all/sort=hot）是整章补齐
        // 路径，只走一层 HTML 直拉短 deadline（2.5 秒封顶、无 WK
        // 慢兜底）：失败记 htmlOnly 供上层快速重试，不再每段串行
        // 试 qget→后端面板→HTML→WK 三四路拖住整章。批量接口已是
        // API 路，兜底只补它没覆盖的段。
        if isHotFirst {
            if let parsed = await localPanelComments(
                index: index, paragraph: paragraph, url: url,
                forceRefresh: false, priority: priority,
                directTimeout: 2.5, allowWK: false) {
                return parsedPanelResult(
                    parsed, offset: offset, limit: limit,
                    tab: tab, sort: sort, url: url)
            }
            return DpPanelResult(limit: limit, panelURL: url,
                                 unavailableReason: "htmlOnly")
        }
        // 用户点开面板：手机 qget 直拉与后端原生面板两路并行竞速，
        // 先到非空胜出（4 秒封顶）；两路都空才落 HTML 一层，
        // 直拉 4 秒 + WK 5 秒封顶，不再串行叠 8+20 秒长尾。
        // 竞速已超时说明两路都慢，HTML 只给 2 秒直拉、不进 WK。
        let client = self.client
        let book = self.book
        let raceOutcome = try? await TrueRace.firstAcceptable(
            seconds: 4,
            operations: [
                { @MainActor in
                    await self.directPanel(
                        markerURL: url, offset: offset, limit: limit,
                        tab: tab, sort: sort, priority: priority, group: .panel)
                },
                { @MainActor in
                    guard let native = try? await client.paragraphCommentPanel(
                        book: book, index: index, paragraph: paragraph,
                        offset: offset, limit: limit, tab: tab, sort: sort
                    ), !native.comments.isEmpty else { return nil as DpPanelResult? }
                    return DpPanelResult(
                        comments: native.comments,
                        total: max(native.total, native.comments.count),
                        offset: offset,
                        limit: limit,
                        hasMore: native.hasMore,
                        panelURL: url,
                        counts: native.counts
                    ) as DpPanelResult?
                }
            ],
            isAcceptable: { $0?.comments.isEmpty == false })
        let raced: DpPanelResult? = raceOutcome?.winner ?? nil
        if let raced { return raced }
        let parsed: LocalDpPanelParser.ParsedPanel?
        if raceOutcome?.timedOut == true {
            parsed = await localPanelComments(
                index: index, paragraph: paragraph, url: url,
                forceRefresh: forceRefresh, priority: priority,
                directTimeout: 2, allowWK: false)
        } else {
            parsed = await localPanelComments(
                index: index, paragraph: paragraph, url: url,
                forceRefresh: forceRefresh, priority: priority,
                directTimeout: 4, allowWK: true)
        }
        if let parsed {
            return parsedPanelResult(
                parsed, offset: offset, limit: limit,
                tab: tab, sort: sort, url: url)
        }
        // 拿不到返回 htmlOnly：调用方记失败段继续补拉，不作真无
        // 热评定稿（401/登录失效同理，通知已由 APIClient 发出）。
        return DpPanelResult(limit: limit, panelURL: url, unavailableReason: "htmlOnly")
    }

    /// HTML 首屏解析结果 → 面板结果：tab 过滤 + sort 重排 + 切页，
    /// 过期缓存标记 stale 供调用方记失败段刷新。
    private func parsedPanelResult(_ parsed: LocalDpPanelParser.ParsedPanel,
                                   offset: Int, limit: Int,
                                   tab: String, sort: String,
                                   url: String) -> DpPanelResult {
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

    /// 取某段面板首屏评论：raw 缓存（TTL+身份+URL）→ URLSession 直拉
    /// HTML（带 k 的签名地址，1.9.135；不再受 2 个 WKWebView worker 限制）
    /// → 后台解析；直拉拿不到/解析不出 __QD_BOOT__ 时回退 WKWebView 池
    /// （需要 JS 渲染的面板仍能出）。刷新失败时可用过期缓存兜底并标记 stale。
    /// 与 LocalReaderDataProvider.localPanelComments 同款实现。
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
        // 1.9.131：点开才拉。先看面板首屏有没有内嵌楼中楼，有就直接返回；
        // 没有就按后端 getCommentReplies 同款地址（marker 里的 bookId/chapterId
        // 拼 /book/{bookId}/chapter/{chapterId}/comments/review）从书源直接拉。
        // 铁律：不走后端、不回退后端；直拉拿不到就给空态。
        var url = markersByChapter[index]?.first { $0.paragraph == paragraph }?.url ?? ""
        if url.isEmpty,
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: book.bookUrl, index: index, identity: commentCacheIdentity
           ) {
            url = cached.markers.first { $0.paragraph == paragraph }?.url ?? ""
        }
        guard !url.isEmpty else { return DpRepliesResult() }
        if let parsed = await localPanelComments(
            index: index, paragraph: paragraph, url: url,
            forceRefresh: false, priority: .current
        ), let comment = parsed.comments.first(where: { $0.id == rootReviewId }),
           !comment.replies.isEmpty {
            let pageSize = 20
            let start = max(0, page - 1) * pageSize
            let slice = Array(comment.replies.dropFirst(start).prefix(pageSize))
            return DpRepliesResult(
                replies: slice,
                total: comment.replies.count,
                hasMore: start + slice.count < comment.replies.count
            )
        }
        return await fetchReviewListDirectly(
            markerURLString: url, paragraph: paragraph, rootReviewId: rootReviewId, page: page
        )
    }

    /// 从书源直接拉某条评论的回复列表（与后端 getCommentReplies 同款地址，
    /// 但只用 App 自己的 URLSession 直拉，不调后端）。
    /// 地址：{marker 源}/book/{bookId}/chapter/{chapterId}/comments/review?
    /// paragraphId={段号+1}&rootReviewId={id}&pg={页}&pz=20；marker 自带 k
    /// 参数时原样带上（不带 k 也试一次；书源要签名才放行的会 401，届时给空态）。
    /// 返回 JSON 的 Data/DataList 映射成 DpReply；任何失败都给空结果。
    private func fetchReviewListDirectly(markerURLString: String, paragraph: Int,
                                         rootReviewId: String, page: Int) async -> DpRepliesResult {
        guard !Task.isCancelled,
              let markerURL = URL(string: markerURLString),
              let components = URLComponents(url: markerURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme,
              let host = components.host, !host.isEmpty,
              let bookId = components.queryItems?.first(where: { $0.name == "bookId" })?.value,
              !bookId.isEmpty,
              let chapterId = components.queryItems?.first(where: { $0.name == "chapterId" })?.value,
              !chapterId.isEmpty
        else { return DpRepliesResult() }
        let origin: String
        if let port = components.port {
            origin = "\(scheme)://\(host):\(port)"
        } else {
            origin = "\(scheme)://\(host)"
        }
        guard var reviewComponents = URLComponents(
            string: "\(origin)/book/\(bookId)/chapter/\(chapterId)/comments/review"
        ) else { return DpRepliesResult() }
        var queryItems = [
            URLQueryItem(name: "paragraphId", value: String(paragraph + 1)),
            URLQueryItem(name: "rootReviewId", value: rootReviewId),
            URLQueryItem(name: "pg", value: String(max(1, page))),
            URLQueryItem(name: "pz", value: "20"),
        ]
        if let key = components.queryItems?.first(where: { $0.name == "k" })?.value,
           !key.isEmpty {
            queryItems.append(URLQueryItem(name: "k", value: key))
        }
        reviewComponents.queryItems = queryItems
        guard let reviewURL = reviewComponents.url,
              resolveSafeURL(reviewURL.absoluteString, allowDataMedia: false) != nil
        else { return DpRepliesResult() }
        var request = URLRequest(url: reviewURL, timeoutInterval: 20)
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("\(origin)/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        guard !Task.isCancelled,
              let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return DpRepliesResult() }
        let dataDict = payload["Data"] as? [String: Any] ?? payload["data"] as? [String: Any] ?? payload
        let rawList = dataDict["DataList"] as? [Any] ?? dataDict["dataList"] as? [Any]
            ?? dataDict["data"] as? [Any] ?? dataDict["list"] as? [Any] ?? []
        // 服务端已按 pg 分页，这里拿到的是当页列表，不再二次切页。
        let pageSize = 20
        let total = max(reviewJSONInt(dataDict["TotalCount"] ?? dataDict["total"]) ?? 0, rawList.count)
        let replies: [DpReply] = rawList.compactMap { raw in
            guard let item = raw as? [String: Any] else { return nil }
            let user = reviewJSONString(item["UserName"] ?? item["userName"] ?? item["NickName"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let content = stripReviewHTML(reviewJSONString(
                item["Content"] ?? item["content"] ?? item["Text"] ?? item["text"]))
            let time = reviewJSONTime(item["CreateTime"] ?? item["createTime"] ?? item["Time"] ?? item["time"])
            let floor = max(0, reviewJSONInt(item["Floor"] ?? item["floor"]) ?? 0)
            let rawID = reviewJSONString(item["Id"] ?? item["id"] ?? item["ReviewId"] ?? item["reviewId"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var titles: [String] = []
            if let titleList = item["TitleInfoList"] as? [Any] {
                for rawTitle in titleList {
                    let name: String
                    if let dict = rawTitle as? [String: Any] {
                        name = reviewJSONString(dict["TitleName"] ?? dict["title"] ?? dict["Name"] ?? dict["name"])
                    } else {
                        name = reviewJSONString(rawTitle)
                    }
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !titles.contains(trimmed) { titles.append(trimmed) }
                }
            }
            let images = reviewJSONImages(item)
            let audio = reviewJSONString(item["Audio"] ?? item["audio"] ?? item["AudioUrl"] ?? item["audioUrl"])
            return DpReply(
                id: rawID.isEmpty
                    ? DpComment.stableID(user: user.isEmpty ? "书友" : user, content: content,
                                         time: time, floor: floor, images: images, audio: audio)
                    : rawID,
                user: user.isEmpty ? "书友" : user,
                avatar: reviewJSONString(item["UserHeadIcon"] ?? item["HeadIcon"] ?? item["Avatar"] ?? item["UserAvatar"]),
                content: content,
                quote: stripReviewHTML(reviewJSONString(item["RefferContent"] ?? item["quote"] ?? item["Original"])),
                agree: max(0, reviewJSONInt(item["AgreeAmount"] ?? item["agree"] ?? item["LikeCount"]) ?? 0),
                time: time,
                floor: floor,
                titles: Array(titles.prefix(2)),
                isAuthor: reviewJSONBool(item["IsAuthor"] ?? item["isAuthor"] ?? item["AuthorFlag"]),
                replyTo: reviewJSONString(item["ReplyTo"] ?? item["replyTo"] ?? item["ReplyToUser"]
                    ?? item["ReplyUserName"] ?? item["RefferUserName"])
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                timeText: reviewJSONString(item["TimeText"] ?? item["timeText"] ?? item["CreateTimeText"])
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                location: reviewJSONString(item["Location"] ?? item["location"] ?? item["IpLocation"] ?? item["Area"])
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                ip: reviewJSONString(item["Ip"] ?? item["ip"] ?? item["IP"]),
                images: images,
                audio: audio,
                audioTime: max(0, reviewJSONInt(item["AudioTime"] ?? item["audioTime"]
                    ?? item["Duration"] ?? item["AudioDuration"]) ?? 0)
            )
        }
        let slice = Array(replies.prefix(pageSize))
        return DpRepliesResult(
            replies: slice,
            total: max(total, replies.count),
            hasMore: page * pageSize < max(total, replies.count)
        )
    }

    private func reviewJSONBool(_ value: Any?) -> Bool {
        switch value {
        case let bool as Bool: return bool
        case let number as NSNumber: return number.doubleValue != 0
        case let string as String:
            return ["true", "1", "yes", "y"].contains(
                string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        default: return false
        }
    }

    private func reviewJSONImages(_ item: [String: Any]) -> [String] {
        var images: [String] = []
        for key in ["Images", "images", "ImageList", "imageList", "Pics", "pics"] {
            for raw in (item[key] as? [Any]) ?? [] {
                let value: String
                if let dict = raw as? [String: Any] {
                    value = reviewJSONString(dict["Url"] ?? dict["url"] ?? dict["Src"] ?? dict["src"])
                } else {
                    value = reviewJSONString(raw)
                }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !images.contains(trimmed) { images.append(trimmed) }
            }
        }
        for key in ["Image", "image", "Img", "img", "Pic", "pic"] {
            let trimmed = reviewJSONString(item[key]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !images.contains(trimmed) { images.append(trimmed) }
        }
        return images
    }

    /// 回复 JSON 取值小工具（与 LocalDpPanelParser 同款钳制口径，数字/字符串都认）。
    private func reviewJSONString(_ value: Any?) -> String {
        switch value {
        case let string as String: return string
        case let number as NSNumber:
            let double = number.doubleValue
            guard double.isFinite else { return "" }
            if double.rounded() == double, abs(double) < 9_007_199_254_740_992 { return String(Int64(double)) }
            return String(double)
        default: return ""
        }
    }

    private func reviewJSONInt(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            let double = number.doubleValue
            guard double.isFinite else { return nil }
            return Int(min(2_000_000_000, max(-2_000_000_000, double)))
        case let string as String:
            let cleaned = string.replacingOccurrences(of: ",", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let int = Int(cleaned) { return int }
            if let double = Double(cleaned), double.isFinite { return Int(double) }
            return nil
        default: return nil
        }
    }

    /// 秒/毫秒时间戳统一成毫秒。
    private func reviewJSONTime(_ value: Any?) -> Int {
        guard let raw = reviewJSONInt(value), raw > 0 else { return 0 }
        let milliseconds = raw < 100_000_000_000 ? raw * 1000 : raw
        return min(253_402_300_799_000, max(0, milliseconds))
    }

    private func stripReviewHTML(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        return stripped
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
        // 查询只读不写 sourceLineURL：查一次线路不换评论缓存 identity，
        // 只有真切线（setSourceLine）才写，避免打开线路页就让缓存换身份。
        return try await client.sourceLines(url: book.origin)
    }

    func setSourceLine(_ lineURL: String) async throws {
        try await client.setSourceLine(url: book.origin, lineURL: lineURL)
        sourceLineURL = lineURL
        // 真切线：全部 lane 的直拉任务/markers 作废，池中全部 lane 重置，
        // 新线路下各组重新建 runtime，不带旧线路的 JS 状态。
        resetDirectRuntimes(origin: book.origin)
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
        let oldOrigin = book.origin
        book = switched
        sourceLineURL = ""
        // 换源：全部 lane 直拉任务/markers 作废并重置旧书源全部 lane；
        // 新书源各 lane 按需新建，不继承旧源 JS 状态。
        resetDirectRuntimes(origin: oldOrigin)
        return switched
    }

    func readerWebURL() -> URL? {
        client.readerWebURL(book: book)
    }
}
