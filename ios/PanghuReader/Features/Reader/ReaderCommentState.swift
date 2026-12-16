import SwiftUI
import UIKit

// MARK: - 评论状态与完整性（单一真相）
//
// 从 ReaderView 拆出：评论组状态、排版快照拼装与结算、
// 完整性判定、重试排程。完整性只由 ChapterCommentBundle
// .completeness 一处表达（关组恒齐、markers 未知空不算齐、
// 神评/本章说任一组开 discussions 须覆盖全部段、作者说空
// 不占等待），本文件各入口只做转发，不再各算一份。

/// 当前章评论组状态单一真相：原 discussionsLoaded/Fetched/
/// Fetching/FetchFailed/CompleteChapter、失败段、指纹、任务
/// 与代次、快速重试档位、markers 真空确认与复核登记、邻章
/// 补拉节流全部收进这一份，ReaderView 只留同名转发访问器。
struct ReaderCommentState {
    var loadedChapter = -1
    var fetchedChapter = -1
    var fetchingChapter = -1
    var fetchFailedChapter = -1
    var completeChapter = -1
    var failedParagraphs: [Int] = []
    var markerFingerprint = ""
    var discussionsTask: Task<Void, Never>?
    var discussionsGeneration = 0
    var paragraphTask: Task<Void, Never>?
    var paragraphGeneration = 0
    /// 快速重试（1/2/3 秒三档）任务、去重键与已用档位。
    var retryTask: Task<Void, Never>?
    var retryDoneKey = ""
    var retryAttempt = 0
    /// markers 真空确认：settled 章集 + 空成功计数/时刻。
    var markersSettledChapters: Set<Int> = []
    var markersEmptyStreak: [Int: Int] = [:]
    var markersEmptyLastAt: [Int: Date] = [:]
    /// 非空种子后台复核登记（书#章#身份，热评带指纹）。
    var markersRevalidatedKeys: Set<String> = []
    var markersRevalidateInFlightKeys: Set<String> = []
    var discussionsRevalidatedKeys: Set<String> = []
    /// 邻章 section 未齐后台补拉节流（按章记时刻）。
    var sectionRetryAt: [Int: Date] = [:]

    /// 快照结算口径：热评/本章说组已齐、真无段评、或快速
    /// 重试三档耗尽仍失败（组彻底失败留空）才算结算；
    /// 部分到达、重试未耗尽不结算，不提前写快照重排。
    func hotSettledForSnapshot(chapter: Int, needsDiscussions: Bool,
                               markersKnownEmpty: Bool) -> Bool {
        if !needsDiscussions { return true }
        if completeChapter == chapter { return true }
        if markersKnownEmpty { return true }
        return fetchFailedChapter == chapter
            && retryAttempt >= 3 && retryTask == nil
    }
}

/// 开章排版快照：只供分页器 body 构建与 plainOffset 用，
/// 材料来自 bundle 单一真相 + 盘上缓存种子，按四组开关过滤
/// （markers/cards 认气泡组，discussions 认神评组，top3*
/// 认本章说组，authorNote* 认作者说组，各组互不连带）。
/// 作者说不进卷页分页，只进种子/live + 滚动显示。
struct LayoutExtrasSnapshot {
    var markers: [DpMarker] = []
    var cards: [DpCard] = []
    var discussions: [ParagraphDiscussion] = []
    var top3Markers: [DpMarker] = []
    var top3Discussions: [ParagraphDiscussion] = []
    var top3State = Top3DiscussionState()
    var cardImages: [String: UIImage] = [:]
    var authorNote: AuthorNote?
    var authorNoteComments: [DpComment] = []

    /// bundle 材料并入快照唯一口径（只增不减、空不覆盖
    /// 非空）：交付种子、驻留 section、bundle 暂存三路共用，
    /// 不再各写一份合并。top3State 只升不降：bundle 完整且
    /// 覆盖全部段才置 complete，未齐不降已有定稿。
    mutating func merge(bundle: ChapterCommentBundle,
                        markersOn: Bool, hotOn: Bool,
                        chapterOn: Bool, authorOn: Bool,
                        markersSettled: Bool) {
        if markersOn {
            markers = DpMarker.normalized(markers + bundle.markers)
            cards = DpCard.normalized(cards + bundle.cards)
        }
        if hotOn {
            discussions = ParagraphDiscussion.normalized(
                discussions + bundle.discussions)
        }
        if chapterOn {
            top3Markers = DpMarker.normalized(top3Markers + bundle.markers)
            top3Discussions = ParagraphDiscussion.normalized(
                top3Discussions + bundle.discussions)
        }
        if authorOn, authorNote == nil {
            authorNote = bundle.authorNote
            if authorNoteComments.isEmpty {
                authorNoteComments = bundle.authorNoteComments
            }
        }
        let mergedDiscussions = ParagraphDiscussion.normalized(
            discussions + top3Discussions)
        // 问题7：实际材料推翻静态不支持判定——快照里已有
        // 标记/热评就不许再标 unsupported 压本章说卡。
        if !markers.isEmpty || !top3Markers.isEmpty
            || !mergedDiscussions.isEmpty {
            top3State.unsupported = false
        }
        let covered = ParagraphDiscussion.hotCoveredParagraphs(mergedDiscussions)
        let markersKnown = !bundle.markers.isEmpty || markersSettled
        if bundle.discussionsComplete, markersKnown,
           bundle.markers.allSatisfy({
               covered.union(bundle.failedParagraphs).contains($0.paragraph)
           }) {
            top3State = Top3DiscussionState(
                complete: true, failedParagraphs: bundle.failedParagraphs)
        } else if top3State.failedParagraphs.isEmpty,
                  !bundle.failedParagraphs.isEmpty {
            top3State = Top3DiscussionState(
                complete: top3State.complete,
                failedParagraphs: bundle.failedParagraphs)
        }
    }
}

