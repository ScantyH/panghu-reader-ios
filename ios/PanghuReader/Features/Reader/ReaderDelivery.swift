import SwiftUI
import UIKit

// MARK: - 冷章交付
//
// 从 ReaderView 拆出：开章/换章交付、评论组并行预取与等待、
// 在途请求合并。口径（问题1/3/4 修复单）：正文与四组评论
// 并行拉取，整章等待总预算 5 秒（ReaderSettingsDefaults.
// deliveryWaitBudgetSeconds，照孤岛整章三五秒）；预算内组齐
// 一次交付、定型后分页落点；超时或用户点「先看正文」正文
// 先上、未齐组留空显式提示可重试、后台补齐合并（锚点对齐
// 不跳页）；不再无上限等齐、不再整组重拉三轮。正文缓存
// 命中零等待首帧上屏，评论未齐后台补齐。等待期间
// ReaderDeliveryState.phase = .waiting，body 中间占位显示
// 三点 + 目标章名 + 状态 + 「返回书架/先看正文」出口，
// 左上角返回箭头常显 44pt 热区，等待可取消且真停重试。

struct ChapterLoadRequest {
    let target: Int
    let restorePosition: Int?
    let restoring: Bool
    let startAtEnd: Bool
    let ignoringCache: Bool
    var restoreAnchor: ChapterAnchor? = nil
    /// 用户发起时刻：排队抢占时预算从发起起算，不因
    /// pending 等待把总等待拉长到预算之外。
    var requestedAt = Date()
}

