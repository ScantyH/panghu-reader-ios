import SwiftUI
import UIKit

// MARK: - 预载与排版预热
//
// 从 ReaderView 拆出：邻章整包提前备齐（正文+段评+热评/
// 本章说+作者说+卡片图+排版包+面板首页），读到阈值前
// 下一章已备齐、切章零等待；材料落盘 + bundle 单一真相，
// 不再 pendingPrewarms 材料字典暂存，尺寸到达后按盘上
// 数据包重放预热。

/// 预排单章结果：只有 done 才记完成；retryable 退避重试；
/// dropped 包缺失移除不记完成；aborted 切书/尺寸未到整轮停。
enum PreLayoutOutcome {
    case done
    case retryable
    case dropped
    case aborted
}

@MainActor
extension ReaderView {
    @discardableResult
    func prewarmLayout(index target: Int, text: String, title: String,
                               markers: [DpMarker], cards: [DpCard],
                               discussions: [ParagraphDiscussion],
                               discussionState: Top3DiscussionState,
                               sourceImages: [String: UIImage]) async -> Bool {
        // 1.9.96：预热与正式排版共用同一份 body 构建逻辑（段落文本 + CARD
        // 标记）与同一份配置口径，预热 key 才能与进章时的正式排版对上、
        // 预热才有效；否则预热布局与正式布局 key 不一致，预热白做。
        // 评论材料用预热时拉到的那份数据（目标章），不是本章 live 态。
        guard curlViewSize.width > 1, curlViewSize.height > 1 else { return false }
        let baseConfig = curlLayoutConfig(title: title)
        let size = curlLayoutSize(config: baseConfig)
        let paragraphs = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // 预热走 async 拼装（逐卡预渲 yield）+ layoutOffMain
        // 后台分页，不继承 MainActor 做分页计算；四组门控输入
        // 与进章快照同口径，key 才对得上。
        let gated = gatedLayoutInputs(
            markers: markers, cards: cards, discussions: discussions)
        let built = await buildChapterLayoutBodyAsync(
            paragraphs: paragraphs,
            title: title,
            markers: gated.markers,
            cards: gated.cards,
            discussions: gated.discussions,
            top3Markers: gated.top3Markers,
            top3Discussions: gated.top3Discussions,
            top3State: discussionState,
            sourceImages: sourceImages,
            cardWidth: max(140, size.width),
            chapter: target
        )
        guard !Task.isCancelled else { return false }
        let config = configWithCards(
            baseConfig,
            cardImages: built.cardImages, cardWidth: built.cardWidth,
            cardIdentities: built.cardIdentities, cardsPending: built.cardsPending,
            top3Paragraph: paragraphs.count
        )
        // 卡图未齐（cardsPending）/落盘失败都不算排完，
        // 由 prelayoutOffMain 核对盘上快照后回传。
        return await CurlPaginator.prelayoutOffMain(
            text: built.text, size: size, config: config,
            paragraphMap: built.paragraphMap,
            textHash: CurlLayoutDiskCache.sha256Hex(built.text)
        )
    }

    /// 尺寸到达后按盘上数据包重放预热：材料已落盘 + bundle
    /// 单一真相，不再材料字典暂存；只重放预加载窗口内的章，
    /// 布局缓存按内容 key，旧章布局不会冒充新章。
    func replayPrewarmsFromCache() {
        guard curlViewSize.width > 1, curlViewSize.height > 1,
              provider != nil, !chapters.isEmpty else { return }
        let targets = fullAssemblyTargets(after: index)
        guard !targets.isEmpty else { return }
        let bookUrl = book.bookUrl
        Task(priority: .utility) {
            for chapter in targets {
                if Task.isCancelled { break }
                await preLayoutChapter(chapter, bookUrl: bookUrl)
                await Task.yield()
            }
        }
    }