@MainActor
extension ReaderView {
    /// 开章时同步读盘上缓存拼排版快照（1.9.96，第 4 条的落地点）：
    /// 段评标记/卡片走 DP 缓存，热评走讨论缓存（指纹对不上就按空算，
    /// 不拿旧章的 Top-3 冒充），卡片原图只取已清洗的在盘图（冷章等齐时交付种子另带
    /// 已备好的原图；缓存章缺图后台下、结算时一次写回）。
    /// 本地文件书没有段评/热评缓存，快照恒为空。
    func takeLayoutExtrasSnapshot(chapter: Int) -> LayoutExtrasSnapshot {
        var snapshot = LayoutExtrasSnapshot()
        guard localFileBook == nil, let provider else { return snapshot }
        let identity = provider.commentCacheIdentity
        // 快照拼装处四组过滤：关组材料不进快照、不拼气泡/卡。
        var rawMarkers: [DpMarker] = []
        if let dp = ReaderCache.loadDP(bookUrl: book.bookUrl, index: chapter, identity: identity) {
            rawMarkers = DpMarker.normalized(dp.markers)
            if interactionMarkers {
                snapshot.markers = rawMarkers
                snapshot.cards = DpCard.normalized(dp.cards)
            }
            if interactionChapter {
                snapshot.top3Markers = rawMarkers
            }
        }
        // 阶段1单一真相：热评认领不依赖 DP 是否命中。DP 为空/identity
        // 变化时 discussions 缓存仍作种子，整章不因一处缺失全无卡。
        // 指纹只判补差集，永不作展示门控。
        if let cached = ReaderCache.loadDiscussions(bookUrl: book.bookUrl, index: chapter, identity: identity),
           !cached.discussions.isEmpty {
            let normalized = ParagraphDiscussion.normalized(cached.discussions)
            if interactionHot { snapshot.discussions = normalized }
            if interactionChapter { snapshot.top3Discussions = normalized }
            snapshot.top3State = Top3DiscussionState(
                complete: cached.complete,
                failedParagraphs: cached.failedParagraphs,
                fetchFailed: interactionChapter
                    && discussionsFetchFailedChapter == chapter,
                // 有热评材料即按支持显示（问题7）。
                unsupported: false
            )
        } else if provider.commentCapabilityState == .unsupported,
                  rawMarkers.isEmpty {
            snapshot.top3State = Top3DiscussionState(
                complete: false, failedParagraphs: [], unsupported: true)
        } else if discussionsFetchFailedChapter == chapter {
            // markers 整组失败且无讨论缓存：失败态进快照，
            // 卷页章末出失败卡，不静默留空。
            snapshot.top3State = Top3DiscussionState(
                complete: false, failedParagraphs: [], fetchFailed: true)
        }
        // markers 整组失败且无讨论缓存时失败态也要进快照，
        // 卷页首帧出失败卡，不伪装真空/无卡。
        if interactionChapter, discussionsFetchFailedChapter == chapter,
           !snapshot.top3State.complete {
            snapshot.top3State.fetchFailed = true
        }
        // bundle 单一真相并入：邻章/预载提前备齐的材料同读一份。
        if let bundle = commentBundlesByChapter[chapter] {
            snapshot.merge(
                bundle: bundle,
                markersOn: interactionMarkers, hotOn: interactionHot,
                chapterOn: interactionChapter, authorOn: interactionAuthor,
                markersSettled: markersSettledChapters.contains(chapter))
        }
        let reference = UIColor(palette.hotCardFill)
        let accent = UIColor(palette.accent)
        for card in snapshot.cards {
            let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
            if let image = DpCardImageStore.shared.cleanedImage(
                namespace: namespace, reference: reference, accent: accent
            ) {
                snapshot.cardImages[card.src] = image
            }
        }
        return snapshot
    }

    /// 1.9.135：用当前 live 态拼一份排版快照（与 takeLayoutExtrasSnapshot
    /// 同一份形状，供评论到达后写回 layoutExtrasSnapshot）。
    /// 盘上缓存可能还没写盘（刚到的 markers/discussions 先在内存里），
    /// 所以不用读盘；discussions 只认与当前 markers 指纹一致的 live 讨论，
    /// 指纹对不上（旧章/旧标记的残留）不进快照；卡片原图优先用已清洗好的
    /// live 图，缺的从盘上补。
    func liveLayoutExtrasSnapshot(chapter: Int) -> LayoutExtrasSnapshot {
        var snapshot = LayoutExtrasSnapshot()
        guard localFileBook == nil, let provider else { return snapshot }
        // 阶段1：指纹永不作展示门控；live 与已有快照只增不减合并，
        // 空永不覆盖非空。直拉/后端 markers 指纹差异不再丢种子热评。
        // 快照拼装处四组过滤（同 take 口径）。
        let rawMarkers = DpMarker.normalized(
            !dpMarkers.isEmpty ? dpMarkers
                : (!layoutExtrasSnapshot.markers.isEmpty
                   ? layoutExtrasSnapshot.markers
                   : layoutExtrasSnapshot.top3Markers))
        if interactionMarkers {
            snapshot.markers = rawMarkers
            snapshot.cards = DpCard.normalized(
                dpCards.isEmpty ? layoutExtrasSnapshot.cards : dpCards)
        }
        if interactionChapter {
            snapshot.top3Markers = rawMarkers
        }
        let liveParagraphs = Set(discussions.map { $0.marker.paragraph })
        let keptSeed = (layoutExtrasSnapshot.discussions
                        + layoutExtrasSnapshot.top3Discussions).filter {
            !liveParagraphs.contains($0.marker.paragraph)
        }
        let mergedDiscussions = ParagraphDiscussion.normalized(keptSeed + discussions)
        if interactionHot { snapshot.discussions = mergedDiscussions }
        if interactionChapter { snapshot.top3Discussions = mergedDiscussions }
        if interactionAuthor {
            let authorResult = storedAuthorResult(chapter: chapter)
            snapshot.authorNote = authorResult?.authorNote
                ?? layoutExtrasSnapshot.authorNote
            snapshot.authorNoteComments = authorResult?.authorNoteComments?.comments
                ?? layoutExtrasSnapshot.authorNoteComments
        }
        snapshot.top3State = Top3DiscussionState(
            // complete 只认当前 live 定稿，不再 OR 旧快照——
            // 旧 complete 会把未齐误报齐、挡住差集补拉。
            complete: discussionsCompleteChapter == chapter,
            failedParagraphs: discussionsFailedParagraphs.isEmpty
                ? layoutExtrasSnapshot.top3State.failedParagraphs
                : discussionsFailedParagraphs,
            // 优化2：整组拉取失败（markers 未知等）也要显式
            // 部分失败+重试，不许卡在「段评加载中…」假加载。
            fetchFailed: interactionChapter
                && discussionsFetchFailedChapter == chapter,
            // 有标记/热评材料即按支持显示（问题7）。
            unsupported: provider.commentCapabilityState == .unsupported
                && rawMarkers.isEmpty && mergedDiscussions.isEmpty
        )
        let reference = UIColor(palette.hotCardFill)
        let accent = UIColor(palette.accent)
        for card in snapshot.cards {
            if let image = dpCardImages[card.src] {
                snapshot.cardImages[card.src] = image
                continue
            }
            let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
            if let image = DpCardImageStore.shared.cleanedImage(
                namespace: namespace, reference: reference, accent: accent
            ) {
                snapshot.cardImages[card.src] = image
            }
        }
        return snapshot
    }