/// 在途评论请求等待者的单次续体盒：等待者被取消时立刻以
/// CancellationError 收尾（await Task.value 本身不响应等待者取消），
/// 共享任务的完成与取消竞速，只允许先到的一方 resume。
final class OnceContinuationBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?
    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }
    func resume(with result: Result<T, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// PF-05：进度竞速的防重入守卫——进度任务与 300ms 超时任务竞速 resume
/// continuation，只允许先到的一个成功；两个任务都在 @MainActor 上串行，
/// claim 的检查与置位之间没有挂起点，不会竞态。
final class ProgressRaceGate: @unchecked Sendable {
    private var done = false
    func claim() -> Bool {
        guard !done else { return false }
        done = true
        return true
    }
}

/// 交付状态单一真相：等待相位、整包交付章、交付种子与
/// 快照结算章只在这里表达，不再 wholeDeliveredChapter /
/// 重排预算 / pendingBundleSeed / 快照刷新任务多份暂存。
/// 种子在 applyContent 消费后清空；snapshotSettledChapter
/// 表示该章快照已按「组齐或彻底失败」结算过一次，之后
/// 部分到达只合并 live/落盘，不再反复写快照重排；组真正
/// 齐了或重登/手动重试开启新一轮时才再写一次。
struct ReaderDeliveryState {
    enum Phase: Equatable {
        case idle
        case waiting(chapter: Int, title: String, status: String)
        /// 总预算超时/正文失败的终态占位（问题3/4）：不再
        /// 无限转圈，占位卡给重试/返回书架/上一章出口，
        /// 新请求 beginWaiting 直接覆盖本相位。
        case failed(chapter: Int, title: String, message: String)
        case delivered(chapter: Int, whole: Bool)
    }

    var phase: Phase = .idle
    /// 已整包交付（四组齐或本地文件书）的章号；-1 = 无。
    var wholeChapter = -1
    /// 上屏前拼好的整章 bundle 种子，applyContent 消费。
    var seed: ChapterCommentBundle?
    /// 冷章等齐时一并备好的卡片原图，随种子进快照，
    /// 不让卡图后到再触发一次分页。
    var seedCardImages: [String: UIImage] = [:]
    /// 快照已结算（齐或彻底失败留空）写过一次的章号。
    var snapshotSettledChapter = -1
    /// 正文已到手、正在等评论组的章号；占位卡「先看正文」
    /// 只在此章可用（正文还没到无从先看）。
    var textReadyChapter = -1
    /// 用户点了「先看正文」的章号：等待循环见此立刻交付
    /// 正文，未齐组留空后台补齐。
    var earlyTextChapter = -1
    /// 已提前交付（缓存首帧/预算超时/先看正文）且评论组
    /// 未齐、等后台补齐合并的章号。此章不记冻结结算：
    /// 回填照常跑，组结算时快照只写一次、按锚点对齐不
    /// 跳页；结算后清回 -1。
    var backfillChapter = -1

    var waiting: (chapter: Int, title: String, status: String)? {
        if case .waiting(let chapter, let title, let status) = phase {
            return (chapter, title, status)
        }
        return nil
    }

    var failed: (chapter: Int, title: String, message: String)? {
        if case .failed(let chapter, let title, let message) = phase {
            return (chapter, title, message)
        }
        return nil
    }

    mutating func beginWaiting(chapter: Int, title: String, status: String) {
        phase = .waiting(chapter: chapter, title: title, status: status)
        // 新一轮等待：旧章的「先看正文」请求/正文就绪标记
        // 不带到新章，防误跳过新章等待。
        if textReadyChapter != chapter { textReadyChapter = -1 }
        if earlyTextChapter != chapter { earlyTextChapter = -1 }
    }

    mutating func updateStatus(_ status: String, chapter: Int) {
        guard let current = waiting, current.chapter == chapter else { return }
        phase = .waiting(chapter: chapter, title: current.title, status: status)
    }

    /// 只清对应章的等待/失败相位：已被新请求抢占时不误清新章占位。
    mutating func finishWaiting(chapter: Int) {
        if waiting?.chapter == chapter || failed?.chapter == chapter {
            phase = .idle
        }
    }

    /// 等待转失败终态：清先看正文标记，占位卡出重试出口。
    mutating func failWaiting(chapter: Int, title: String, message: String) {
        phase = .failed(chapter: chapter, title: title, message: message)
        if textReadyChapter == chapter { textReadyChapter = -1 }
        if earlyTextChapter == chapter { earlyTextChapter = -1 }
    }
}

/// 冷章等待占位：中间三点 + 章名 + 状态文案，不空白假死；
/// 顶部不叠三点（回归口径）。loadingStyle=none 时三点隐藏，
/// 章名与状态文案仍在。等待期出口（问题1）：「返回书架」
/// 恒显（取消等待真停重试后退出）；正文已到手时另显
/// 「先看正文」（跳过评论等待、正文先上后台补齐）。排版期
/// 复用时不传回调，不出按钮。
struct ReaderDeliveryPlaceholderView: View {
    let title: String
    let status: String
    let tint: Color
    let textColor: Color
    let secondaryColor: Color
    var loadingSize: Double = 1
    var loadingSpeed: Double = 1
    var loadingStyle: String = "pulse"
    var canShowTextEarly = false
    var onBack: (() -> Void)? = nil
    var onPrevChapter: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onShowTextEarly: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            ThreeDotPulse(tint: tint, size: loadingSize,
                          speed: loadingSpeed, style: loadingStyle)
            if !title.isEmpty {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(textColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            if !status.isEmpty {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(secondaryColor)
                    .multilineTextAlignment(.center)
            }
            // 加载页常驻出口（问题4）：返回书架/上一章恒显，
            // 正文到手另显先看正文，失败终态另显重试本章；
            // 任一时刻可离开，不只能干等。
            if onBack != nil || onPrevChapter != nil || onRetry != nil
                || (canShowTextEarly && onShowTextEarly != nil) {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        if let onBack {
                            Button("返回书架", action: onBack)
                                .buttonStyle(.bordered)
                        }
                        if let onPrevChapter {
                            Button("上一章", action: onPrevChapter)
                                .buttonStyle(.bordered)
                        }
                    }
                    HStack(spacing: 12) {
                        if canShowTextEarly, let onShowTextEarly {
                            Button("先看正文", action: onShowTextEarly)
                                .buttonStyle(.borderedProminent)
                        }
                        if let onRetry {
                            Button("重试本章", action: onRetry)
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .font(.callout)
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(0.08), radius: 18, y: 6)
        .padding(.horizontal, 36)
    }
}

/// 评论组等待结果：全部结算 / 被新换章抢占 / 预算超时 /
/// 用户先看正文。超时与先看正文走正文先上+后台补齐，
/// 抢占才放弃本轮交付。
enum DeliveryWaitOutcome {
    case settled
    case superseded
    case timedOut
    case skipped
}

/// 在途评论请求登记表（单一真相）：任务 + 等待者引用计数。
/// 等待者取消只摘自己，最后一个等待者取消才 cancel 共享
/// 任务；还有别的 lane 在等时请求保活，不误杀当前章。
final class InflightCommentRequest {
    var task: Task<Any, Error>!
    var waiters = 0
}

@MainActor
enum InflightCommentRequests {
    static var table: [String: InflightCommentRequest] = [:]
}

/// 等待结算的完成标记盒（只在 MainActor 上读写）。
@MainActor
final class ReaderAwaitBox<T> {
    var value: T?
    var done = false
}

@MainActor
extension ReaderView {
    /// 网络正文拿不到时的缓存兜底：有缓存就上屏+提示，返回 true；没有缓存
    /// 返回 false，调用方再报错。密钥占位缓存会清掉并返回 false。
    func presentCacheFallback(
        next: Int,
        generation: Int,
        expectedTitle: String,
        targetBookUrl: String,
        targetProviderBookUrl: String,
        startAtEnd: Bool,
        restorePosition: Int?,
        restoring: Bool,
        provider: any ReaderDataProvider,
        noticeMessage: String
    ) async -> Bool {
        guard localFileBook == nil,
              let cached = ReaderCache.loadChapter(bookUrl: book.bookUrl, index: next, convert: convertMode),
              cached.title.isEmpty || cached.title == expectedTitle else { return false }
        guard generation == loadGeneration, targetBookUrl == book.bookUrl else {
            return true
        }
        Diagnostics.shared.record("CACHE", "第 \(next + 1) 章使用本地缓存")
        let cachedText = (provider.kind == .local
            && (cached.text.hasPrefix("@html:") || cached.text.contains("<")))
            ? LocalDpParser.parse(cached.text).text
            : cached.text
        if ReaderKeyPrompt.isPrompt(cachedText) {
            ReaderCache.clearChapter(bookUrl: book.bookUrl, index: next, identity: provider.commentCacheIdentity)
            return false
        }
        // 缓存回退也直接上屏（定位仍按本次 restorePosition 重算，
        // 不能沿用旧 restoreTarget，见 RC-L6）。
        let presented = await presentChapterWithExtras(
            text: cachedText, next: next, generation: generation,
            targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
            startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
            cacheFallback: true, noticeMessage: noticeMessage,
            textFromCache: true
        )
        if presented { loadDpCardImages() }
        return true
    }

    /// 评论材料进 bundle 单一真相唯一入口：只增不减合并
    /// （空不覆盖非空、卡片不消失），权威刷新整份替换；
    /// 驻留 section 同步同一份，不再字典/section/live 各存
    /// 一份互相对照。空 bundle 也建条目，作「已拉过」标记
    /// （作者说防反复请求）。
    func storeCommentBundle(
        _ bundle: ChapterCommentBundle,
        authoritativeMarkers: Bool = false,
        authoritativeDiscussions: Bool = false
    ) {
        let wasComplete = commentBundlesByChapter[bundle.chapter]?
            .discussionsComplete ?? false
        var merged = commentBundlesByChapter[bundle.chapter]
            ?? ChapterCommentBundle(chapter: bundle.chapter)
        if authoritativeMarkers {
            merged.markers = DpMarker.normalized(bundle.markers)
            merged.cards = DpCard.normalized(bundle.cards)
        } else {
            merged.markers = DpMarker.normalized(merged.markers + bundle.markers)
            merged.cards = DpCard.normalized(merged.cards + bundle.cards)
        }
        if authoritativeDiscussions {
            merged.discussions = ParagraphDiscussion.normalized(bundle.discussions)
            merged.discussionsComplete = bundle.discussionsComplete
            merged.failedParagraphs = bundle.failedParagraphs
        } else {
            merged.discussions = ParagraphDiscussion.normalized(
                merged.discussions + bundle.discussions)
            merged.discussionsComplete = merged.discussionsComplete
                || bundle.discussionsComplete
            if merged.failedParagraphs.isEmpty {
                merged.failedParagraphs = bundle.failedParagraphs
            }
        }
        if merged.authorNote == nil { merged.authorNote = bundle.authorNote }
        if merged.authorNoteComments.isEmpty {
            merged.authorNoteComments = bundle.authorNoteComments
        }
        commentBundlesByChapter[bundle.chapter] = merged
        // 材料补齐（热评从未齐到齐）：该章若已预排/退避中，
        // 重新入队清退避，按新材料重排，不停在旧分页。
        if !wasComplete, merged.discussionsComplete {
            ReaderPreLayoutQueue.shared.requeue(
                bookUrl: book.bookUrl, index: bundle.chapter)
        }
        if let sectionIndex = sections.firstIndex(where: {
            $0.chapterIndex == bundle.chapter
        }) {
            if authoritativeMarkers {
                sections[sectionIndex].markers = merged.markers
                sections[sectionIndex].cards = merged.cards
            }
            if authoritativeDiscussions {
                sections[sectionIndex].discussions = merged.discussions
                sections[sectionIndex].discussionsComplete = merged.discussionsComplete
                sections[sectionIndex].failedParagraphs = merged.failedParagraphs
            }
            sections[sectionIndex].applyBundle(merged)
        }
    }

    /// 作者说结果进 bundle 单一真相（空结果也建条目防反复发）。
    /// 优化2：真拉取失败且无作者说内容时登记失败原因，章末/
    /// 讨论页显式显示「作者说加载失败」+重试，不静默消失冒充
    /// 本章没有作者说；拉取成功（哪怕真空）或已有内容时清失败。
    /// 种子合并（authorFetchSettled=false）只在有内容时清失败，
    /// 空种子不许把未恢复的失败抹掉。
    func storeAuthorResult(_ result: ChapterInteractionResult, chapter: Int,
                           authorFetchSettled: Bool = false) {
        if authorFetchSettled { authorSettledChapters.insert(chapter) }
        if let authorError = result.authorError, !result.hasAuthorContent {
            authorFetchErrorsByChapter[chapter] = authorError
        } else if result.hasAuthorContent
                    || (authorFetchSettled && result.authorError == nil) {
            authorFetchErrorsByChapter[chapter] = nil
        }
        storeCommentBundle(ChapterCommentBundle(
            chapter: chapter,
            authorNote: result.authorNote,
            authorNoteComments: result.authorNoteComments?.comments ?? []))
        if authorFetchSettled {
            // 作者说组结算（成功/真空/失败留空）：登记结算章
            // 供交付门判定；成功（含真空）落章包，整包首帧
            // 含作者说。失败不落包，下次开章仍可重试。
            authorSettledChapters.insert(chapter)
            if let provider {
                // 失败/真空也落结算记录（孤岛单项失败留空）：
                // 二次打开认 authorSavedAt 不再反复等；失败卡
                // 本会话仍显式显示+手动重试。包里已有作者说
                // 内容时失败不冲掉内容，只成功才整份更新。
                let pack = ReaderCache.loadChapterPack(
                    bookUrl: book.bookUrl, index: chapter)
                let packHasContent = pack?.authorNote != nil
                    || !(pack?.authorNoteComments ?? []).isEmpty
                if result.authorError == nil || !packHasContent {
                    ReaderCache.saveAuthorNote(
                        bookUrl: book.bookUrl, index: chapter,
                        identity: provider.commentCacheIdentity,
                        note: result.authorNote,
                        comments: result.authorNoteComments?.comments ?? [])
                }
            }
        }
    }

    /// 作者说组是否已结算：关组/无接口/本地文件不占等待；
    /// 本会话拉完结算、或章包里已有结算记录都算齐。
    func authorGroupSettled(chapter: Int) -> Bool {
        guard interactionAuthor, localFileBook == nil,
              let provider, provider.supportsChapterInteraction
        else { return true }
        if authorSettledChapters.contains(chapter) { return true }
        guard let pack = ReaderCache.loadChapterPack(
            bookUrl: book.bookUrl, index: chapter),
              pack.authorSavedAt != nil,
              ReaderCache.sameCommentSource(
                pack.identity, provider.commentCacheIdentity)
        else { return false }
        // 包内作者说认领进 bundle，种子/滚动同读一份。
        if commentBundlesByChapter[chapter]?.authorNote == nil,
           (commentBundlesByChapter[chapter]?.authorNoteComments ?? []).isEmpty {
            storeCommentBundle(ChapterCommentBundle(
                chapter: chapter,
                authorNote: pack.authorNote?.authorNote,
                authorNoteComments: pack.authorNoteComments ?? []))
        }
        authorSettledChapters.insert(chapter)
        return true
    }

    /// 优化2 作者说失败重试：只重拉作者说组，不动正文/段评/
    /// 热评/本章说；成功（含真空）清失败卡，仍失败保留提示可再点。
    func retryAuthorNote(chapter: Int) {
        guard interactionAuthor, let provider,
              provider.supportsChapterInteraction, localFileBook == nil,
              !authorRetryingChapters.contains(chapter) else { return }
        authorRetryingChapters.insert(chapter)
        let bookUrl = book.bookUrl
        let identity = provider.commentCacheIdentity
        Task {
            let result = await provider.chapterInteraction(
                index: chapter, priority: .current)
            authorRetryingChapters.remove(chapter)
            guard book.bookUrl == bookUrl,
                  ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity) else { return }
            storeAuthorResult(result, chapter: chapter,
                              authorFetchSettled: true)
            if chapter == index {
                // 用户点失败卡重试 = 显式新一轮交付，解冻一次。
                wholeDeliveredChapter = -1
                deliveryState.snapshotSettledChapter = -1
                scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
            }
        }
    }

    /// 等待竞速结果：结算 / 被新换章抢占 / 预算超时 /
    /// 用户点「先看正文」。超时与先看正文不是失败：调用方
    /// 正文先上、未齐组留空后台补齐。
    enum DeliveryAwaitOutcome<T> {
        case value(T)
        case superseded
        case timedOut
        case skipped
    }

    /// 等待结算竞速：代次变（新换章/返回书架取消）立刻
    /// 真取消 operation 任务再收尾——在途合并的等待者
    /// 取消链随之生效，最后一个等待者离开真停共享请求，
    /// 不再留孤儿任务跑满网络超时（问题1 等待可取消）。
    /// deadline 到期/用户先看正文只停等待、不取消
    /// operation：评论材料继续后台补齐落盘。
    func awaitDelivery<T>(
        generation: Int,
        deadline: Date? = nil,
        skipChapter: Int? = nil,
        cancelOnTimeout: Bool = false,
        operation: @escaping () async -> T
    ) async -> DeliveryAwaitOutcome<T> {
        let box = ReaderAwaitBox<T>()
        let task = Task {
            box.value = await operation()
            box.done = true
        }
        while !box.done {
            if generation != loadGeneration {
                task.cancel()
                return .superseded
            }
            if let skipChapter,
               deliveryState.earlyTextChapter == skipChapter {
                return .skipped
            }
            if let deadline, Date() >= deadline {
                // 正文等待超时真取消在途请求（问题3）：底层
                // 15 秒×3 次幂等重试不再叠加成分钟级等待，
                // 取消链随等待者引用计数真停共享请求。
                // 评论等待不传此标记，超时只停等待、后台补齐。
                if cancelOnTimeout { task.cancel() }
                return .timedOut
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard generation == loadGeneration, let value = box.value else {
            return .superseded
        }
        return .value(value)
    }

    /// 无缝邻章装配的预算等待（问题3）：deadline 到点只
    /// 触发一次 onTimeout（正文先上/失败留空），operation
    /// 继续后台跑完补齐材料，不整轮重拉；cancelOnTimeout
    /// 时到点真取消并返回 nil（正文未到手转失败占位）。
    /// 外层任务取消（退出/换书/窗口淘汰）真取消 operation
    /// 并返回 nil，不留孤儿请求。
    func awaitWithBudget<T>(
        deadline: Date,
        cancelOnTimeout: Bool = false,
        onTimeout: (() -> Void)? = nil,
        operation: @escaping () async -> T
    ) async -> T? {
        let box = ReaderAwaitBox<T>()
        let task = Task {
            box.value = await operation()
            box.done = true
        }
        var notified = false
        while !box.done {
            if Task.isCancelled {
                task.cancel()
                return nil
            }
            if Date() >= deadline {
                if cancelOnTimeout {
                    task.cancel()
                    return nil
                }
                if !notified {
                    notified = true
                    onTimeout?()
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return box.value
    }

    /// 占位卡「先看正文」：正文已到手才生效，等待循环
    /// 见 earlyTextChapter 立刻交付正文。
    func requestEarlyText() {
        guard let waiting = deliveryState.waiting,
              deliveryState.textReadyChapter == waiting.chapter
        else { return }
        deliveryState.earlyTextChapter = waiting.chapter
    }

    /// 占位卡「返回书架」/等待期返回箭头：取消本轮等待
    /// 且真停重试——代次+1 使在途等待竞速取消 operation，
    /// 预取/重试任务同步取消，pending 不再拉起；退出
    /// 本身由调用方走 readerOnClose/dismiss。
    func cancelDeliveryWaiting() {
        loadGeneration += 1
        pendingChapter = nil
        if let waiting = deliveryState.waiting {
            deliveryState.finishWaiting(chapter: waiting.chapter)
        }
        if let failed = deliveryState.failed {
            deliveryState.finishWaiting(chapter: failed.chapter)
        }
        deliveryState.textReadyChapter = -1
        deliveryState.earlyTextChapter = -1
        loading = false
        loadingTarget = nil
        dpFetchTask?.cancel()
        hotPrefetchTask?.cancel()
        chapterInteractionTask?.cancel()
        discussionsRetryTask?.cancel()
        discussionsRetryTask = nil
        dpRefreshTask?.cancel()
        discussionsTask?.cancel()
        paragraphCommentsTask?.cancel()
        dpCardImagesTask?.cancel()
    }

    /// 预算内直拉一轮（只在没有预取任务在跑时用，如本地
    /// 书源 markers 依赖正文）：markers 未知直拉段评组，
    /// markers 已知直拉热评/本章说差集，作者说未结算直拉
    /// 作者说组；三路串行、每路认同一 deadline 与先看
    /// 正文，失败留空。只做一轮，不再整组重拉三轮
    /// （问题1）；完整性由调用方复判，未齐后台补齐。
    func fetchCommentGroupsOnce(
        chapter: Int, generation: Int, deadline: Date,
        provider: any ReaderDataProvider
    ) async -> DeliveryWaitOutcome {
        let identity = provider.commentCacheIdentity
        var markers = DpMarker.normalized(
            (ReaderCache.loadDP(bookUrl: book.bookUrl, index: chapter,
                                identity: identity)?.markers ?? [])
                + (sections.first {
                    $0.chapterIndex == chapter && $0.state == .ready
                }?.markers ?? [])
                + (commentBundlesByChapter[chapter]?.markers ?? []))
        if markers.isEmpty, !markersSettledChapters.contains(chapter) {
            switch await awaitDelivery(
                generation: generation, deadline: deadline,
                skipChapter: chapter,
                operation: {
                    await fetchParagraphCommentsDirect(
                        index: chapter, provider: provider)
                }) {
            case .superseded: return .superseded
            case .timedOut: return .timedOut
            case .skipped: return .skipped
            case .value(let wrapped):
                if let result = wrapped {
                    noteMarkersResult(chapter: chapter, markers: result.markers)
                    markers = DpMarker.normalized(result.markers)
                    storeCommentBundle(ChapterCommentBundle(
                        chapter: chapter, markers: markers,
                        cards: DpCard.normalized(result.cards)))
                    if result.cacheSavedAt == nil {
                        // 真空也权威落盘结算（dpComplete=true 空
                        // markers），二次打开不等待重试。
                        ReaderCache.saveDPAuthoritative(
                            bookUrl: book.bookUrl, index: chapter,
                            markers: markers,
                            cards: DpCard.normalized(result.cards),
                            identity: identity)
                    }
                }
            }
        }
        if needsDiscussions, !markers.isEmpty {
            switch await awaitDelivery(
                generation: generation, deadline: deadline,
                skipChapter: chapter,
                operation: {
                    await fetchHotDirect(
                        markers: markers, chapter: chapter,
                        provider: provider, bookUrl: book.bookUrl,
                        priority: .current)
                }) {
            case .superseded: return .superseded
            case .timedOut: return .timedOut
            case .skipped: return .skipped
            case .value: break
            }
        }
        // 作者说组已结算但带失败（问题7：冷章 markers 未知
        // 时先结算失败、正文到手后 markers 已知）也要差集
        // 重拉一次，不停在失败留空等手动重试。
        if !authorGroupSettled(chapter: chapter)
            || authorFetchErrorsByChapter[chapter] != nil {
            switch await awaitDelivery(
                generation: generation, deadline: deadline,
                skipChapter: chapter,
                operation: {
                    await provider.chapterInteraction(
                        index: chapter, priority: .current)
                }) {
            case .superseded: return .superseded
            case .timedOut: return .timedOut
            case .skipped: return .skipped
            case .value(let result):
                storeAuthorResult(result, chapter: chapter,
                                  authorFetchSettled: true)
            }
        }
        return generation == loadGeneration ? .settled : .superseded
    }

    /// 从 bundle 单一真相读作者说结果；条目存在但作者说为空
    /// （已拉过、无数据）返回 nil，显示/种子按无作者说处理。
    func storedAuthorResult(chapter: Int) -> ChapterInteractionResult? {
        guard let bundle = commentBundlesByChapter[chapter],
              bundle.authorNote != nil || !bundle.authorNoteComments.isEmpty
        else { return nil }
        return ChapterInteractionResult(
            authorNote: bundle.authorNote,
            authorNoteComments: bundle.authorNoteComments.isEmpty
                ? nil
                : ChapterCommentsPage(comments: bundle.authorNoteComments))
    }

    /// 整章交付（问题1/3/4）：正文+段评+热评+本章说+
    /// 作者说并行拉取，等待总预算 deadline（loadChapter
    /// 发起时起算 5 秒）内组齐才一次交付、定型后分页
    /// 落点；盘上整包齐首帧直上；正文缓存命中首帧上屏
    /// 不等评论（问题3）；预算超时/先看正文正文先上、
    /// 未齐组留空显式提示、后台补齐合并锚点对齐不跳页
    /// （问题1/4）；组已结算但失败留空则冻结交付、失败
    /// 卡手动重试。不再无上限等齐、不再整组重拉三轮。
    func presentChapterWithExtras(
        text: String,
        next: Int,
        generation: Int,
        targetBookUrl: String,
        targetProviderBookUrl: String,
        startAtEnd: Bool,
        restorePosition: Int?,
        restoring: Bool,
        cacheFallback: Bool,
        noticeMessage: String? = nil,
        textFromCache: Bool = false,
        restoreAnchor: ChapterAnchor? = nil,
        deadline: Date? = nil
    ) async -> Bool {
        guard let provider else { return false }
        guard generation == loadGeneration,
              targetBookUrl == book.bookUrl,
              provider.book.bookUrl == targetProviderBookUrl else {
            return false
        }
        let identity = provider.commentCacheIdentity
        // 作者说组就绪认结算登记/章包，不再靠 bundle 条目
        // 存在误判（段评组建条目也会让它非 nil）。
        let authorReady = authorGroupSettled(chapter: next)
        let unsupported = provider.commentCapabilityState == .unsupported
        let cacheComplete = localFileBook != nil || unsupported
            || (deliveryCompleteness(chapter: next).all && authorReady)
        var waitedGroups = false
        // 提前交付（缓存首帧/预算超时/先看正文）且组未齐：
        // 不记冻结结算，后台补齐合并（backfillChapter）。
        var deliveredEarly = false
        var earlyReason = "组未齐"
        // 问题7：空作者说毒包/标记复核后发现有标记时，
        // applyContent 后重拉作者说组一次。
        var authorRevalidateAfterApply = false
        let waitDeadline = deadline
            ?? Date().addingTimeInterval(
                ReaderSettingsDefaults.deliveryWaitBudgetSeconds)
        if !cacheComplete, needsMarkers || !authorReady {
            if textFromCache {
                // 问题3：正文缓存命中首帧上屏，评论种子同帧
                // 上、未齐组后台补齐合并，不等评论组。
                deliveredEarly = true
                earlyReason = "缓存首帧"
            } else {
                waitedGroups = true
                deliveryState.textReadyChapter = next
                deliveryState.updateStatus(
                    "正在加载段评、神评与本章说…", chapter: next)
                // 问题7：两模式评论都本地直连、markers 来自
                // 正文 raw 解析。段评组未知时自拉正文走 markers
                // lane 与正文并行确证，不再正文到手后重发一组
                // （重发会取消在途热评/作者说组）；组结算未齐
                // 由下面 fetchCommentGroupsOnce 直拉差集一轮。
                var outcome = await waitForChapterInteractionGroups(
                    chapter: next, generation: generation,
                    deadline: waitDeadline)
                if outcome == .superseded { return false }
                // 组已结算但未齐（单项失败/本地书源无预取）：
                // 预算内直拉差集一轮，不整组重拉三轮。任务
                // 句柄完成不置 nil，不能拿句柄判在跑。
                if outcome == .settled,
                   (needsMarkers
                        && !deliveryCompleteness(chapter: next).all)
                    || !authorGroupSettled(chapter: next)
                    || authorFetchErrorsByChapter[next] != nil {
                    outcome = await fetchCommentGroupsOnce(
                        chapter: next, generation: generation,
                        deadline: waitDeadline, provider: provider)
                    if outcome == .superseded { return false }
                }
                if outcome == .timedOut || outcome == .skipped {
                    deliveredEarly = true
                    earlyReason = outcome == .timedOut
                        ? "预算超时" : "先看正文"
                }
                guard generation == loadGeneration,
                      targetBookUrl == book.bookUrl,
                      provider.book.bookUrl == targetProviderBookUrl else {
                    return false
                }
            }
        }
        // 上屏前拼整章 bundle 种子：盘上缓存、驻留 section、
        // bundle 单一真相三路只增不减并集，四组材料一次交给
        // applyContent，快照+live 同帧就位，分页只算一次。
        var seed = ChapterCommentBundle(chapter: next)
        if let cachedDP = ReaderCache.loadDP(
            bookUrl: book.bookUrl, index: next, identity: identity) {
            seed.markers = DpMarker.normalized(cachedDP.markers)
            // 关气泡：cards 不进种子/排版/下载，markers 只作
            // 热评/本章说最小入参（markersOnlyForHotOrChapter）。
            seed.cards = interactionMarkers ? DpCard.normalized(cachedDP.cards) : []
        }
        if let resident = sections.first(where: {
            $0.chapterIndex == next && $0.state == .ready
        }) {
            seed.merge(resident.bundle)
        }
        if let bundle = commentBundlesByChapter[next] {
            seed.merge(bundle)
        }
        if let fresh = ReaderCache.loadDiscussions(
            bookUrl: book.bookUrl, index: next, identity: identity) {
            seed.merge(ChapterCommentBundle(
                chapter: next, discussions: fresh.discussions,
                discussionsComplete: fresh.complete,
                failedParagraphs: fresh.failedParagraphs))
        }
        if waitedGroups, !deliveredEarly,
           let task = dpFetchTask, dpFetchChapter == next,
           case .value(let wrapped) = await awaitDelivery(
               generation: generation, deadline: waitDeadline,
               skipChapter: next,
               operation: { (try? await task.value) ?? nil }),
           let result = wrapped {
            // 已等结算，这里只是认领段评组结果进种子；认领
            // 同样认 waitDeadline 上限（问题3），提前交付/
            // 超时不无上限等它，结果由预取完成链后台补进。
            noteMarkersResult(chapter: next, markers: result.markers)
            seed.merge(ChapterCommentBundle(
                chapter: next,
                markers: DpMarker.normalized(result.markers),
                cards: DpCard.normalized(result.cards)))
        }
        if interactionAuthor {
            let authorResult = storedAuthorResult(chapter: next)
            seed.authorNote = authorResult?.authorNote
            seed.authorNoteComments = authorResult?.authorNoteComments?.comments ?? []
        } else {
            seed.authorNote = nil
            seed.authorNoteComments = []
        }
        // 问题7 存量毒包复核：空 DP 结算（dpComplete=true、
        // markers 空）且结算时间早于 raw 保存时间（或无
        // raw）= 正文解析前假空落盘，不认真空，开章复核
        // 一次。复核确证真空则刷新结算时间，之后不再复核；
        // 复核出标记则种子带标记交付、热评差集与作者说
        // 重拉随后补齐；复核失败/超时不冻结、失败明示。
        let chapterPack = ReaderCache.loadChapterPack(
            bookUrl: book.bookUrl, index: next)
        let rawSavedAt = ReaderCache.rawChapterSavedAt(
            bookUrl: book.bookUrl, index: next, identity: identity)
        let emptyDpSuspect = needsMarkers && localFileBook == nil
            && !unsupported && seed.markers.isEmpty
            && seed.discussions.isEmpty
            && chapterPack?.dpComplete == true
            && (chapterPack?.markers ?? []).isEmpty
            && (rawSavedAt == nil
                || (chapterPack?.dpSavedAt ?? 0) < (rawSavedAt ?? 0))
        if emptyDpSuspect {
            markersSettledChapters.remove(next)
            Diagnostics.shared.record("LOAD",
                "第\(next + 1)章空段评结算疑似毒包（结算早于 raw/无 raw），开章复核一次")
            // 缓存首帧只给复核 1.5 秒（raw 解析通常远快于
            // 此），超时正文先上、回填链合并复核结果，不拖
            // 问题3 的缓存秒开。
            let suspectDeadline = textFromCache
                ? min(waitDeadline, Date().addingTimeInterval(1.5))
                : waitDeadline
            switch await awaitDelivery(
                generation: generation, deadline: suspectDeadline,
                skipChapter: next,
                operation: {
                    await fetchParagraphCommentsDirect(
                        index: next, provider: provider)
                }) {
            case .superseded:
                return false
            case .timedOut, .skipped:
                deliveredEarly = true
                earlyReason = "评论复核未齐"
                discussionsFetchFailedChapter = next
            case .value(let wrapped):
                if let result = wrapped {
                    noteMarkersResult(
                        chapter: next, markers: result.markers)
                    seed.merge(ChapterCommentBundle(
                        chapter: next,
                        markers: DpMarker.normalized(result.markers),
                        cards: DpCard.normalized(result.cards)))
                    if result.cacheSavedAt == nil {
                        ReaderCache.saveDPAuthoritative(
                            bookUrl: book.bookUrl, index: next,
                            markers: DpMarker.normalized(result.markers),
                            cards: DpCard.normalized(result.cards),
                            identity: identity)
                    }
                } else {
                    deliveredEarly = true
                    earlyReason = "评论复核未齐"
                    discussionsFetchFailedChapter = next
                }
            }
            guard generation == loadGeneration,
                  targetBookUrl == book.bookUrl,
                  provider.book.bookUrl == targetProviderBookUrl else {
                return false
            }
        }
        // 空作者说结算同样疑似毒包（结算早于 raw/无 raw）
        // 且本章确有标记：applyContent 后重拉作者说一次，
        // 不认空结算整章无作者说。
        if interactionAuthor, localFileBook == nil,
           !seed.markers.isEmpty, seed.authorNote == nil,
           seed.authorNoteComments.isEmpty,
           let authorSavedAt = chapterPack?.authorSavedAt,
           emptyDpSuspect
            || (rawSavedAt != nil && authorSavedAt < (rawSavedAt ?? 0)) {
            authorRevalidateAfterApply = true
            authorSettledChapters.remove(next)
        }
        if !interactionMarkers { seed.cards = [] }
        storeCommentBundle(seed)
        deliveryState.seed = seed
        deliveryState.seedCardImages = [:]
        // 卡片图只在预算内等：组齐交付时图卡原图随种子进
        // 快照、首帧分页即带图卡；预算已耗尽/提前交付不
        // 等图，后台 loadDpCardImages 补、同高替换不重排。
        if waitedGroups, !deliveredEarly, interactionMarkers,
           !seed.cards.isEmpty, Date() < waitDeadline {
            deliveryState.updateStatus("正在准备卡片图…", chapter: next)
            switch await awaitDelivery(
                generation: generation, deadline: waitDeadline,
                skipChapter: next,
                operation: {
                    await fetchCardImages(cards: seed.cards, provider: provider)
                }) {
            case .superseded:
                return false
            case .timedOut, .skipped:
                deliveredEarly = true
                earlyReason = "卡片图未齐"
            case .value(let fetched):
                deliveryState.seedCardImages = fetched.images
                for namespace in fetched.failed {
                    failedDpCardImages.insert("\(next)#\(namespace)")
                    failedDpCardNamespaces.insert(namespace)
                }
            }
        }
        // 定稿判定走完整性一处：组齐整包冻结、绝不二次
        // 重排；未齐一律记 backfillChapter 不冻结，后台
        // 补齐结算时快照只写一次、锚点对齐不跳页，补齐
        // 重试耗尽才由快照结算冻结、失败卡手动重试。
        let bundleCompleteness = seed.completeness(
            bubbleOn: interactionMarkers, hotOn: interactionHot,
            chapterOn: interactionChapter, authorOn: interactionAuthor,
            markersSettled: markersSettledChapters.contains(next),
            authorSettled: authorGroupSettled(chapter: next))
        // 问题7：冻结只冻真齐。不支持且无任何材料才按不
        // 支持冻结（无卡口径）；静态误判不支持但种子有
        // 材料时认完整性，未齐不冻结、后台补齐合并上屏，
        // 不许后到材料被冻结丢弃整章无评论。
        let whole = localFileBook != nil || bundleCompleteness.all
            || (unsupported && seed.markers.isEmpty
                && seed.discussions.isEmpty)
        wholeDeliveredChapter = whole ? next : -1
        if whole {
            deliveryState.snapshotSettledChapter = -1
            deliveryState.backfillChapter = -1
        } else {
            // 未齐不冻结（无论超时/先看正文/缓存首帧/组
            // 结算失败）：后台补齐合并，补齐链快速重试
            // 耗尽后由快照结算冻结，失败卡可手动重试。
            deliveryState.snapshotSettledChapter = -1
            deliveryState.backfillChapter = next
            if earlyReason != "缓存首帧" {
                if needsMarkers,
                   !bundleCompleteness.bubble
                    || !bundleCompleteness.hot
                    || !bundleCompleteness.chapter {
                    discussionsFetchFailedChapter = next
                }
                if noticeMessage == nil {
                    notice = earlyReason == "卡片图未齐"
                        ? "卡片图加载未完成，已先显示正文，后台补齐中"
                        : "评论加载未完成，已先显示正文，后台补齐中，可在章末重试"
                }
            }
        }
        deliveryState.textReadyChapter = -1
        deliveryState.earlyTextChapter = -1
        deliveryState.phase = .delivered(chapter: next, whole: whole)
        Diagnostics.shared.record("LOAD",
            "第\(next + 1)章交付 来源=\(textFromCache ? "缓存首帧" : (deliveredEarly ? "提前交付(\(earlyReason))" : (waitedGroups ? (whole ? "预算内等齐" : "组结算失败留空") : "材料已齐"))) settled=\(bundleCompleteness.all) 气泡=\(seed.markers.count)/\(bundleCompleteness.bubble) 热评=\(seed.discussions.count)/\(bundleCompleteness.hot) 本章说Top3=\(seed.top3Items.count)/\(bundleCompleteness.chapter) 作者说=\(seed.authorNoteComments.count)/\(bundleCompleteness.author) 完整=\(bundleCompleteness.all) markers最小化=\(markersOnlyForHotOrChapter)")
        index = next
        // 交付同帧结算标题（问题2）：index 已切新章、正文
        // 同帧上屏，标题此刻才切，不再等待期先切、也不
        // 因边界翻页把新标题压到落点回调才切。
        settleDisplayedTitle()
        showingCache = cacheFallback
        titleScrolledOut = false
        // 1.9.129：换章复位大标题首帧门控——chapterPage 还是旧章页码，
        // 首帧不按它判断，等本章 syncCurlPage / onPageChanged 刷新后再定。
        titlePageSynced = false
        applyContent(text)
        if authorRevalidateAfterApply {
            retryAuthorNote(chapter: next)
        }
        // 种子已同帧进快照+live；applyContent 回填只补未齐组
        // 差集（整包章零回填），不负责首帧可见。
        loadedBookUrl = book.bookUrl
        loadedIndex = next
        // 二期：无缝滚动以本章为中心重建驻留窗口（目录跳章/底栏换章
        // 都走这里）；关开关时清窗口回退旧换章行为。
        resetSeamlessSections()
        // 正文已上屏就关 loading，落点立刻结算；排版后台准备，
        // 不 await 分页拖住交付（缓存章空白三点的一段来源）。
        loading = false
        let offset = startAtEnd ? Int.max / 4 : (restorePosition ?? (restoring ? book.durChapterPos : 0))
        // 恢复锚点一致性校验（问题1 根除）：position 是
        // 跨端权威进度，锚点只是本机找页增强。章首进度
        // （offset<=0）恒落第一页，绝不认残留锚点；锚点
        // 段与 position 派生段差超过 1 段（章末哨兵段=
        // 段数、派生=末段，差 1 合法）即错源旧锚点，
        // 丢弃按 position 派生，不落章末/错页。
        var validatedRestoreAnchor: ChapterAnchor? = nil
        if !startAtEnd, offset > 0, let restoreAnchor,
           restoreAnchor.chapter == next {
            let derivedParagraph = paragraphAnchor(for: offset).paragraph
            if abs(restoreAnchor.paragraph - derivedParagraph) <= 1 {
                validatedRestoreAnchor = restoreAnchor
            } else {
                Diagnostics.shared.record(
                    "RESTORE",
                    "丢弃错源锚点 章=\(next) pos=\(offset) 锚点段=\(restoreAnchor.paragraph) 派生段=\(derivedParagraph) 页=\(restoreAnchor.page)/\(restoreAnchor.pageCount)")
            }
        }
        topParagraph = startAtEnd
            ? max(0, paragraphs.count - 1)
            : paragraphIndex(for: offset)
        visibleChapterIndex = next
        if turnMode != "scroll" {
            // 下标单源：新章锚点清掉，落点只认 landingIntent
            // 一轨（第一页/本章说末页/续读锚点），定型分页
            // 后一次性消费；回填重排按页首锚点对齐不跳页。
            curlAnchorChapter = -1
            curlAnchorPageCount = 0
            // 落末页口径：startAtEnd 用 -1 哨兵（分页器认最后一页，
            // 本章说页），不再无条件写 0 被 rebuild 落到第一页并
            // 清掉章末意图；下一章/新章落第一页写 0。
            curlPageIndex = startAtEnd ? -1 : 0
            if startAtEnd { chapterPage = max(1, chapterPageCount) }
        }
        // 落点意图立账（唯一落点轨）：往回落本章说末页、
        // 向前/新章落第一页、续读落锚点页（含段内偏移）。
        // 交付前只占位不结算落点；定型分页后 syncCurlPage
        // 落点并一次性消费，用户手动翻页也清除。
        if startAtEnd {
            landingIntent = ReaderLandingIntent(chapter: next, kind: .last)
        } else if offset > 0 {
            // 四级锚点优先：存的段+段内偏移+页直接找页，
            // 评论卡入流改变分页也不漂；无锚点（旧进度）
            // 按 position 派生段锚点迁移，口径一致。
            let anchor: ChapterAnchor
            if let validatedRestoreAnchor {
                anchor = validatedRestoreAnchor
            } else {
                let derived = paragraphAnchor(for: offset)
                anchor = ChapterAnchor(
                    chapter: next, paragraph: derived.paragraph,
                    charOffset: derived.charOffset)
            }
            landingIntent = ReaderLandingIntent(
                chapter: next, kind: .anchor(anchor))
        } else {
            landingIntent = ReaderLandingIntent(chapter: next, kind: .first)
        }
        if startAtEnd {
            if turnMode == "scroll" {
                // 1.9.133 13b：回翻落上一章最后一页；有 Top-3 时落本章说
                // 锚点，否则落末段。开章瞬间评论尚未回填，这里通常走末段，
                // 评论后到由 fetchChapterComments 补滚一次。
                restoreTarget = (interactionChapter && !sortedMarkers.isEmpty && !discussions.isEmpty)
                    ? paragraphs.count // 哨兵：onChange 见 >= count 即 scrollTo("chapter-end")
                    : max(0, paragraphs.count - 1)
                endArrivalAt = Date()
            } else {
                restoreTarget = nil
            }
        } else if offset > 0 {
            // 四级锚点恢复：滚动带段内偏移复用旋转锚点机制
            // 一次定位，长段不偏到段首；分页落点只认
            // landingIntent 锚点，不再双写 restoreTarget
            // （意图消费后残留目标会把人拽回去）。
            let anchor: ChapterAnchor
            if let validatedRestoreAnchor {
                anchor = validatedRestoreAnchor
            } else {
                let derived = paragraphAnchor(for: offset)
                anchor = ChapterAnchor(
                    chapter: next, paragraph: derived.paragraph,
                    charOffset: derived.charOffset)
            }
            if turnMode == "scroll" {
                if anchor.paragraph > 0, anchor.charOffset > 0 {
                    rotationAnchorParagraph = anchor.paragraph
                    rotationAnchorUTF16Offset = anchor.charOffset
                    rotationAnchorArmedAt = Date()
                    pendingRestoreTarget = anchor.paragraph
                    pendingRestoreTargetArmedAt = Date()
                }
                restoreTarget = anchor.paragraph > 0 ? anchor.paragraph : -1
            } else {
                restoreTarget = nil
            }
        } else {
            // 新章节必须回到顶部（连章节标题一起），否则会停在上一章的滚动位置
            restoreTarget = turnMode == "scroll" ? -1 : nil
            if !cacheFallback { saveProgress(force: true) }
        }
        // bump reflow 触发分页器按 landingIntent 落点；
        // 排版后台准备，算完再 bump 换真页同意图落点。
        curlReflowRevision += 1
        scheduleCurlLayoutPrepare()
        if let noticeMessage { notice = noticeMessage }
        // 邻章整包备齐：滚动模式立即备；分页模式等当前章
        // 首帧排版就绪（prepareCurrentChapterLayout 尾部
        // startPreload），不与首帧抢 CPU。
        if turnMode == "scroll" {
            startPreload(after: next)
        }
        return true
    }

    /// 开章/换章交付入口：等待总预算 5 秒从用户发起起算
    /// （正文与四组评论并行）。缓存正文命中零等待首帧
    /// 上屏；冷章预算内组齐一次交付，超时正文先上后台
    /// 补齐（见 presentChapterWithExtras）。等待期占位
    /// 显示目标章名+状态+出口，顶部标题停旧章同源；
    /// 新请求抢占旧等待并真取消旧组任务，defer 接上
    /// 最新请求。
    func loadChapter(_ target: Int, restorePosition: Int? = nil, restoring: Bool = false, startAtEnd: Bool = false, ignoringCache: Bool = false, restoreAnchor: ChapterAnchor? = nil, requestedAt: Date = Date()) async {
        guard let provider, !chapters.isEmpty else { return }
        guard !loadingChapter else {
            loadGeneration += 1
            let pendingTarget = lowestPaced(target, chapters.count)
            deliveryState.beginWaiting(
                chapter: pendingTarget,
                title: chapters.indices.contains(pendingTarget)
                    ? chapters[pendingTarget].title : "",
                status: "正在切换章节…")
            // 抢占真停：旧章组任务/重试立刻取消，不等旧
            // loadChapter 在轮询点退出才停（问题1）。
            dpFetchTask?.cancel()
            hotPrefetchTask?.cancel()
            chapterInteractionTask?.cancel()
            discussionsRetryTask?.cancel()
            discussionsRetryTask = nil
            // 问题2 同源同切：旧正文还在屏上，顶部标题钉
            // 旧章，目标章名只在占位卡明示；无旧正文（进
            // 书首开）才显目标章。交付同帧再切新标题。
            displayedChapterTitle = paragraphs.isEmpty
                && chapters.indices.contains(pendingTarget)
                ? chapters[pendingTarget].title : chapterTitle
            loading = true
            loadingTarget = pendingTarget
            pendingChapter = ChapterLoadRequest(
                target: target,
                restorePosition: restorePosition,
                restoring: restoring,
                startAtEnd: startAtEnd,
                ignoringCache: ignoringCache,
                restoreAnchor: restoreAnchor,
                requestedAt: requestedAt
            )
            return
        }
        loadingChapter = true
        loadGeneration += 1
        let generation = loadGeneration
        // PF-27：切章时取消旧章的段评刷新/卡片图后台任务，避免旧任务继续
        // 占带宽与主线程；段评预取任务由下面的 startDpPrefetch 接管取消+重建。
        // 1.9.91：延迟重试任务也随切章取消（新章的重试由 applyContent 重置后重排）。
        dpRefreshTask?.cancel()
        dpCardImagesTask?.cancel()
        // 1.9.95：热评 30 秒重试任务也随切章取消（新章的重试由 applyContent 重置后重排）。
        discussionsRetryTask?.cancel()
        discussionsRetryTask = nil
        // 1.9.135：换章让路——正在跑的排版预热作废（prewarmPreparedChapter
        // 取图回来后见代次变了就不上屏），不让预热分页抢换章的主线程。
        prewarmGeneration += 1
        let targetBookUrl = book.bookUrl
        let targetProviderBookUrl = provider.book.bookUrl
        defer {
            loadingChapter = false
            if let pending = pendingChapter {
                pendingChapter = nil
                Task {
                    await loadChapter(
                        pending.target,
                        restorePosition: pending.restorePosition,
                        restoring: pending.restoring,
                        startAtEnd: pending.startAtEnd,
                        ignoringCache: pending.ignoringCache,
                        restoreAnchor: pending.restoreAnchor,
                        requestedAt: pending.requestedAt
                    )
                }
            }
        }
        let next = lowestPaced(target, chapters.count)
        // 预加载可取消：目标章不在预加载窗口时取消旧管线，
        // 不让它与当前章整组交付抢名额；材料已落盘不丢，
        // 上屏后 startPreload 按新窗口重启。
        if preloadTask != nil, !preloadTargets.contains(next) {
            cancelPreloadPipeline()
        }
        if next != index {
            tts.stop()
            // PF-40：切章后允许新章再次触发章末前预取。
            nextChapterPrefetchChapter = -1
        }
        if !restoring, next != index { pendingChapters += 1 }
        loading = true
        loadingTarget = next
        // 整章等待总预算从发起起算：正文与评论并行跑，
        // 预算到期正文先上（正文未到则到手即交付）。
        let deadline = requestedAt.addingTimeInterval(
            ReaderSettingsDefaults.deliveryWaitBudgetSeconds)
        // 等待占位先行：缓存命中同帧交付不渲染占位帧；
        // 冷章等待期中间三点+目标章名+状态+出口明确；
        // 顶部标题/页码停旧章与旧正文同源（问题2），
        // 无旧正文（进书首开）才显目标章，交付同帧切。
        deliveryState.beginWaiting(
            chapter: next,
            title: chapters.indices.contains(next) ? chapters[next].title : "",
            status: "正在加载正文与评论…")
        displayedChapterTitle = paragraphs.isEmpty
            && chapters.indices.contains(next)
            ? chapters[next].title : chapterTitle
        // PF-03：段评请求与正文并行发出（仅服务端书源；本地书源的段评
        // 是本地解析、依赖缓存正文，不并行）。
        // 1.9.94：预取必须在第一个缓存正文检查之前启动——旧位置在第一个
        // 缓存分支之后，走 presentChapterWithExtras 快路的有缓存章根本没
        // 预取，段评只能等上屏后现拉，气泡比正文晚约 2 秒（1.9.93 录屏）。
        startDpPrefetch(for: next)
        // 四组同发：段评数（上）∥ 热评批量 ∥ 本章说/作者说预留组，
        // 与正文拉取并行；热评入参先用盘上 markers，没有则等段评数
        // 到达后立刻批量（仍在正文上屏前/同时跑），失败留空。
        startChapterInteractionPrefetch(for: next)
        let expectedTitle = chapters.indices.contains(next) ? chapters[next].title : ""
        // 1.9.90 秒开只认正文：盘上有正文就直接上屏，不等段评/热评/卡片图；
        // 评论由回填与静默刷新随后接进来并动画展开。
        // 没缓存、是密钥占位、或被强制忽略缓存时，继续走下面。
        if !ignoringCache, localFileBook == nil,
           let cached = ReaderCache.loadChapter(bookUrl: book.bookUrl, index: next, convert: convertMode),
           cached.title.isEmpty || cached.title == expectedTitle {
            guard generation == loadGeneration, targetBookUrl == book.bookUrl else {
                return
            }
            let cachedText = (provider.kind == .local
                && (cached.text.hasPrefix("@html:") || cached.text.contains("<")))
                ? LocalDpParser.parse(cached.text).text
                : cached.text
            if ReaderKeyPrompt.isPrompt(cachedText) {
                // 旧缓存里是密钥占位：删掉这一章，继续走网络重试。
                ReaderCache.clearChapter(bookUrl: book.bookUrl, index: next, identity: provider.commentCacheIdentity)
            } else {
                // 正文缓存命中零等待同帧上屏：不等评论组，缺的
                // 后台补齐合并（applyContent 回填链）。
                let presented = await presentChapterWithExtras(
                    text: cachedText, next: next, generation: generation,
                    targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
                    startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
                    cacheFallback: false, textFromCache: true,
                    restoreAnchor: restoreAnchor,
                    deadline: deadline
                )
                if presented {
                    loadDpCardImages()
                    refreshChapterTextSilentlyIfStale(chapter: next, provider: provider, bookUrl: book.bookUrl)
                }
                return
            }
        }
        // 冷章正文认整章总预算（问题3）：从发起起算 8 秒
        // 硬上限，正文与评论并行跑；到点正文未到手真取消
        // 在途请求（底层 15 秒×3 次重试不再叠加），先查
        // 缓存兜底，没有就转失败占位给重试/返回/上一章，
        // 不再无限加载。评论等待预算 5 秒含在总预算内：
        // 正文在 5–8 秒到手时评论已超时留空、正文即上。
        let contentOutcome = await awaitDelivery(
            generation: generation,
            deadline: requestedAt.addingTimeInterval(
                ReaderSettingsDefaults.chapterLoadBudgetSeconds),
            cancelOnTimeout: true,
            operation: {
                await fetchContentSettled(
                    index: next,
                    convert: convertMode.isEmpty ? nil : convertMode,
                    provider: provider)
            })
        if case .timedOut = contentOutcome {
            guard generation == loadGeneration else { return }
            if await presentCacheFallback(
                next: next, generation: generation, expectedTitle: expectedTitle,
                targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
                startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
                provider: provider, noticeMessage: "本章加载超时，已显示本地缓存的本章"
            ) { return }
            let message = "本章加载超时（\(Int(ReaderSettingsDefaults.chapterLoadBudgetSeconds)) 秒），网络或书源无响应，可重试或返回"
            deliveryState.failWaiting(
                chapter: next, title: expectedTitle, message: message)
            loading = false
            notice = message
            Diagnostics.shared.record("LOAD",
                "第\(next + 1)章正文总预算超时转失败占位")
            return
        }
        guard case .value(let contentResult) = contentOutcome else {
            return
        }
        switch contentResult {
        case .success(let text):
            guard generation == loadGeneration,
                  targetBookUrl == book.bookUrl,
                  provider.book.bookUrl == targetProviderBookUrl else {
                return
            }
            if ReaderKeyPrompt.isPrompt(text) {
                loading = false
                self.error = "这个书源需要密钥，请到书源管理填写后再阅读"
                deliveryState.failWaiting(
                    chapter: next,
                    title: chapters.indices.contains(next) ? chapters[next].title : "",
                    message: self.error ?? "")
                notice = self.error
                return
            }
            let title = chapters.indices.contains(next) ? chapters[next].title : ""
            // PF-01：转换后文本按转换 key 单独缓存，简体与繁体互不串味。
            ReaderCache.saveChapter(bookUrl: book.bookUrl, index: next, title: title, text: text, convert: convertMode)
            deliveryState.updateStatus(
                "正在加载段评、神评与本章说…", chapter: next)
            let presented = await presentChapterWithExtras(
                text: text, next: next, generation: generation,
                targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
                startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
                cacheFallback: false, textFromCache: false,
                restoreAnchor: restoreAnchor,
                deadline: deadline
            )
            if presented { loadDpCardImages() }
            return
        case .failure(let error):
            if await presentCacheFallback(
                next: next, generation: generation, expectedTitle: expectedTitle,
                targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
                startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
                provider: provider, noticeMessage: "网络不可用，已显示本地缓存的本章"
            ) { return }
            if paragraphs.isEmpty {
                self.error = error.localizedDescription
            } else {
                notice = "本章加载失败：\(error.localizedDescription)"
            }
            // 失败转终态占位（问题3/4）：重试/返回书架/
            // 上一章常驻，不只闪一条 notice 就困在旧章。
            deliveryState.failWaiting(
                chapter: next, title: expectedTitle,
                message: "本章加载失败：\(error.localizedDescription)")
            loading = false
        }
    }

    /// PF-03：loadChapter 发起正文的同时，并行发出本章段评请求。
    /// 只对服务端书源（hasNativeComments）：段评入参只有 bookUrl + index，
    /// 不依赖正文内容；本地书源的段评是本地解析（读缓存正文），不并行。
    /// 缓存命中时不发网络，由 refreshParagraphComments 同步回填。
    /// 1.9.95：在途评论请求登记表（第 8 条）——预加载 lane、当前章 lane、
    /// 静默刷新可能同时拉同一份评论数据；同一 key 只发一次网络请求，
    /// 后到的直接等同一份结果。key 带类型前缀 + 书地址 + 章 + 段 +
    /// 评论缓存身份，换源/换线路后身份变，旧请求不串新身份。请求完成
    /// （成功/失败/取消）后登记自清；等待者手里已有任务引用，不受清理影响。
    /// 调用方取消等待不取消共享任务——一个 lane 超时取消不拖垮另一个 lane。
    /// 在途合并：key 已有在途任务时等它，不重复发请求；没有时建一个。
    /// 只接非 Optional 的结果类型（段评/批量热评/单段面板三者都是），
    /// 避免 Any 与 Optional 互转的歧义。整个 ReaderView 在
    /// @MainActor 上串行，登记表的查、建、计数、清都是原子的；
    /// 等待者取消经 OnceContinuationBox 立刻收尾并递减计数。
    func dedupedCommentRequest<T>(key: String, work: @escaping () async throws -> T) async throws -> T {
        let entry: InflightCommentRequest
        if let existing = InflightCommentRequests.table[key] {
            entry = existing
        } else {
            let created = InflightCommentRequest()
            created.task = Task<Any, Error> {
                defer {
                    if InflightCommentRequests.table[key] === created {
                        InflightCommentRequests.table[key] = nil
                    }
                }
                return try await work() as Any
            }
            InflightCommentRequests.table[key] = created
            entry = created
        }
        entry.waiters += 1
        let box = OnceContinuationBox<Any>()
        Task {
            do {
                box.resume(with: .success(try await entry.task.value))
            } catch {
                box.resume(with: .failure(error))
            }
        }
        do {
            let value = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    box.install(continuation)
                }
            } onCancel: {
                box.resume(with: .failure(CancellationError()))
            }
            entry.waiters -= 1
            if entry.waiters <= 0,
               InflightCommentRequests.table[key] === entry {
                InflightCommentRequests.table[key] = nil
            }
            guard let result = value as? T else {
                throw NSError(domain: "ReaderView", code: 2, userInfo: [NSLocalizedDescriptionKey: "评论请求返回类型异常"])
            }
            return result
        } catch {
            entry.waiters -= 1
            if entry.waiters <= 0 {
                // 最后一个等待者离开：真取消共享请求并摘登记，
                // 底层 APIClient/SourceHTTP 引用计数随之抢占。
                entry.task.cancel()
                if InflightCommentRequests.table[key] === entry {
                    InflightCommentRequests.table[key] = nil
                }
            }
            throw error
        }
    }

    /// 四组并行之热评组+本章说/作者说组：loadChapter 开头与
    /// 正文、段评数同发。热评入参先用盘上 markers；没有则等
    /// 段评数组结算后立刻批量。单项失败留空；冷章交付等
    /// 本组结算（waitForChapterInteractionGroups，预算内等齐）。
    func startChapterInteractionPrefetch(for chapter: Int) {
        hotPrefetchTask?.cancel()
        chapterInteractionTask?.cancel()
        hotPrefetchChapter = chapter
        guard let provider, localFileBook == nil else {
            hotPrefetchTask = nil
            chapterInteractionTask = nil
            return
        }
        let bookUrl = book.bookUrl
        let identity = provider.commentCacheIdentity
        let generation = loadGeneration
        let groupsStartedAt = Date()
        DiagnosticsLog.shared.log(.load,
            "第\(chapter + 1)章四组并行启动 气泡=\(interactionMarkers) 神评=\(interactionHot) 本章说=\(interactionChapter) 作者说=\(interactionAuthor)/接口=\(provider.supportsChapterInteraction) markers最小化=\(markersOnlyForHotOrChapter)")
        Diagnostics.shared.record("LOAD",
            "第\(chapter + 1)章四组并行启动 气泡=\(interactionMarkers) 神评=\(interactionHot) 本章说=\(interactionChapter) 作者说=\(interactionAuthor)/接口=\(provider.supportsChapterInteraction) markers最小化=\(markersOnlyForHotOrChapter)")
        if interactionAuthor, !provider.supportsChapterInteraction {
            Diagnostics.shared.record("AUTHOR",
                "第\(chapter + 1)章作者说后端缺接口，不发请求不占等待")
        }
        // 作者说组：关 author 不发 chapterInteraction；无接口
        // 返回空不造假、不占 UI，空不算未齐。当前章传 .current。
        if interactionAuthor, provider.supportsChapterInteraction {
            chapterInteractionTask = Task {
                let result = await provider.chapterInteraction(index: chapter, priority: .current)
                // 取消等待/退出后代次已变：不写状态、不复活重试。
                guard !Task.isCancelled, generation == loadGeneration,
                      book.bookUrl == bookUrl,
                      ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity) else { return }
                storeAuthorResult(result, chapter: chapter,
                                  authorFetchSettled: true)
                // 预取完成且是当前章：主动合并上屏，不等重进。
                if chapter == index {
                    scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
                }
            }
        } else {
            chapterInteractionTask = nil
        }
        // 神评/本章说组：任一组开都拉 discussions；都关不拉。
        guard needsDiscussions, supportsChapterDiscussions(provider) else {
            hotPrefetchTask = nil
            return
        }
        hotPrefetchTask = Task {
            var markers: [DpMarker] = []
            if let cached = ReaderCache.loadDP(bookUrl: bookUrl, index: chapter, identity: identity) {
                markers = DpMarker.normalized(cached.markers)
            }
            if markers.isEmpty, let dpTask = dpFetchTask, dpFetchChapter == chapter {
                // 等段评数组自身结算；交付等待有总预算，
                // 超时正文先上、本任务后台补齐合并。
                if let result = (try? await dpTask.value) ?? nil {
                    noteMarkersResult(chapter: chapter, markers: result.markers)
                    markers = DpMarker.normalized(result.markers)
                    storeCommentBundle(ChapterCommentBundle(
                        chapter: chapter, markers: markers,
                        cards: DpCard.normalized(result.cards)))
                }
            }
            if markers.isEmpty,
               let cached = await ReaderCache.loadDPAsync(
                   bookUrl: bookUrl, index: chapter, identity: identity) {
                markers = DpMarker.normalized(cached.markers)
            }
            if markers.isEmpty, needsMarkers {
                // 本地书源 markers 来自正文 raw 解析、后端无缓存时
                // 来自段评数组：与段评组同 key 在途合并，只发一次；
                // 交付等待有总预算，超时后台补齐。
                if let result = try? await dedupedCommentRequest(
                    key: "dp#\(bookUrl)#\(chapter)#\(identity)"
                ) { try await provider.paragraphComments(index: chapter, priority: .current) } {
                    noteMarkersResult(chapter: chapter, markers: result.markers)
                    markers = DpMarker.normalized(result.markers)
                    storeCommentBundle(ChapterCommentBundle(
                        chapter: chapter, markers: markers,
                        cards: DpCard.normalized(result.cards)))
                }
            }
            guard !Task.isCancelled, generation == loadGeneration,
                  book.bookUrl == bookUrl,
                  ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity) else { return }
            if markers.isEmpty {
                // markers 未知空/真空未确认：当前章排统一重试补拉，
                // 不定稿、不停在无气泡无本章说。
                if chapter == index, !markersSettledChapters.contains(chapter) {
                    scheduleHotRetry(chapter: chapter, markers: [])
                }
                return
            }
            var hot = await fetchHotData(
                markers: markers, chapter: chapter,
                provider: provider, bookUrl: bookUrl, priority: .current
            )
            if !hot.complete, !Task.isCancelled {
                // 种子未齐直拉差集等结算；交付预算超时则正文
                // 先上、本任务后台补齐合并；失败段留空记失败。
                hot = await fetchHotDirect(
                    markers: markers, chapter: chapter,
                    provider: provider, bookUrl: bookUrl,
                    priority: .current)
            }
            storeCommentBundle(ChapterCommentBundle(
                chapter: chapter, markers: markers,
                discussions: hot.discussions,
                discussionsComplete: hot.complete,
                failedParagraphs: hot.failedParagraphs))
            DiagnosticsLog.shared.log(.hot,
                "第\(chapter + 1)章热评/本章说组结束",
                ms: Date().timeIntervalSince(groupsStartedAt) * 1000,
                total: markers.count)
            Diagnostics.shared.record("HOT",
                "第\(chapter + 1)章热评/本章说组耗时 \(Int(Date().timeIntervalSince(groupsStartedAt) * 1000))ms markers=\(markers.count)")
            // 预取完成（只落盘）后当前章 live 未齐：主动差集补拉
            // 合并上屏，不等翻页/重进；在途回填会自行收尾不重复发。
            if chapter == index, !Task.isCancelled {
                retriggerCurrentChapterHotDiff()
            }
        }
    }

    /// 评论组等待（预算内）：等段评/神评/本章说/作者说组
    /// 全部结算（成功/真空/失败留空）或 deadline 到期或
    /// 用户先看正文；新换章/返回书架抢占返回 .superseded。
    /// 超时/先看正文只停等待、不取消预取任务，材料继续
    /// 后台补齐落盘合并。
    func waitForChapterInteractionGroups(
        chapter: Int, generation: Int, deadline: Date
    ) async -> DeliveryWaitOutcome {
        let dpTask = needsMarkers && dpFetchChapter == chapter ? dpFetchTask : nil
        let hotTask = needsDiscussions && hotPrefetchChapter == chapter ? hotPrefetchTask : nil
        let authorTask = interactionAuthor ? chapterInteractionTask : nil
        guard dpTask != nil || hotTask != nil || authorTask != nil else {
            return generation == loadGeneration ? .settled : .superseded
        }
        let started = Date()
        let box = ReaderAwaitBox<Bool>()
        let waitTask = Task {
            if let dpTask { _ = try? await dpTask.value }
            if let hotTask { await hotTask.value }
            if let authorTask { await authorTask.value }
            box.value = true
            box.done = true
        }
        while !box.done {
            if generation != loadGeneration {
                waitTask.cancel()
                Diagnostics.shared.record("LOAD",
                    "第\(chapter + 1)章互动组等待被新请求抢占 \(Int(Date().timeIntervalSince(started) * 1000))ms")
                return .superseded
            }
            if deliveryState.earlyTextChapter == chapter {
                return .skipped
            }
            if Date() >= deadline {
                Diagnostics.shared.record("LOAD",
                    "第\(chapter + 1)章互动组等待预算超时 \(Int(Date().timeIntervalSince(started) * 1000))ms，正文先上后台补齐")
                return .timedOut
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        Diagnostics.shared.record("LOAD",
            "第\(chapter + 1)章互动组等待 \(Int(Date().timeIntervalSince(started) * 1000))ms settled=true")
        return generation == loadGeneration ? .settled : .superseded
    }

    func startDpPrefetch(for chapter: Int) {
        dpFetchTask?.cancel()
        dpFetchChapter = -1
        // 气泡/神评/本章说任一组开都要 markers。
        guard needsMarkers, let provider, provider.hasNativeComments else { return }
        let bookUrl = book.bookUrl
        let identity = provider.commentCacheIdentity
        let generation = loadGeneration
        dpFetchChapter = chapter
        let task = Task<DpCommentsResult?, Error> {
            if let cached = await ReaderCache.loadDPAsync(
                bookUrl: bookUrl, index: chapter, identity: identity
            ), cached.isUsableAsSeed {
                // 过期/不完整种子也先上屏：预取不发前台网络，
                // 后台权威刷新补齐（无 url 旧 markers 同样复核）。
                revalidateMarkersInBackground(
                    chapter: chapter, provider: provider, bookUrl: bookUrl,
                    seedMarkers: DpMarker.normalized(cached.markers),
                    seedCards: DpCard.normalized(cached.cards),
                    priority: .current)
                return nil
            }
            guard !Task.isCancelled else { return nil }
            // 在途合并——预加载与当前章/静默刷新可能同时拉同一章，
            // 只发一次请求（见 dedupedCommentRequest）。
            return try await dedupedCommentRequest(
                key: "dp#\(bookUrl)#\(chapter)#\(identity)"
            ) { try await provider.paragraphComments(index: chapter, priority: .current) }
        }
        dpFetchTask = task
        // 预取完成主动合并：整包零回填/回填已早退时，迟到 markers
        // 也并集上屏并补热评差集，不等翻页/重进。
        Task {
            let result = (try? await task.value) ?? nil
            // 取消等待/退出后代次已变：不合并、不排重试复活。
            guard generation == loadGeneration else { return }
            guard let result, chapter == index, book.bookUrl == bookUrl,
                  ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity) else {
                if result == nil, chapter == index,
                   !markersRevalidateInFlightKeys.contains(
                    "\(bookUrl)#\(chapter)#\(identity)") {
                    // 预取失败清登记，统一重试可再复核；后台
                    // 权威刷新在途时不清它的去重登记。
                    markersRevalidatedKeys.remove("\(bookUrl)#\(chapter)#\(identity)")
                }
                return
            }
            noteMarkersResult(chapter: chapter, markers: result.markers)
            if result.markers.isEmpty {
                // 真空一次结算落盘，不再统一重试等待。
                if result.cacheSavedAt == nil {
                    ReaderCache.saveDPAuthoritative(
                        bookUrl: bookUrl, index: chapter,
                        markers: [], cards: [],
                        identity: identity)
                }
                return
            }
            if result.cacheSavedAt == nil {
                ReaderCache.saveDPAuthoritative(
                    bookUrl: bookUrl, index: chapter,
                    markers: DpMarker.normalized(result.markers),
                    cards: DpCard.normalized(result.cards),
                    identity: identity)
            }
            storeCommentBundle(
                ChapterCommentBundle(
                    chapter: chapter, markers: result.markers,
                    cards: result.cards),
                authoritativeMarkers: result.cacheSavedAt == nil)
            mergeCommentMaterialIntoCurrent(
                chapter: chapter, markers: result.markers,
                cards: result.cards,
                discussions: [], discussionsComplete: false,
                failedParagraphs: discussionsFailedParagraphs,
                authoritativeMarkers: result.cacheSavedAt == nil)
            if needsDiscussions {
                fetchChapterComments(currentHotMarkers)
            }
        }
    }


    /// 1.9.135：评论直拉不再做 8 秒竞速分层（孤岛口径：单次调用 HTTP 20 秒
    /// 超时，见 APIClient.paragraphComments 的 timeout: 20；正文 8 秒竞速
    /// fetchContentWithTimeout 保留，正文不等评论）。直拉只等这一次调用，
    /// 失败/超时返回 nil，调用方按空结果走 30 秒重试。
    /// 1.9.95：在途合并——直拉与预取/静默刷新可能同时拉同一章，
    /// 只发一次请求（见 dedupedCommentRequest）；调用方取消只取消等待，
    /// 不取消共享请求。
    func fetchParagraphCommentsDirect(index: Int, provider: any ReaderDataProvider, priority: CommentFetchPriority = .current) async -> DpCommentsResult? {
        let key = "dp#\(provider.book.bookUrl)#\(index)#\(provider.commentCacheIdentity)"
        return try? await dedupedCommentRequest(key: key) {
            try await provider.paragraphComments(index: index, priority: priority)
        }
    }

    /// 当前章正文等结算：不设外层秒数上限，底层请求超时/
    /// 失败才收尾（慢正文等齐，不截断后报错）。
    func fetchContentSettled(index: Int, convert: String?, provider: any ReaderDataProvider, priority: CommentFetchPriority = .current) async -> Result<String, Error> {
        do {
            return .success(try await provider.content(
                index: index, convert: convert, priority: priority))
        } catch {
            return .failure(error)
        }
    }

    /// 正文拉取竞速：只预加载/静默刷新用（默认 8 秒，不让
    /// 一章慢章拖住后台队列）；当前章走 fetchContentSettled。
    /// 超时返回 nil，失败把错误带回调用方兜底。
    func fetchContentWithTimeout(index: Int, convert: String?, provider: any ReaderDataProvider, priority: CommentFetchPriority = .current, seconds: Double = 8) async -> Result<String, Error>? {
        do {
            return try await TrueRace.deadline(seconds: max(0.05, seconds)) {
                try await provider.content(index: index, convert: convert, priority: priority)
            }.map { .success($0) }
        } catch {
            return .failure(error)
        }
    }
}