    /// 1.9.144 B：全缓存章预排版——本书全部有数据缓存的章入持久化
    /// 队列，后台低优先级逐章取数据包材料预排（与进章同一材料口径，
    /// key 对得上），产物落盘后翻章只读零计算。逐章 yield 让帧，
    /// 不与翻页动画抢主线程；杀进程后队列落盘续排。
    func startPreLayoutQueue() {
        guard provider != nil, !chapters.isEmpty else { return }
        let bookUrl = book.bookUrl
        let current = index
        let window = fullAssemblyTargets(after: current)
        let fingerprint = appearanceLayoutKey + "|\(Int(curlViewSize.width))x\(Int(curlViewSize.height))"
        Task.detached(priority: .utility) {
            let cached = ReaderCache.cachedChapterIndexes(bookUrl: bookUrl)
            ReaderPreLayoutQueue.shared.enqueueAllCached(
                bookUrl: bookUrl, cachedIndexes: cached,
                current: current, window: window,
                geometryFingerprint: fingerprint
            )
        }
        // 切书：旧书队列任务先取消再起新书的，不让旧任务
        // 占着 preLayoutTask 把新书整队堵死、也不误清新书 job。
        if let running = preLayoutTask, preLayoutBookUrl != bookUrl {
            running.cancel()
            preLayoutTask = nil
        }
        guard preLayoutTask == nil else { return }
        preLayoutBookUrl = bookUrl
        preLayoutTask = Task(priority: .utility) {
            defer {
                if preLayoutBookUrl == bookUrl { preLayoutTask = nil }
            }
            var emptyWaits = 0
            while !Task.isCancelled {
                guard let job = ReaderPreLayoutQueue.shared.nextJob(bookUrl: bookUrl) else {
                    // 无到期 job：有退避中的等到最近到期（上限等
                    // 60 秒一轮防睡死），没有则等入队扫盘几轮再退。
                    if let retryAt = ReaderPreLayoutQueue.shared
                        .nextRetryDate(bookUrl: bookUrl) {
                        let wait = min(60.0, max(1.0, retryAt.timeIntervalSinceNow))
                        try? await Task.sleep(
                            nanoseconds: UInt64(wait * 1_000_000_000))
                        continue
                    }
                    emptyWaits += 1
                    if emptyWaits > 10 { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                emptyWaits = 0
                // 预加载窗口内的章由预加载管线慢相排，队列只补窗口外
                // 的已读/离线/手动缓存章，避免两路重复排同一章。
                if preloadTargets.contains(job.index), preloadTask != nil {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continue
                }
                switch await preLayoutChapter(job.index, bookUrl: bookUrl) {
                case .done:
                    ReaderPreLayoutQueue.shared.markDone(job)
                case .retryable:
                    ReaderPreLayoutQueue.shared.markFailed(job)
                case .dropped:
                    ReaderPreLayoutQueue.shared.drop(job)
                case .aborted:
                    // 切书/尺寸未到：job 原样留着，本轮停，
                    // 下次 startPreLayoutQueue 再续。
                    return
                }
                await Task.yield()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    /// 预排单章：材料全走 ChapterPack（正文+markers+cards+discussions
    /// 定稿版），卡图只读盘上已清洗图不下载；包缺正文直接跳过。
    @discardableResult
    func preLayoutChapter(_ target: Int, bookUrl: String) async -> PreLayoutOutcome {
        guard let provider, book.bookUrl == bookUrl,
              curlViewSize.width > 1, curlViewSize.height > 1
        else { return .aborted }
        guard let pack = ReaderCache.loadChapterPack(bookUrl: bookUrl, index: target),
              let text = pack.text, !text.isEmpty
        else { return .dropped }
        let title = pack.title
            ?? (chapters.indices.contains(target) ? chapters[target].title : "")
        let markers = DpMarker.normalized(pack.markers ?? [])
        let cards = DpCard.normalized(pack.dpCards)
        let discussions = ParagraphDiscussion.normalized(pack.discussions ?? [])
        let stored = await fetchCardImagesFromStoreOnly(cards: cards, provider: provider)
        guard !Task.isCancelled, book.bookUrl == bookUrl else { return .aborted }
        CurlLayoutDiskCache.ownerBookUrl = bookUrl
        let laidOut = await prewarmLayout(
            index: target, text: text, title: title,
            markers: markers, cards: cards,
            discussions: discussions,
            discussionState: Top3DiscussionState(
                complete: pack.discussionsComplete,
                failedParagraphs: pack.failedParagraphs,
                unsupported: provider.commentCapabilityState == .unsupported
                    && markers.isEmpty && discussions.isEmpty
            ),
            sourceImages: stored.images
        )
        if Task.isCancelled || book.bookUrl != bookUrl { return .aborted }
        return laidOut ? .done : .retryable
    }

    /// 1.9.113：恢复预加载管线（1.9.96 删定义时整条管线被删，调用点
    /// startPreload(after:) 成了孤儿调用，预加载根本不跑）。
    /// 1.9.135：两段管线——快相（正文+markers）先扫完整个窗口，慢相
    /// （热评+卡片图+排版预热+面板首页预取）再逐章补；上一章的正文+
    /// markers 不再排在下一章的慢尾巴之后。换章只重算窗口写
    /// preloadTargets，不取消跑着的任务：管线每做完一章就按最新窗口
    /// 继续，已做完章节的材料已在盘上，不丢。取数走当前章同一条路径
    /// （fetchDPData / fetchHotData / fetchCardImages），不另起一套——
    /// 缓存口径、去重、TTL 与当前章一致，预热好的章进章时直接走秒开快路。
    /// 预加载抢占取消（孤岛口径）：真取消管线任务，并连带取消
    /// 网页快照预热、预加载头像批次，给限流器活跃预加载 lease
    /// 打抢占标记（检查点感知后主动让路）。代次 +1 使旧管线
    /// 收尾不清新管线句柄。材料已落盘不丢。
    func cancelPreloadPipeline() {
        preloadGeneration += 1
        preloadTask?.cancel()
        preloadTask = nil
        DpWebPrefetcher.shared.cancelPrefetch()
        preloadAvatarPrefetchHandle?.cancel()
        preloadAvatarPrefetchHandle = nil
        CommentRequestLimiter.shared.cancelActive(priority: .preload)
        CommentRequestLimiter.qget.cancelActive(priority: .preload)
    }

    func startPreload(after chapter: Int, count: Int? = nil) {
        guard let provider, !chapters.isEmpty else { return }
        CurlLayoutDiskCache.ownerBookUrl = book.bookUrl
        startPreLayoutQueue()
        let targets = fullAssemblyTargets(after: chapter, count: count)
        guard !targets.isEmpty else {
            if preloadTask != nil { cancelPreloadPipeline() }
            preloadTargets = []
            return
        }
        // bundle 单一真相只留当前章 ± 窗口，防整本书越积越多。
        commentBundlesByChapter = commentBundlesByChapter.filter {
            $0.key == chapter || targets.contains($0.key)
        }
        authorFetchErrorsByChapter = authorFetchErrorsByChapter.filter {
            $0.key == chapter || targets.contains($0.key)
        }
        authorSettledChapters = authorSettledChapters.filter {
            $0 == chapter || targets.contains($0)
        }
        let currentBook = book
        let titles = chapters
        let providerBookUrl = provider.book.bookUrl
        let convert = convertMode
        // 同窗口管线在跑直接复用；切章窗口变了真取消旧管线
        // （抢占口径，见 cancelPreloadPipeline），按新窗口重启，
        // 已落盘材料快相命中跳过，不重拉。
        if preloadTask != nil, targets == preloadTargets { return }
        if preloadTask != nil { cancelPreloadPipeline() }
        preloadGeneration += 1
        let generation = preloadGeneration
        preloadTargets = targets
        // 1.9.156：待预加载窗口落盘，App 被杀后下次进书自动续跑
        // （已缓存章快相命中跳过，只补没预完的）。
        UserDefaults.standard.set(
            ["bookUrl": book.bookUrl, "chapter": chapter, "count": count ?? preloadCount],
            forKey: "reader.pendingPreload")
        // 阶段0：预加载真降为 utility，不再以 userInitiated 抢当前章。
        preloadTask = Task(priority: .utility) {
            // 1.9.143 C：预加载纯后台低优先级，不与翻页抢帧。
            // 快相材料由本任务持有，慢相直接用，不重拉正文。
            var fastMaterials: [Int: (text: String, markers: [DpMarker], cards: [DpCard])] = [:]
            var fastDone: Set<Int> = []
            var slowDone: Set<Int> = []
            var fastAttempts: [Int: Int] = [:]
            while !Task.isCancelled, generation == preloadGeneration {
                let window = preloadTargets
                if window.isEmpty { break }
                // 上下章同级（1.9.180）：邻章（窗口前两位）快相
                // 都做完才做慢相，下一章慢相不再堵上一章快相——
                // 章首回翻与章末顺读同样零等待。
                let neighborFastPending = window.prefix(2).contains {
                    !fastDone.contains($0)
                }
                if neighborFastPending,
                   let target = window.first(where: { !fastDone.contains($0) }) {
                    if let materials = await preloadChapterFast(
                        target,
                        provider: provider,
                        currentBook: currentBook,
                        titles: titles,
                        providerBookUrl: providerBookUrl,
                        convert: convert
                    ) {
                        fastMaterials[target] = materials
                        fastDone.insert(target)
                    } else {
                        // 1.9.143 C：失败不标 done 弃置——窗口内重试至多 2 次，
                        // 窗口变化后新管线还会再补。
                        fastAttempts[target, default: 0] += 1
                        if fastAttempts[target, default: 0] >= 2 { fastDone.insert(target) }
                    }
                    await Task.yield()
                    continue
                }
                if let target = window.first(where: { !slowDone.contains($0) }) {
                    // 切章后不在新窗口内的章跳过慢相，不占通道（阶段0）。
                    if preloadTargets.contains(target), let materials = fastMaterials[target] {
                        await preloadChapterSlow(
                            target,
                            text: materials.text,
                            markers: materials.markers,
                            cards: materials.cards,
                            provider: provider,
                            currentBook: currentBook,
                            titles: titles,
                            providerBookUrl: providerBookUrl
                        )
                    }
                    slowDone.insert(target)
                    continue
                }
                break
            }
            // 收尾查代次再清句柄：旧管线被抢占取消后不清新管线
            // 的句柄/落盘窗口（PF-40 靠句柄判空闲）。
            guard generation == preloadGeneration else { return }
            preloadTask = nil
            UserDefaults.standard.removeObject(forKey: "reader.pendingPreload")
            PreloadBackgroundKeeper.shared.end()
        }
    }

    /// 后台全量组装的顺序：上一章与下一章同级（上一章首位），其后按远近排，
    /// 一直到 count 章（默认用户预设的 preloadCount，另加上一章）。
    func fullAssemblyTargets(after chapter: Int, count: Int? = nil) -> [Int] {
        // 阶段0：日常窗口封顶 2 章（下+上）；手动「缓存后20章」显式
        // 传 count 不受封顶。存量设置 5 已在 onAppear 一次性迁移。
        let planned = count ?? min(preloadCount, ReaderDeliveryDefaults.preloadCountCap)
        guard planned > 0, !chapters.isEmpty else { return [] }
        var targets: [Int] = []
        if chapter > 0 { targets.append(chapter - 1) }
        if chapter + 1 < chapters.count { targets.append(chapter + 1) }
        var next = chapter + 2
        while next < min(chapters.count, chapter + 1 + planned) {
            targets.append(next)
            next += 1
        }
        return targets
    }

    /// PF-40：读到本章阈值比例（reader.preloadThreshold，默认 75%）
    /// 时，确保下一章正文已开始预取。1.9.114：触发点从“章末前 2–3 页/
    /// 最后 3 段”改成按本章进度阈值（卷页与滚动都走 chapterProgressFraction，
    /// 与底栏本章进度同一口径）；只改触发时机，不改预载章数与顺序。
    /// startPreload 开章即跑，通常已覆盖；这里只补“预加载没跑完/失败/
    /// 被取消”的缺口，不重复发请求：下一章正文已有缓存、或本章已触发过、
    /// 或预加载管线正在跑，就不再触发。本地文件书正文在内存里，无需预取；
    /// preloadCount == 0 表示用户关了预加载，同样不触发。
    /// 1.9.113：旧实现复用的是已删的两 lane 正文库（startPreloadContent），
    /// 现直接复用单条管线 startPreload——管线空闲时才重跑整窗，不打断正在跑的。
    func ensureNextChapterPrefetched() {
        guard preloadCount > 0, localFileBook == nil else { return }
        guard index + 1 < chapters.count else { return }
        guard nextChapterPrefetchChapter != index else { return }
        // 1.9.168 读到约 50%~75% 备齐下一章整包：正文有缓存不算备齐，
        // 段评/热评/排版包都要齐。邻章材料装配恒触发，预加载管线
        // 空闲时补跑整窗；在途请求靠去重合并，不重复发。
        nextChapterPrefetchChapter = index
        DiagnosticsLog.shared.log(.preload,
            "第\(index + 1)章读到\(Int(effectivePreloadThreshold * 100))%触发下一章整包预备 在途管线=\(preloadTask != nil)")
        Diagnostics.shared.record("LOAD",
            "第\(index + 1)章读到\(Int(effectivePreloadThreshold * 100))%触发下一章整包预备 在途管线=\(preloadTask != nil)")
        ensureNeighborSections()
        if preloadTask == nil {
            startPreload(after: index)
        }
    }

    /// 1.9.135：预加载快相——正文 + 段评先行（快）。每一步都是缓存优先、
    /// 缺了直接拉（不等别的 lane）；无缓存的章走书源网络拉取。返回慢相
    /// 要用的材料（正文+markers+cards）；失败/取消返回 nil，慢相跳过该章。
    func preloadChapterFast(
        _ target: Int,
        provider: any ReaderDataProvider,
        currentBook: Book,
        titles: [Chapter],
        providerBookUrl: String,
        convert: String
    ) async -> (text: String, markers: [DpMarker], cards: [DpCard])? {
        if Task.isCancelled { return nil }
        let isLocalFile = localFileBook != nil
        // 1) 正文：缓存优先，缺了再拉（8 秒竞速，不让一章慢章拖住整条队列）。
        var resolvedText: String?
        if !isLocalFile,
           let cached = ReaderCache.loadChapter(bookUrl: currentBook.bookUrl, index: target, convert: convert) {
            resolvedText = cached.text
        }
        if resolvedText == nil {
            guard case .success(let text) = await fetchContentWithTimeout(index: target, convert: convert.isEmpty ? nil : convert, provider: provider, priority: .preload),
                  !Task.isCancelled,
                  provider.book.bookUrl == providerBookUrl else { return nil }
            let title = titles.indices.contains(target) ? titles[target].title : ""
            if !isLocalFile {
                ReaderCache.saveChapter(bookUrl: currentBook.bookUrl, index: target, title: title, text: text, convert: convert)
            }
            resolvedText = text
        }
        guard let text = resolvedText, !text.isEmpty, !Task.isCancelled else { return nil }
        // 2) 段评：走当前章同一条取数路径（fetchDPData：新鲜缓存→预取
        // 竞速→直拉→写缓存）；空结果不重试、不等 1.2 秒，不拖住队列。
        // 三组全关不发段评预取，传 .preload 分道不抢当前章。
        let (markers, cards) = needsMarkers
            ? await fetchDPData(chapter: target, provider: provider, bookUrl: currentBook.bookUrl, skipEmptyRetry: true, priority: .preload)
            : ([], [])
        if needsMarkers, !markers.isEmpty || !cards.isEmpty {
            storeCommentBundle(ChapterCommentBundle(
                chapter: target, markers: markers, cards: cards))
        }
        if Task.isCancelled { return nil }
        guard provider.book.bookUrl == providerBookUrl else { return nil }
        return (text: text, markers: markers, cards: cards)
    }

    /// 1.9.135：预加载慢相——热评 + 卡片图 + 排版预热 + 面板首页预取
    /// 后行（慢）。正文+markers 用快相已备好的材料，不重拉。写盘口径与
    /// 当前章一致，预热好的章进章时直接走秒开快路（正文 + 段评 + 热评 +
    /// 本章说 + 卡片图齐了直接上屏，见 loadChapter 的缓存分支）。
    func preloadChapterSlow(
        _ target: Int,
        text: String,
        markers: [DpMarker],
        cards: [DpCard],
        provider: any ReaderDataProvider,
        currentBook: Book,
        titles: [Chapter],
        providerBookUrl: String
    ) async {
        if Task.isCancelled { return }
        // 作者说组与热评并行（预加载传 .preload）：关 author 不发，
        // 无接口空不造假，进 bundle 暂存供晋升/交付种子。
        let authorTask: Task<ChapterInteractionResult, Never>? =
            (interactionAuthor && provider.supportsChapterInteraction
             && localFileBook == nil
             && !authorSettledChapters.contains(target)
             && commentBundlesByChapter[target]?.authorNote == nil
             && (commentBundlesByChapter[target]?.authorNoteComments.isEmpty ?? true))
            ? Task { await provider.chapterInteraction(index: target, priority: .preload) }
            : nil
        // 快相 markers 为空时补读缓存种子供热评/本章说差集；
        // 仍未知空且未真空确认时直拉段评组一次备齐（预载
        // 提前备齐，不等切章时冷等），失败留空。
        var effectiveMarkers = markers
        var effectiveCards = cards
        if effectiveMarkers.isEmpty, needsMarkers,
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: currentBook.bookUrl, index: target,
               identity: provider.commentCacheIdentity) {
            effectiveMarkers = DpMarker.normalized(cached.markers)
            if effectiveCards.isEmpty {
                effectiveCards = DpCard.normalized(cached.cards)
            }
        }
        if effectiveMarkers.isEmpty, needsMarkers, localFileBook == nil,
           !markersSettledChapters.contains(target), !Task.isCancelled,
           let result = await fetchParagraphCommentsDirect(
               index: target, provider: provider, priority: .preload) {
            noteMarkersResult(chapter: target, markers: result.markers)
            effectiveMarkers = DpMarker.normalized(result.markers)
            effectiveCards = DpCard.normalized(result.cards)
            if result.cacheSavedAt == nil, !effectiveMarkers.isEmpty {
                ReaderCache.saveDPAuthoritative(
                    bookUrl: currentBook.bookUrl, index: target,
                    markers: effectiveMarkers, cards: effectiveCards,
                    identity: provider.commentCacheIdentity)
            }
        }
        // 3) 热评：fetchHotData 种子先行，未齐直拉差集备齐；
        // 预载优先级最低，不与当前章抢请求；失败段留空。
        var hot = await fetchHotData(markers: effectiveMarkers, chapter: target, provider: provider, bookUrl: currentBook.bookUrl, priority: .preload)
        if !hot.complete, needsDiscussions, !effectiveMarkers.isEmpty,
           !Task.isCancelled {
            hot = await fetchHotDirect(
                markers: effectiveMarkers, chapter: target,
                provider: provider, bookUrl: currentBook.bookUrl,
                priority: .preload)
        }
        storeCommentBundle(ChapterCommentBundle(
            chapter: target, markers: effectiveMarkers,
            cards: effectiveCards, discussions: hot.discussions,
            discussionsComplete: hot.complete,
            failedParagraphs: hot.failedParagraphs))
        if target == index {
            // 预加载拉的已是当前章：材料主动合并上屏，再差集补拉。
            mergeCommentMaterialIntoCurrent(
                chapter: target, markers: effectiveMarkers, cards: effectiveCards,
                discussions: hot.discussions,
                discussionsComplete: hot.complete,
                failedParagraphs: hot.failedParagraphs)
            retriggerCurrentChapterHotDiff()
        } else if !hot.complete, abs(target - index) <= 1,
                  sections.contains(where: {
                      $0.chapterIndex == target && $0.state == .ready
                  }) {
            // 邻章未齐：后台补拉重备包（节流在 loadSectionIfNeeded）。
            loadSectionIfNeeded(chapter: target)
        }
        if let authorTask {
            let authorResult = await authorTask.value
            if !Task.isCancelled {
                storeAuthorResult(authorResult, chapter: target,
                                  authorFetchSettled: true)
            }
        }
        if Task.isCancelled { return }
        guard provider.book.bookUrl == providerBookUrl else { return }
        // 4) 卡片图 + 排版预热：一次做齐（prewarmPreparedChapter 内含下载缺图）。
        let title = titles.indices.contains(target) ? titles[target].title : ""
        await prewarmPreparedChapter(
            index: target, text: text, title: title,
            markers: effectiveMarkers, cards: effectiveCards,
            discussions: hot.discussions,
            discussionState: Top3DiscussionState(
                complete: hot.complete, failedParagraphs: hot.failedParagraphs,
                unsupported: provider.commentCapabilityState == .unsupported
                    && effectiveMarkers.isEmpty && hot.discussions.isEmpty),
            provider: provider
        )
        if Task.isCancelled { return }
        // 4.5) 头像预取进永久缓存：热评 + 本章说 Top-3 头像随预加载
        // 一起下，翻到那章直接出图，不再现拉灰占位。
        var avatarComments: [DpComment] = interactionHot
            ? hot.discussions.compactMap(\.hot) : []
        if interactionChapter {
            avatarComments.append(contentsOf: top3Items(discussions: hot.discussions).map(\.comment))
        }
        let avatarURLs = avatarComments.compactMap { comment -> URL? in
            guard !comment.avatar.isEmpty else { return nil }
            return provider.mediaURL(comment.avatar)
        }
        if !avatarURLs.isEmpty {
            preloadAvatarPrefetchHandle?.cancel()
            preloadAvatarPrefetchHandle = AvatarImageStore.shared.prefetch(urls: avatarURLs) {}
        }
        // 5) 面板首页预取：只给邻章（±1），远章不预取面板抢当前章；
        // 关 markers 不预取段评面板。
        if interactionMarkers, abs(target - index) <= 1 {
        await preloadCommentPanels(
            chapter: target, markers: effectiveMarkers,
            provider: provider, currentBook: currentBook
        )
        }
        if provider.kind == .local, !effectiveMarkers.isEmpty {
            prefetchDpWebPages(for: effectiveMarkers, provider: provider)
        }
    }

    /// 卡片图 + 排版预热：先取已清洗的在盘图，缺的下载；尺寸
    /// 没到不暂存材料（已落盘+bundle），尺寸到达后按盘上
    /// 数据包重放（replayPrewarmsFromCache）。清洗口径与当前章一致（hotCardFill，1.9.96 后改的口径；
    /// 旧代码的 artFill 已不对，预热图会命中不上开章时的查找）。
    func prewarmPreparedChapter(
        index: Int,
        text: String,
        title: String,
        markers: [DpMarker],
        cards: [DpCard],
        discussions: [ParagraphDiscussion],
        discussionState: Top3DiscussionState,
        provider: any ReaderDataProvider
    ) async {
        guard !text.isEmpty, !Task.isCancelled else { return }
        // 1.9.135：换章让路——取图期间用户点了换章（prewarmGeneration 变了），
        // 本次预热作废，不调 prewarmLayout，换章优先。
        let prewarmGenerationAtStart = prewarmGeneration
        // 关 markers 图卡不下载不预热。
        let normalizedCards = interactionMarkers ? DpCard.normalized(cards) : []
        // PF-08：预加载阶段下载失败的卡片图，本章预热不再反复请求。
        let pending = normalizedCards.filter {
            !failedDpCardImages.contains("\(index)#\(DpCardImageLoader.namespace(card: $0, provider: provider))")
        }
        let fetched = await fetchCardImages(cards: pending, provider: provider)
        for namespace in fetched.failed {
            failedDpCardImages.insert("\(index)#\(namespace)")
        }
        if Task.isCancelled { return }
        guard prewarmGenerationAtStart == prewarmGeneration else { return }
        if curlViewSize.width <= 1 || curlViewSize.height <= 1 {
            // 尺寸还没到：材料已落盘 + bundle，尺寸到达后
            // replayPrewarmsFromCache 按数据包补预热，不暂存。
            return
        }
        await prewarmLayout(
            index: index,
            text: text,
            title: title,
            markers: markers,
            cards: cards,
            discussions: discussions,
            discussionState: discussionState,
            sourceImages: fetched.images
        )
    }

    /// 预取段评详情第一页（10 条），打开面板时先显示缓存的引用原文和评论。
    func preloadCommentPanels(
        chapter: Int,
        markers: [DpMarker],
        provider: any ReaderDataProvider,
        currentBook: Book
    ) async {
        guard interactionMarkers else { return }
        // 阶段0：当前章热评未定稿时暂停面板预取，先让当前章交付；
        // 只预取评论数最高的 12 段，不再整章每段与热评重复请求。
        guard discussionsFetchingChapter != index else { return }
        let identity = provider.commentCacheIdentity
        let targets = Array(DpMarker.normalized(markers)
            .sorted { $0.count > $1.count }
            .prefix(12))
        var missing: [DpMarker] = []
        for marker in targets {
            let cached = await ReaderCache.loadDpPanelAsync(
                bookUrl: currentBook.bookUrl, index: chapter,
                paragraph: marker.paragraph, tab: "all", sort: "default",
                identity: identity, panelURL: marker.url
            )
            if cached?.isFresh(tab: "all") != true {
                missing.append(marker)
            }
        }
        guard !missing.isEmpty else { return }
        let fetched: [(DpMarker, DpPanelResult)] = await withTaskGroup(
            of: (DpMarker, DpPanelResult)?.self
        ) { group in
            for marker in missing {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    // 预加载面板走 lease：抢占标记检查点感知让路。
                    guard let lease = await CommentRequestLimiter.shared.acquireLease(priority: .preload) else {
                        return nil
                    }
                    if await lease.isCancelled {
                        await lease.release()
                        return nil
                    }
                    let panel = try? await provider.paragraphCommentPanel(
                        index: chapter, paragraph: marker.paragraph, offset: 0, limit: 10,
                        tab: "all", sort: "default", panelURLHint: marker.url,
                        forceRefresh: false, priority: .preload
                    )
                    let leaseCancelled = await lease.isCancelled
                    await lease.release()
                    guard !leaseCancelled, let panel, !panel.comments.isEmpty,
                          !panel.isStaleCache else { return nil }
                    return (marker, panel)
                }
            }
            var collected: [(DpMarker, DpPanelResult)] = []
            for await item in group {
                if let item { collected.append(item) }
            }
            return collected
        }
        for (marker, panel) in fetched {
            ReaderCache.saveDpPanelAuthoritative(
                bookUrl: currentBook.bookUrl, index: chapter,
                paragraph: marker.paragraph, tab: "all", sort: "default",
                comments: panel.comments, total: panel.total, counts: panel.counts,
                hasMore: panel.hasMore, identity: identity, panelURL: marker.url
            )
        }
    }

    /// 本地书源的段评是 qddp 网页：只静默预热阅读器会展示的前 3 段，
    /// 不截取所有段落，避免预加载变慢和流量过大。
    func prefetchDpWebPages(for markers: [DpMarker], provider: any ReaderDataProvider) {
        guard interactionMarkers else { return }
        // 1.9.133 13a：后端模式也预热前 3 段面板（2.0.17 起 markers 带 url，
        // 与本地同款直拉链路；原来只放本地）。
        let themed = markers
            .filter { ($0.url ?? "").isEmpty == false }
            .sorted { $0.count > $1.count }
            .prefix(3)
        let urls = themed.compactMap { marker -> URL? in
            guard let panelURL = marker.url else { return nil }
            return provider.dpPageURL(
                panelURL: panelURL,
                theme: effectiveIsDark ? "dark" : "light",
                background: effectiveHex
            )
        }
        guard !urls.isEmpty else { return }
        DpWebPrefetcher.shared.prefetch(urls)
    }


    /// 三点菜单里的「缓存后 20 章」：走预加载管线全量做齐（正文+段评+
    /// 热评+卡片图+排版预热），不只是下正文；目标 20 章。管线在后台跑，
    /// 本函数等本轮跑完再报完成；中途翻章会取消本轮、改跑阅读窗口，
    /// 已做完的章仍留在盘上，不重复报完成。
    func cacheNextChapters(count: Int = 20) async {
        guard provider != nil, !chapters.isEmpty else { return }
        let start = index
        let end = min(chapters.count, start + count)
        guard end > start else { return }
        showSyncBanner("正在缓存后 \(end - start) 章…")
        startPreload(after: start, count: count)
        guard let task = preloadTask else { return }
        let generation = preloadGeneration
        await task.value
        guard generation == preloadGeneration else { return }
        notice = "已缓存后 \(end - start) 章（正文+评论+排版），断网也能读"
        Diagnostics.shared.record("CACHE", "缓存后 \(end - start) 章（第 \(start + 1) 章起，全量预载）")
    }
}