    /// 评论组结算后把 live 态一次写回排版快照：只认组结算
    /// （齐、真无段评、或快速重试耗尽彻底失败留空）+ 卡图
    /// 结算（到齐或下载失败留空），部分到达只合并 live/
    /// 落盘、不写快照反复重排。整包/失败留空冻结章绝不
    /// 二次重排；提前交付的 backfillChapter 在此结算时
    /// 只写一次、按页首锚点对齐不跳页（问题1/3/4）。
    /// 滚动模式不用（live 态已直接展示）。
    func scheduleLayoutExtrasSnapshotRefresh(chapter: Int) {
        guard chapter == index else { return }
        if turnMode == "scroll" {
            // 滚动模式 live 态直接展示、不写快照；组齐后
            // 清补齐标记，免 .last 意图永不消费反复拽回。
            if deliveryState.backfillChapter == chapter,
               deliveryCompleteness(chapter: chapter).all {
                deliveryState.backfillChapter = -1
            }
            return
        }
        let markers = currentHotMarkers
        let liveCompleteness = completeness(
            chapter: chapter, markers: markers,
            discussions: discussions,
            completeFlag: discussionsCompleteChapter == chapter)
        // 交付冻结：整包齐/失败留空结算章后台回填只更新
        // 缓存/bundle，不写快照、不重排、不改落点。提前
        // 交付章（backfillChapter）不在冻结之列，组结算
        // 时在此合并写一次。显式动作（点失败卡重试/四组
        // 开关变化/重登）会先清标记开启新一轮。
        if wholeDeliveredChapter == chapter
            || deliveryState.snapshotSettledChapter == chapter {
            return
        }
        let markersKnownEmpty = markers.isEmpty
            && markersKnown(chapter: chapter, markers: markers)
        let hotSettled = commentState.hotSettledForSnapshot(
            chapter: chapter, needsDiscussions: needsDiscussions,
            markersKnownEmpty: markersKnownEmpty)
        // markers 未知空且重试耗尽：段评组彻底失败留空结算，
        // 不无限等（重登/手动重试开启新一轮）。
        let markersSettled = !needsMarkers || !markers.isEmpty
            || markersSettledChapters.contains(chapter)
            || discussionsFetchFailedChapter == chapter
            || (discussionsRetryAttempt >= 3 && discussionsRetryTask == nil
                && paragraphCommentsTask == nil)
        let cardsSettled = !interactionMarkers || dpCards.allSatisfy {
            dpCardImages[$0.src] != nil
                || failedDpCardNamespaces.contains(
                    DpCardImageLoader.namespace(card: $0, provider: provider))
        }
        guard hotSettled, markersSettled, cardsSettled else { return }
        refreshLayoutExtrasSnapshotIfChanged(chapter: chapter)
        if deliveryState.backfillChapter == chapter {
            deliveryState.backfillChapter = -1
        }
        if liveCompleteness.all {
            wholeDeliveredChapter = chapter
            deliveryState.snapshotSettledChapter = -1
            deliveryState.phase = .delivered(chapter: chapter, whole: true)
        } else {
            deliveryState.snapshotSettledChapter = chapter
            Diagnostics.shared.record("LOAD",
                "第\(chapter + 1)章评论组彻底失败留空结算 气泡=\(liveCompleteness.bubble) 热评=\(liveCompleteness.hot) 本章说=\(liveCompleteness.chapter)")
        }
    }

    /// 快照写回唯一入口：live 态拼出的快照指纹与当前快照
    /// 一致就不碰；变了才一次写回，并 bump curlReflowRevision
    /// 让分页器按当前页首锚点重定位，正在读的那页不动。
    func refreshLayoutExtrasSnapshotIfChanged(chapter: Int) {
        guard turnMode != "scroll", localFileBook == nil,
              chapter == index, loadedIndex == chapter else { return }
        let next = liveLayoutExtrasSnapshot(chapter: chapter)
        guard snapshotFingerprint(of: next) != layoutExtrasSnapshotFingerprint else { return }
        Diagnostics.shared.record("LOAD",
            "第\(chapter + 1)章组结算写回快照一次")
        layoutExtrasSnapshot = next
        curlLayoutPrepareBox.attemptedKey = nil
        curlReflowRevision += 1
        // 快照变了后台重排，期间旧 layout 占位，不在 body 现排。
        scheduleCurlLayoutPrepare()
    }

    /// markers 结果三态登记（孤岛口径）：非空清真空计数；
    /// 空成功一次即记 settled 真空并落盘（调用方权威保存空
    /// markers，dpComplete=true），真空章二次打开不等待；
    /// 失败/超时/401 调用方不调这里，永不 settled。
    func noteMarkersResult(chapter: Int, markers: [DpMarker]) {
        if !markers.isEmpty {
            markersEmptyStreak[chapter] = nil
            markersEmptyLastAt[chapter] = nil
            markersSettledChapters.remove(chapter)
            return
        }
        let now = Date()
        if let last = markersEmptyLastAt[chapter],
           now.timeIntervalSince(last) < 1 {
            return
        }
        markersEmptyLastAt[chapter] = now
        let streak = (markersEmptyStreak[chapter] ?? 0) + 1
        markersEmptyStreak[chapter] = streak
        if streak >= 1 {
            markersSettledChapters.insert(chapter)
        }
    }

    /// markers 真空结算的落盘认领：章包 dpComplete=true 且
    /// markers 为空 = 已结算真空（同源），冷启动/二次打开
    /// 直接算齐不等待；非空 markers 不走此路。
    func markersSettledPersisted(chapter: Int) -> Bool {
        guard let provider,
              let pack = ReaderCache.loadChapterPack(
                bookUrl: book.bookUrl, index: chapter),
              pack.dpComplete == true, pack.dpSavedAt != nil,
              (pack.markers ?? []).isEmpty,
              ReaderCache.sameCommentSource(
                pack.identity, provider.commentCacheIdentity)
        else { return false }
        return true
    }

    /// 整包/整组齐判定统一口径：全部入口委托 bundle 四组
    /// 判定；关组恒齐、markers 未知空不算齐（真空 settled
    /// 算齐）、单段失败登记算该段结算、作者说以结算为准。
    func completeness(
        chapter: Int, markers: [DpMarker],
        discussions: [ParagraphDiscussion], completeFlag: Bool,
        failedParagraphs: [Int] = []
    ) -> ChapterCommentBundle.Completeness {
        ChapterCommentBundle(
            chapter: chapter, markers: markers,
            discussions: discussions,
            discussionsComplete: completeFlag,
            failedParagraphs: failedParagraphs
        ).completeness(
            bubbleOn: interactionMarkers, hotOn: interactionHot,
            chapterOn: interactionChapter, authorOn: interactionAuthor,
            markersSettled: markersSettledChapters.contains(chapter)
                || markersSettledPersisted(chapter: chapter),
            authorSettled: authorGroupSettled(chapter: chapter))
    }

    func discussionsGroupComplete(
        chapter: Int, markers: [DpMarker],
        discussions: [ParagraphDiscussion], completeFlag: Bool,
        failedParagraphs: [Int] = []
    ) -> Bool {
        completeness(
            chapter: chapter, markers: markers,
            discussions: discussions, completeFlag: completeFlag,
            failedParagraphs: failedParagraphs
        ).all
    }

    /// 交付完整性：盘上缓存 + 驻留 section + bundle 单一
    /// 真相三路种子并集后按同一口径判定（冷章等齐循环、
    /// 缓存完整判定共用，不各算一份）。
    func deliveryCompleteness(chapter: Int) -> ChapterCommentBundle.Completeness {
        guard localFileBook == nil, let provider else {
            return completeness(
                chapter: chapter, markers: [], discussions: [],
                completeFlag: true)
        }
        let identity = provider.commentCacheIdentity
        let cachedDP = ReaderCache.loadDP(
            bookUrl: book.bookUrl, index: chapter, identity: identity)
        let cachedDiscussions = ReaderCache.loadDiscussions(
            bookUrl: book.bookUrl, index: chapter, identity: identity)
        let resident = sections.first {
            $0.chapterIndex == chapter && $0.state == .ready
        }
        let bundle = commentBundlesByChapter[chapter]
        let markers = DpMarker.normalized(
            (cachedDP?.markers ?? []) + (resident?.markers ?? [])
                + (bundle?.markers ?? []))
        let discussions = ParagraphDiscussion.normalized(
            (cachedDiscussions?.discussions ?? [])
                + (resident?.discussions ?? [])
                + (bundle?.discussions ?? []))
        let completeFlag = (cachedDiscussions?.complete ?? false)
            || (resident?.discussionsComplete ?? false)
            || (bundle?.discussionsComplete ?? false)
        let failed = Array(Set(
            (cachedDiscussions?.failedParagraphs ?? [])
                + (resident?.failedParagraphs ?? [])
                + (bundle?.failedParagraphs ?? []))).sorted()
        return completeness(
            chapter: chapter, markers: markers,
            discussions: discussions, completeFlag: completeFlag,
            failedParagraphs: failed)
    }

    /// 热评/本章说直拉差集并等结算：缺段批量+逐段兜底
    /// （fetchHotFirstsBatch 内），合并只增不减、权威落盘、
    /// 进 bundle 单一真相。冷章等齐重试、邻章装配、预载
    /// 备齐共用，不走 fetchHotData 种子先回后台复核的路。
    func fetchHotDirect(
        markers rawMarkers: [DpMarker], chapter: Int,
        provider: any ReaderDataProvider, bookUrl: String,
        priority: CommentFetchPriority
    ) async -> (discussions: [ParagraphDiscussion], complete: Bool, failedParagraphs: [Int]) {
        let markers = DpMarker.normalized(rawMarkers)
        guard needsDiscussions, supportsChapterDiscussions(provider),
              !markers.isEmpty else {
            return ([], markersKnown(chapter: chapter, markers: markers), [])
        }
        let identity = provider.commentCacheIdentity
        let cached = await ReaderCache.loadDiscussionsAsync(
            bookUrl: bookUrl, index: chapter, identity: identity)
        let bundleDiscussions = commentBundlesByChapter[chapter]?.discussions ?? []
        let seed = ParagraphDiscussion.normalized(
            (cached?.discussions ?? []) + bundleDiscussions)
        let covered = ParagraphDiscussion.hotCoveredParagraphs(seed)
        // 已记失败段算结算（孤岛单项失败留空）：二次打开
        // 不再重试等待，手动重试走显式入口清失败再拉。
        let settledFailed = Set(
            (cached?.failedParagraphs ?? [])
                + (commentBundlesByChapter[chapter]?.failedParagraphs ?? []))
        let targets = markers.filter {
            !covered.contains($0.paragraph)
                && !settledFailed.contains($0.paragraph)
        }
        var merged = seed
        var failed: [Int] = []
        if !targets.isEmpty {
            let result = await fetchHotFirstsBatch(
                markers: targets, chapter: chapter,
                provider: provider, priority: priority)
            let fresh = Set(result.discussions.map { $0.marker.paragraph })
            merged = ParagraphDiscussion.normalized(
                seed.filter { !fresh.contains($0.marker.paragraph) }
                    + result.discussions)
            failed = result.failedParagraphs
        }
        let mergedCovered = ParagraphDiscussion.hotCoveredParagraphs(merged)
        let missing = markers.map(\.paragraph).filter {
            !mergedCovered.contains($0)
        }
        let failedAll = Array(Set(
            failed + missing + Array(settledFailed))).sorted()
        // 结算口径：每段或覆盖或失败登记即 complete，
        // 不要求全覆盖、不要求非空（全段失败也结算留空）。
        let settledAll = mergedCovered.union(failedAll)
        let complete = markers.allSatisfy {
            settledAll.contains($0.paragraph)
        }
        await waitForMarkersAuthoritativeWrite(
            bookUrl: bookUrl, chapter: chapter, identity: identity)
        ReaderCache.saveDiscussionsAuthoritative(
            bookUrl: bookUrl, index: chapter, discussions: merged,
            identity: identity,
            markerFingerprint: ReaderCache.markerFingerprint(markers),
            complete: complete, failedParagraphs: failedAll)
        storeCommentBundle(ChapterCommentBundle(
            chapter: chapter, markers: markers,
            discussions: merged, discussionsComplete: complete,
            failedParagraphs: failedAll))
        return (merged, complete, failedAll)
    }

    /// 预取/复核/邻章材料完成时进当前章 live 态并上屏：
    /// 默认并集只增不减、空不覆盖非空；authoritative* 为真时
    /// 整份替换（后台权威刷新结果，删除/变少如实上屏）。
    /// 齐了定稿，未齐清定稿留差集补拉。
    func mergeCommentMaterialIntoCurrent(
        chapter: Int, markers: [DpMarker], cards: [DpCard],
        discussions newDiscussions: [ParagraphDiscussion],
        discussionsComplete: Bool, failedParagraphs: [Int],
        authoritativeMarkers: Bool = false,
        authoritativeDiscussions: Bool = false
    ) {
        guard chapter == index else { return }
        // 问题7 解冻例外：冻结章 live 尚无任何评论材料、
        // 后到材料非空时解冻一次合并上屏（锚点对齐不跳
        // 页走快照写回链）。旧口径材料只进 bundle，本章
        // 气泡/热评/本章说全程不显示且无失败入口。
        if (wholeDeliveredChapter == chapter
            || deliveryState.snapshotSettledChapter == chapter),
           dpMarkers.isEmpty, discussions.isEmpty,
           !markers.isEmpty || !newDiscussions.isEmpty {
            wholeDeliveredChapter = -1
            deliveryState.snapshotSettledChapter = -1
            deliveryState.backfillChapter = chapter
            Diagnostics.shared.record("LOAD",
                "第\(chapter + 1)章冻结后到评论材料，解冻合并上屏")
        }
        // 交付冻结章：回填材料只进 bundle 单一真相（重进
        // 章时整包上屏），不改 live 显示、不顶走正文。
        if wholeDeliveredChapter == chapter
            || deliveryState.snapshotSettledChapter == chapter {
            storeCommentBundle(
                ChapterCommentBundle(
                    chapter: chapter, markers: markers, cards: cards,
                    discussions: newDiscussions,
                    discussionsComplete: discussionsComplete,
                    failedParagraphs: failedParagraphs),
                authoritativeMarkers: authoritativeMarkers,
                authoritativeDiscussions: authoritativeDiscussions)
            return
        }
        if authoritativeMarkers {
            dpMarkers = DpMarker.normalized(markers)
            dpCards = DpCard.normalized(cards)
            noteMarkersResult(chapter: chapter, markers: dpMarkers)
            if !dpCards.isEmpty { loadDpCardImages() }
        } else {
            if !markers.isEmpty {
                dpMarkers = DpMarker.normalized(dpMarkers + markers)
                noteMarkersResult(chapter: chapter, markers: dpMarkers)
            }
            if !cards.isEmpty {
                dpCards = DpCard.normalized(dpCards + cards)
                loadDpCardImages()
            }
        }
        if authoritativeDiscussions {
            discussions = ParagraphDiscussion.normalized(newDiscussions)
            discussionsLoadedChapter = chapter
            discussionsFailedParagraphs = failedParagraphs
        } else {
            if !newDiscussions.isEmpty {
                discussions = ParagraphDiscussion.normalized(
                    discussions + newDiscussions)
                discussionsLoadedChapter = chapter
            }
            if !failedParagraphs.isEmpty {
                discussionsFailedParagraphs = failedParagraphs
            }
        }
        let mergedMarkers = currentHotMarkers
        if discussionsGroupComplete(
            chapter: chapter, markers: mergedMarkers,
            discussions: discussions,
            completeFlag: discussionsComplete
                || discussionsCompleteChapter == chapter,
            failedParagraphs: discussionsFailedParagraphs) {
            if needsDiscussions, !mergedMarkers.isEmpty {
                discussionsCompleteChapter = chapter
                discussionsFetchedChapter = chapter
            }
        } else if needsDiscussions {
            discussionsCompleteChapter = -1
            discussionsFetchedChapter = -1
            if wholeDeliveredChapter == chapter {
                wholeDeliveredChapter = -1
            }
        }
        // live 材料同步 bundle 单一真相，邻章/重进同读一份；
        // 权威替换时 bundle 同步替换，不留已删材料。
        storeCommentBundle(
            ChapterCommentBundle(
                chapter: chapter, markers: dpMarkers, cards: dpCards,
                discussions: discussions,
                discussionsComplete: discussionsCompleteChapter == chapter,
                failedParagraphs: discussionsFailedParagraphs),
            authoritativeMarkers: authoritativeMarkers,
            authoritativeDiscussions: authoritativeDiscussions)
        revealNewCommentsAnimated()
        scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
        scrollToChapterEndIfArrived()
    }

    /// 热评权威写前等段评权威写落盘（顺序门）：段评复核在途
    /// 时最多等 25 秒，超时/取消照常写热评不死等。
    func waitForMarkersAuthoritativeWrite(
        bookUrl: String, chapter: Int, identity: String
    ) async {
        let key = "\(bookUrl)#\(chapter)#\(identity)"
        var waited = 0
        while markersRevalidateInFlightKeys.contains(key), waited < 250 {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
    }

    /// markers 种子后台权威刷新：同章一轮会话一次，整章结果
    /// saveDPAuthoritative 整份替换（先于热评权威写）；当前章
    /// 替换上屏+补热评，邻章替换驻留材料并重备排版包。
    /// 单次空成功未确证真空不权威清种子，失败清登记排重试。
    func revalidateMarkersInBackground(
        chapter: Int, provider: any ReaderDataProvider, bookUrl: String,
        seedMarkers: [DpMarker], seedCards: [DpCard],
        priority: CommentFetchPriority
    ) {
        guard needsMarkers else { return }
        let identity = provider.commentCacheIdentity
        let key = "\(bookUrl)#\(chapter)#\(identity)"
        guard !markersRevalidatedKeys.contains(key) else { return }
        markersRevalidatedKeys.insert(key)
        markersRevalidateInFlightKeys.insert(key)
        Task {
            defer { markersRevalidateInFlightKeys.remove(key) }
            let result = await fetchParagraphCommentsDirect(
                index: chapter, provider: provider, priority: priority)
            guard book.bookUrl == bookUrl,
                  ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity) else { return }
            guard let result else {
                markersRevalidatedKeys.remove(key)
                if chapter == index {
                    if seedMarkers.isEmpty {
                        discussionsFetchFailedChapter = chapter
                        scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
                    }
                    scheduleHotRetry(chapter: chapter, markers: seedMarkers,
                                     forceMarkers: true)
                }
                return
            }
            noteMarkersResult(chapter: chapter, markers: result.markers)
            let freshMarkers = DpMarker.normalized(result.markers)
            let freshCards = DpCard.normalized(result.cards)
            // 权威口径：整章直拉成功且非空（或两次空确证真空）
            // 才整份替换；缓存回包/单次空不删种子。
            // 真空一次结算落盘；但种子非空时单次空不权威清
            // 种子（防假空删气泡），种子空时空结果即真空结算。
            let authoritative = result.cacheSavedAt == nil
                && (!freshMarkers.isEmpty || !freshCards.isEmpty
                    || (seedMarkers.isEmpty
                        && markersSettledChapters.contains(chapter)))
            let mergedMarkers = authoritative ? freshMarkers
                : DpMarker.normalized(seedMarkers + result.markers)
            let mergedCards = authoritative ? freshCards
                : DpCard.normalized(seedCards + result.cards)
            if authoritative {
                ReaderCache.saveDPAuthoritative(
                    bookUrl: bookUrl, index: chapter,
                    markers: freshMarkers, cards: freshCards,
                    identity: identity)
            } else if result.markers.isEmpty && result.cards.isEmpty {
                // 单次空未确证：清复核登记，统一重试再确认。
                markersRevalidatedKeys.remove(key)
                if chapter == index {
                    scheduleHotRetry(chapter: chapter, markers: seedMarkers,
                                     forceMarkers: true)
                }
            }
            if chapter == index {
                mergeCommentMaterialIntoCurrent(
                    chapter: chapter, markers: mergedMarkers,
                    cards: mergedCards, discussions: [],
                    discussionsComplete: false,
                    failedParagraphs: discussionsFailedParagraphs,
                    authoritativeMarkers: authoritative)
                if needsDiscussions, !mergedMarkers.isEmpty {
                    fetchChapterComments(mergedMarkers)
                }
            } else if let offset = sections.firstIndex(where: {
                $0.chapterIndex == chapter && $0.state == .ready
            }) {
                sections[offset].markers = authoritative ? mergedMarkers
                    : DpMarker.normalized(
                        sections[offset].markers + mergedMarkers)
                sections[offset].cards = authoritative ? mergedCards
                    : DpCard.normalized(
                        sections[offset].cards + mergedCards)
                if pagedSeamlessActive, curlViewSize.width > 1,
                   curlViewSize.height > 1 {
                    let section = sections[offset]
                    let size = curlLayoutSize(
                        config: curlLayoutConfig(title: section.title))
                    scheduleFlowChapterBundlePrepare(section: section, size: size)
                }
            }
        }
    }

    /// discussions 种子后台权威刷新：整章批量再拉，整份覆盖
    /// 成功才 saveDiscussionsAuthoritative 替换（段评权威写
    /// 之后）；部分结果并集保种子、清登记留重试补齐。
    func revalidateDiscussionsInBackground(
        chapter: Int, markers: [DpMarker],
        provider: any ReaderDataProvider, bookUrl: String,
        seed: [ParagraphDiscussion], priority: CommentFetchPriority
    ) {
        guard needsDiscussions, !markers.isEmpty else { return }
        let identity = provider.commentCacheIdentity
        let fingerprint = ReaderCache.markerFingerprint(markers)
        let key = "\(bookUrl)#\(chapter)#\(identity)#\(fingerprint)"
        guard !discussionsRevalidatedKeys.contains(key) else { return }
        discussionsRevalidatedKeys.insert(key)
        Task {
            let result = await fetchHotFirstsBatch(
                markers: markers, chapter: chapter,
                provider: provider, priority: priority)
            guard book.bookUrl == bookUrl,
                  ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity) else { return }
            let resultCovered = ParagraphDiscussion.hotCoveredParagraphs(result.discussions)
            let resultComplete = !result.discussions.isEmpty
                && result.failedParagraphs.isEmpty
                && markers.allSatisfy { resultCovered.contains($0.paragraph) }
            let merged = resultComplete
                ? ParagraphDiscussion.normalized(result.discussions)
                : ParagraphDiscussion.normalized(seed + result.discussions)
            let covered = ParagraphDiscussion.hotCoveredParagraphs(merged)
            let missing = markers.map(\.paragraph).filter {
                !covered.contains($0)
            }
            let failed = resultComplete ? []
                : Array(Set(result.failedParagraphs + missing)).sorted()
            // 孤岛结算：覆盖∪失败登记全段即 complete，
            // 单段失败留空不再后台反复重试等待。
            let settledAll = covered.union(failed)
            let complete = markers.allSatisfy {
                settledAll.contains($0.paragraph)
            }
            // 顺序门：段评权威写先落盘，热评权威写后。
            await waitForMarkersAuthoritativeWrite(
                bookUrl: bookUrl, chapter: chapter, identity: identity)
            guard book.bookUrl == bookUrl,
                  ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity) else { return }
            ReaderCache.saveDiscussionsAuthoritative(
                bookUrl: bookUrl, index: chapter, discussions: merged,
                identity: identity, markerFingerprint: fingerprint,
                complete: complete, failedParagraphs: failed)
            if !complete {
                // 部分结果不清种子，但允许统一重试再复核补齐。
                discussionsRevalidatedKeys.remove(key)
            }
            if chapter == index {
                mergeCommentMaterialIntoCurrent(
                    chapter: chapter, markers: markers, cards: [],
                    discussions: merged, discussionsComplete: complete,
                    failedParagraphs: failed,
                    authoritativeDiscussions: resultComplete)
                if !complete {
                    scheduleHotRetry(chapter: chapter, markers: markers)
                }
            } else if let offset = sections.firstIndex(where: {
                $0.chapterIndex == chapter && $0.state == .ready
            }) {
                sections[offset].discussions = resultComplete ? merged
                    : ParagraphDiscussion.normalized(
                        sections[offset].discussions + merged)
                sections[offset].discussionsComplete = complete
                sections[offset].failedParagraphs = failed
                if pagedSeamlessActive, curlViewSize.width > 1,
                   curlViewSize.height > 1 {
                    let section = sections[offset]
                    let size = curlLayoutSize(
                        config: curlLayoutConfig(title: section.title))
                    scheduleFlowChapterBundlePrepare(section: section, size: size)
                }
            }
        }
    }

    /// markers 是否已知：非空即已拉到；为空只有真空确认
    /// （markersSettledChapters）或三组全关才算已知，没拉到
    /// （失败/超时/401/未发）是未知，未知不算齐、不定稿。
    func markersKnown(chapter: Int, markers: [DpMarker]) -> Bool {
        !needsMarkers || !markers.isEmpty
            || markersSettledChapters.contains(chapter)
    }

    /// 热评是否覆盖全部 markers 段（空 markers 真空时真空成立，
    /// 调用方须先用 markersKnown 排除未知空）。
    func hotCoverageComplete(markers: [DpMarker],
                                     discussions: [ParagraphDiscussion]) -> Bool {
        // 结算口径：覆盖∪失败登记全段即齐，单段失败不
        // 再判未齐触发后台反复重试。
        let settled = ParagraphDiscussion
            .hotCoveredParagraphs(discussions)
            .union(discussionsFailedParagraphs)
        return markers.allSatisfy { settled.contains($0.paragraph) }
    }

    /// 当前章热评入参 markers（live 优先，快照 Top-3 兜底）。
    var currentHotMarkers: [DpMarker] {
        DpMarker.normalized(!dpMarkers.isEmpty ? dpMarkers
                            : layoutExtrasSnapshot.top3Markers)
    }

    /// 当前章是否未齐：markers 未知、或有段缺热评、或未定稿。
    func currentChapterHotIncomplete() -> Bool {
        guard localFileBook == nil, provider != nil else { return false }
        // 完整性一处表达；气泡组单独未齐（markers 未知）也算
        // 未齐，神评/本章说关时不误报热评未齐由判定内门控。
        let markers = currentHotMarkers
        if markers.isEmpty {
            return needsMarkers
                && !markersSettledChapters.contains(index)
                && !markersSettledPersisted(chapter: index)
        }
        guard needsDiscussions else { return false }
        return !completeness(
            chapter: index, markers: markers,
            discussions: discussions,
            completeFlag: discussionsCompleteChapter == index,
            failedParagraphs: discussionsFailedParagraphs
        ).all
    }

    /// 快速重试档位清零（成功/换章/重登/手动重试共用）。
    func resetHotRetry() {
        discussionsRetryTask?.cancel()
        discussionsRetryTask = nil
        discussionsRetryDoneKey = ""
        discussionsRetryAttempt = 0
    }

    /// 段评/热评/本章说重试统一排程：所有未齐出口都走这里，
    /// 1/2/3 秒三档真跑三次，attempt 管辖，不再有早退不排重试
    /// 的门控；markers 未知空也排（forceMarkers 强制复核段评）。
    /// 三档用完停快速重试，留回前台/翻页低频兜底。
    func scheduleHotRetry(chapter: Int, markers: [DpMarker],
                                  forceMarkers: Bool = false) {
        guard chapter == index, needsMarkers else { return }
        if markers.isEmpty, markersSettledChapters.contains(chapter),
           !forceMarkers {
            return
        }
        let fingerprint = ReaderCache.markerFingerprint(markers)
        let retryKey = "\(chapter)#\(fingerprint)#\(forceMarkers)"
        if discussionsRetryDoneKey != retryKey {
            discussionsRetryTask?.cancel()
            discussionsRetryTask = nil
            discussionsRetryDoneKey = retryKey
            discussionsRetryAttempt = 0
        }
        guard discussionsRetryAttempt < 3, discussionsRetryTask == nil else { return }
        let delays: [UInt64] = [1, 2, 3]
        let delay = delays[discussionsRetryAttempt]
        discussionsRetryAttempt += 1
        discussionsRetryTask = Task {
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            discussionsRetryTask = nil
            guard !Task.isCancelled, chapter == index else { return }
            // 已交付冻结章不靠后台重试解冻重排；手动重试/
            // 重登会先清冻结标记再排新一轮。
            guard wholeDeliveredChapter != chapter,
                  deliveryState.snapshotSettledChapter != chapter else { return }
            // 1.9.180：在途等待不烧重试档位——补拉还在跑时本档
            // 只顺延重排，attempt 回退一档，三档必须真跑三次差集。
            if discussionsFetchingChapter == chapter
                || paragraphCommentsTask != nil {
                discussionsRetryAttempt = max(0, discussionsRetryAttempt - 1)
                scheduleHotRetry(chapter: chapter, markers: markers,
                                 forceMarkers: forceMarkers)
                return
            }
            if forceMarkers {
                if paragraphCommentsTask == nil {
                    refreshParagraphComments(forceRefresh: true)
                } else {
                    scheduleHotRetry(chapter: chapter, markers: markers,
                                     forceMarkers: true)
                }
                return
            }
            guard currentChapterHotIncomplete() else { return }
            retriggerCurrentChapterHotDiff()
        }
    }

    /// 当前章未齐时重触发差集补拉并合并上屏：markers 未知先回填
    /// 段评（到达后自动差集），markers 已知只补缺段。在途不重复发；
    /// 旧定稿标记与实际覆盖不一致时先清定稿，防早退门控挡补拉。
    func retriggerCurrentChapterHotDiff(resetRetry: Bool = false,
                                                forceMarkers: Bool = false) {
        // 交付冻结：后台补拉只更新缓存/bundle，不改当章；
        // 自动重登（resetRetry）是显式新一轮，允许解冻。
        if !resetRetry, wholeDeliveredChapter == index
            || deliveryState.snapshotSettledChapter == index {
            return
        }
        if resetRetry {
            // 自动重登：快速档位清零 + 开启新一轮快照结算，
            // 登录失效期间的彻底失败结算不挡补齐上屏。
            resetHotRetry()
            wholeDeliveredChapter = -1
            deliveryState.snapshotSettledChapter = -1
        }
        let markers = currentHotMarkers
        if forceMarkers {
            // 重登/复核失败后强制复核段评，到达后自动差集补热评。
            if paragraphCommentsTask == nil {
                refreshParagraphComments(forceRefresh: true)
            } else {
                scheduleHotRetry(chapter: index, markers: markers,
                                 forceMarkers: true)
            }
            return
        }
        guard currentChapterHotIncomplete() else { return }
        if markers.isEmpty {
            if paragraphCommentsTask == nil {
                refreshParagraphComments()
            } else {
                scheduleHotRetry(chapter: index, markers: [])
            }
            return
        }
        if discussionsFetchingChapter == index {
            scheduleHotRetry(chapter: index, markers: markers)
            return
        }
        if !hotCoverageComplete(markers: markers, discussions: discussions) {
            discussionsCompleteChapter = -1
            discussionsFetchedChapter = -1
            if wholeDeliveredChapter == index { wholeDeliveredChapter = -1 }
        }
        fetchChapterComments(markers)
    }

    /// 低频兜底：快速重试用完（或从未排程）且当前章未齐时，
    /// 回前台/翻页节流触发一次差集补拉；失败不再排快速重试
    /// （attempt 已满），下次回前台/翻页再兜底，不连打。
    func maybeHotFallback(minInterval: TimeInterval) {
        guard discussionsRetryTask == nil,
              discussionsFetchingChapter != index,
              paragraphCommentsTask == nil,
              currentChapterHotIncomplete(),
              Date().timeIntervalSince(hotFallbackLastAt) >= minInterval
        else { return }
        hotFallbackLastAt = Date()
        // 交付冻结章不靠翻页兜底解冻重排；未交付/未结算
        // 章才差集补拉。冻结章材料靠预取 lane 更新缓存。
        guard wholeDeliveredChapter != index,
              deliveryState.snapshotSettledChapter != index else { return }
        retriggerCurrentChapterHotDiff()
    }
}
