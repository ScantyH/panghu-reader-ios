import SwiftUI
import PhotosUI
import AVFoundation
import UIKit
import os

private struct ChapterLoadRequest {
    let target: Int
    let restorePosition: Int?
    let restoring: Bool
    let startAtEnd: Bool
    let ignoringCache: Bool
}

/// PF-01：尺寸未到时暂存的预热材料，尺寸到达后直接调 prewarmLayout 重放。
private struct PendingPrewarm {
    let text: String
    let title: String
    let markers: [DpMarker]
    let cards: [DpCard]
    let discussions: [ParagraphDiscussion]
    let discussionState: Top3DiscussionState
    let sourceImages: [String: UIImage]
}

/// 在途评论请求等待者的单次续体盒：等待者被取消时立刻以
/// CancellationError 收尾（await Task.value 本身不响应等待者取消），
/// 共享任务的完成与取消竞速，只允许先到的一方 resume。
private final class OnceContinuationBox<T>: @unchecked Sendable {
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
private final class ProgressRaceGate: @unchecked Sendable {
    private var done = false
    func claim() -> Bool {
        guard !done else { return false }
        done = true
        return true
    }
}

@MainActor
struct ReaderView: View {
    @State private var book: Book
    private let startChapter: Int?
    private let startPosition: Int?
    private let localBook: OfflineSearchBook?
    private let localFileBook: LocalBook?
    @State private var provider: (any ReaderDataProvider)?
    @State private var loadedBookUrl = ""
    @State private var loadedIndex: Int?
    @State private var loadGeneration = 0
    @State private var pendingChapter: ChapterLoadRequest?

    init(book: Book, startChapter: Int? = nil) {
        _book = State(initialValue: book)
        self.startChapter = startChapter
        self.startPosition = nil
        self.localBook = nil
        self.localFileBook = nil
    }

    /// 本地网络书：同一套 ReaderView，数据由 LocalReaderDataProvider 提供。
    init(localBook: OfflineSearchBook, startChapter: Int? = nil) {
        _book = State(initialValue: LocalReaderDataProvider.makeBook(for: localBook))
        self.startChapter = startChapter
        self.startPosition = nil
        self.localBook = localBook
        self.localFileBook = nil
    }

    /// 导入到本机的本地文件：同一套 ReaderView，数据由 LocalFileReaderDataProvider 提供。
    init(localFileBook: LocalBook, startChapter: Int? = nil, startPosition: Int? = nil) {
        _book = State(initialValue: LocalFileReaderDataProvider.makeBook(for: localFileBook))
        self.startChapter = startChapter
        self.startPosition = startPosition
        self.localBook = nil
        self.localFileBook = localFileBook
    }

    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    /// 菜单落位：上滑退出走封面缩回同路径（readerOnClose），无注入时 dismiss。
    @Environment(\.readerOnClose) private var readerOnClose
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    @State private var chapters: [Chapter] = []
    @State private var index = 0
    @State private var paragraphs: [String] = []
    @State private var loading = true
    /// 1.9.94：本次 loading 对应的加载目标章（loadChapter/loadChapters
    /// 入口处写，见 loadingTarget 赋值点）。跨章加载时旧章是否 dim
    /// 就看它——目标章不是当前章时旧章保持全亮（见 isContentDimmed）。
    @State private var loadingTarget: Int? = nil
    /// 1.9.94（问题 7 半透明冻住的根因）：loading 在任何章节加载期间都
    /// 为真，旧实现把整页（含气泡覆盖层）dim 到 0.35——跨章翻页等下一章
    /// 时，旧章在慢网络下半透明冻住数秒（1.9.93 录屏 f_100/f_110/f_131
    /// 整页发灰、气泡发白就是它）。
    /// 1.9.135：跨章加载改回轻 dim——loading 期间都 dim，但 opacity 只
    /// 到 0.9（见 body），点按上一章/下一章立刻有反馈，又不冻住观感。
    private var isContentDimmed: Bool {
        loading
    }
    /// 1.9.90 评论动画展开：气泡/卡片按段落逐个淡入（缩放 0.6→1 + 透明度 0→1），
    /// 正文先出、评论后到；换章时由 applyContent 清掉。
    @State private var revealedCommentParagraphs: Set<Int> = []
    @State private var commentRevealGeneration = 0
    @State private var commentRevealTask: Task<Void, Never>?
    @State private var error: String?
    @State private var showTOC = false
    @State private var showSettings = false
    @State private var showAppearance = false
    @State private var styleRevision = 0
    @ObservedObject private var customBackgrounds = ReaderBackgroundStore.shared
    /// 1.9.100（第 15 条第一刀）：自定义主题列表——改颜色直接进 palette，
    /// themeRaw 不变也照样重算（palette.signature 变了就重排）。
    @ObservedObject private var customThemes = CustomReaderThemeStore.shared
    /// 四期 CSS 叠加层：改 CSS 立刻进 palette/config 指纹。
    @ObservedObject private var themeOverlays = ReaderThemeOverlayStore.shared
    @AppStorage("reader.customBackground") private var customBackground = false
    @State private var sourceLines: [SourceLine] = []
    @State private var currentLineURL = ""
    @State private var lineNotice: String?
    @State private var lastDPTap = Date.distantPast
    @State private var showSearch = false
    @State private var showSourceSwitch = false
    @State private var sourceCandidates: [SwitchCandidate] = []
    @State private var sourceLoading = false
    @State private var showDpSheet = false
    @State private var showAllCommentsSheet = false
    @State private var showDiscussSheet = false
    @State private var showNotes = false
    @State private var showQuickNote = false
    @State private var quickQuote = ""
    @State private var syncBanner: String?
    @State private var bannerTask: Task<Void, Never>?
    @State private var dpMarkers: [DpMarker] = []
    /// sortedMarkers 的缓存盒子（PF-07）：盒子是引用类型，@State 只存引用，
    /// 缓存在结构体反复重建的 body 求值之间保持有效。
    @State private var sortedMarkersBox = SortedMarkersBox()
    /// curlLayoutBody 的结果缓存盒子（PF-06）：盒子是引用类型，@State 只存引用。
    @State private var layoutBodyCacheBox = LayoutBodyCacheBox()
    /// 当前章节正文的内容哈希（PF-06）：applyContent 时对原始正文算一次，
    /// 供分页正文缓存指纹用；正文只在 applyContent 里变，不用每次 body 求值重算。
    @State private var layoutBodyParagraphsHash = ""
    /// 当前章节正文总字数（UTF-16 计，与 plainOffset 同系，PF-06）：
    /// applyContent 时算一次，progressFraction 不再每次全章 String.count 求和。
    @State private var cachedTotalChars = 0
    @State private var dpCards: [DpCard] = []
    @State private var dpCardImages: [String: UIImage] = [:]
    @State private var dpBubbleFrames: [Int: CGRect] = [:]
    @State private var dpFocus: Int?
    @State private var dpPanelTarget: DpMarker?
    @State private var dpPanelQuote = ""
    @State private var notice: String?
    @State private var bookmarkedPages: Set<String> = []
    @State private var showChrome = false
    @State private var topParagraph = 0
    @State private var restoreTarget: Int?
    /// 1.9.133 13b：回翻落章末的到达时间；评论后到时凭它判断用户是否
    /// 还停在章末（未再滚动），只补滚一次，随即清掉；换章由 applyContent 清掉。
    @State private var endArrivalAt: Date?
    @State private var saveTask: Task<Void, Never>?
    @State private var preloadTask: Task<Void, Never>?
    /// 1.9.144 B：全缓存章预排版队列任务（独立于预加载管线）。
    @State private var preLayoutTask: Task<Void, Never>?
    /// PF-01：预加载代次——正文 lane 完成时只有代次仍是最新才清句柄，
    /// 避免清掉后一次 startPreload 新建的任务句柄（PF-40 靠句柄是否为空
    /// 判断正文 lane 是否空闲）。
    @State private var preloadGeneration = 0
    /// 1.9.135：预加载当前窗口——换章时 startPreload 只重算窗口写这里，
    /// 跑着的管线每做完一章就按最新窗口继续，不取消重跑；已完成章节的
    /// 材料已在盘上，不丢。
    @State private var preloadTargets: [Int] = []
    /// 1.9.135：排版预热代次——点按换章与 loadChapter 入口各 +1；
    /// prewarmPreparedChapter 取图期间代次变了，本次预热作废，不上屏。
    @State private var prewarmGeneration = 0
    /// PF-01：尺寸还没到就已备好的排版材料，尺寸到达后补预热；
    /// prewarmLayout 是 @MainActor、尺寸未知时直接跳过，首批预热常只预了
    /// 文本、没预排版，暂存后在 onSizeChange 里重放。
    @State private var pendingPrewarms: [Int: PendingPrewarm] = [:]
    /// PF-03：loadChapter 发起正文的同时并行发出的段评请求句柄；
    /// refreshParagraphComments 优先消费它，不再等正文回来才发段评。
    @State private var dpFetchTask: Task<DpCommentsResult?, Error>?
    @State private var dpFetchChapter = -1
    /// 四组并行（正文∥段评数∥热评批量∥本章说/作者说预留组）：
    /// loadChapter 开头与正文同发，单项失败留空、不阻塞整章。
    @State private var hotPrefetchTask: Task<Void, Never>?
    @State private var hotPrefetchChapter = -1
    @State private var chapterInteractionTask: Task<Void, Never>?
    @State private var chapterInteractionChapter = -1
    @State private var chapterInteractionResult = ChapterInteractionResult.empty
    /// 「评论齐了再显示」严格交付开关（孤岛口径：默认开，正文与
    /// 气泡/热评/本章说齐了再一起上屏；关 = 先上屏、齐了只重排一次）。
    @AppStorage("reader.commentsWaitAll") private var commentsWaitAll = ReaderDeliveryDefaults.commentsWaitAll
    @AppStorage("reader.commentsWaitAllVersion") private var commentsWaitAllVersion = 0
    /// 四组互动独立开关（孤岛四组口径，默认全开）：关 = 该组不拉、
    /// 不显示、不等待；commentsWaitAll 总开关只管等不等齐，
    /// 只等仍开着的组。markers=段评气泡，hot=神评卡，
    /// chapter=本章说 Top-3，author=作者说。
    @AppStorage("reader.interaction.markers") private var interactionMarkers = true
    @AppStorage("reader.interaction.hot") private var interactionHot = true
    @AppStorage("reader.interaction.chapter") private var interactionChapter = true
    @AppStorage("reader.interaction.author") private var interactionAuthor = true
    /// 四组开关指纹：进排版/快照指纹，开关变化必重排且不串旧包。
    private var interactionGateKey: String {
        "\(interactionMarkers)-\(interactionHot)-\(interactionChapter)-\(interactionAuthor)"
    }
    /// 取数门控统一口径：markers 是气泡/神评/本章说三组共同入参，
    /// 任一组开就要拉 markers（显示仍各认各的组）；discussions 是
    /// 神评与本章说共同数据，任一组开就要拉齐并计入整包齐判定，
    /// 只关神评、开本章说时 Top-3 不能靠缓存种子定稿。
    private var needsMarkers: Bool {
        interactionMarkers || interactionHot || interactionChapter
    }
    private var needsDiscussions: Bool {
        interactionHot || interactionChapter
    }
    /// 预载触发阈值实际值：封顶 75%（读到 75% 前备齐下一章
    /// 整包），存量 90% 按 75% 执行，设置页同步回写。
    private var effectivePreloadThreshold: Double {
        min(preloadThreshold, ReaderDeliveryDefaults.preloadThresholdCap)
    }
    /// 关气泡开热评/本章说时 markers 最小化口径：只取段号/url/
    /// count 作热评入参；同包返回的 cards 不下载、不展示、
    /// 不进排版（loadDpCardImages/快照/预热均认气泡组门控），
    /// 面板预取与网页预热同样不发。后端段评接口不可拆分，
    /// 这是现有接口下最小请求面。
    private var markersOnlyForHotOrChapter: Bool {
        !interactionMarkers && needsDiscussions
    }
    /// 邻章/预加载提前拉到的作者说按章暂存（ReaderSection 无作者说
    /// 字段，只改本文件故存这里）：晋升/交付时种子进 live 态，
    /// 无缝滚动流按章号取。换源时清空，防串书。
    @State private var authorNoteByChapter: [Int: ChapterInteractionResult] = [:]
    /// 头像预取句柄：当前章与预加载分开存，抢占时只取消预加载那批，
    /// 不误杀当前章正在下的头像。
    @State private var currentAvatarPrefetchHandle: AvatarImageStore.PrefetchHandle?
    @State private var preloadAvatarPrefetchHandle: AvatarImageStore.PrefetchHandle?
    /// 上一份已交付的卷页排版（孤岛口径：body 只读缓存，未命中时
    /// 旧 layout 占位、后台算完再换，不在 body 现场分页）。
    /// 改外观/字号/旋转重排期间同样靠它占位，页不闪白。
    @State private var lastCurlLayout: CurlChapterLayout?
    /// lastCurlLayout 属于哪一章（1.9.171）：晋升后旧章 layout
    /// 不许冒充新章页表，章号不一致只给邻章包/占位。
    @State private var lastCurlLayoutChapter = -1
    /// 页流晋升已定位章号：.task 同步只认明确意图，晋升落点
    /// 不被旧 curlTargetOffset 二次重算覆盖成中间页。
    @State private var flowLandedChapter = -1
    /// 后台排版准备的去重盒（引用类型，body 里只读/登记不写 @State）。
    @State private var curlLayoutPrepareBox = CurlLayoutPrepareBox()
    /// 邻章排版包备齐计数：备包完成 bump，body 重求值把占位页换成真包。
    @State private var flowBundleRevision = 0
    /// 二期 无缝接章（孤岛 reader.seamless）：滚动模式同一流跨章不断流，
    /// 默认开；关 = 回退旧换章模型，行为与改版前一致。
    @AppStorage("reader.seamless") private var seamlessReading = true
    /// 二期 保留已读章节（孤岛 reader.keepReadSections）：已读 section
    /// 留在流里回看，默认开；关 = 只留当前章（+下一章预接）。
    @AppStorage("reader.keepReadSections") private var keepReadSections = true
    /// 多章驻留窗口（当前章渲染用 live 态覆盖，其余用快照）。
    @State private var sections: [ReaderSection] = []
    @State private var sectionTasks: [Int: Task<Void, Never>] = [:]
    @State private var sectionGeneration = 0
    @State private var sectionOffsetsBox = SectionOffsetsBox()
    /// 三期 分页真页流邻章排版包缓存盒（指纹命中复用，不逐帧重排邻章）。
    @State private var flowLayoutBox = FlowLayoutBox()
    /// 卡图后台渲完待刷新登记：占位卡同高进流后图到只刷新一次；
    /// 在途排版/备包没收尾时先登记，收尾钩子再触发，不被去重吞掉。
    @State private var cardArtRefreshBox = CardArtRefreshBox()
    /// prepend 锚点补偿：插入上一章前记下当前锚点段的屏内位置，
    /// 布局更新后按位移补偿 scrollPosition，视口不跳。
    @State private var pendingPrependAnchor: ChapterAnchor?
    @State private var pendingPrependOffset: CGFloat?
    @State private var pendingPrependArmedAt = Date.distantPast
    /// 无缝流顶段更新节流（与单章 PF-36 同口径 100ms 合批）。
    @State private var sectionTopThrottleDeadline = Date.distantPast
    @State private var pendingSectionOffsets: [ChapterAnchor: CGFloat]?
    @State private var sectionTopFlushTask: Task<Void, Never>?
    /// PF-27：段评刷新任务句柄，切章/重复触发时取消旧任务，
    /// 避免旧任务的 1.2s 等待空转。
    @State private var dpRefreshTask: Task<Void, Never>?
    /// 段评/热评重试统一走 scheduleHotRetry（1/2/3 秒三档），
    /// 不再另设段评 30 秒单次重试旧链。
    /// 1.9.95：热评/本章说拉取失败后的 30 秒延迟重试（模板口径）——
    /// 每章 + 每份 marker 指纹最多一次；换章时取消、标记重置，不串章。
    @State private var discussionsRetryTask: Task<Void, Never>?
    @State private var discussionsRetryDoneKey = ""
    /// 热评快速重试档位（1/2/3 秒三档真跑三次，attempt 统一管辖；
    /// 成功/换章清零，三档用完靠回前台/翻页低频兜底再触发）。
    @State private var discussionsRetryAttempt = 0
    /// 段评请求已完成且结果为空的章（真无段评）：与「markers 没拉到」
    /// 区分——未知不算齐、不定稿，真空才算 settled 不无限等待。
    /// markers 非空本身即已拉到，不必入集；换源/切线时清空防串身份。
    @State private var markersSettledChapters: Set<Int> = []
    /// markers 真空确认计数：单次空成功不算真空（可能是一路空、
    /// 另一路 401/超时被上层吞成空），间隔 1 秒以上的两次空成功
    /// 才记 settled；失败/超时不计数、不置 settled。
    @State private var markersEmptyStreak: [Int: Int] = [:]
    @State private var markersEmptyLastAt: [Int: Date] = [:]
    /// 非空缓存种子后台复核去重（书#章#身份）：同章一轮会话只
    /// 复核一次，失败清登记留重试；种子先上屏，复核结果并集。
    @State private var markersRevalidatedKeys: Set<String> = []
    /// 段评权威刷新在途登记：热评权威写前等它落盘，保证
    /// saveDPAuthoritative 先、saveDiscussionsAuthoritative 后。
    @State private var markersRevalidateInFlightKeys: Set<String> = []
    @State private var discussionsRevalidatedKeys: Set<String> = []
    /// 热评低频兜底（回前台/翻页）上次触发时间，节流防连翻连打。
    @State private var hotFallbackLastAt = Date.distantPast
    /// 邻章 section 未齐后台补拉的上次触发时间（按章节流）。
    @State private var sectionMaterialRetryAt: [Int: Date] = [:]
    /// 滚动模式评论插入锚点（1.9.91 问题 3）：气泡/卡片在当前段上方插入时
    /// 会把正文往下顶；评论到达时记下顶段的屏内位置，布局更新后按位移量
    /// 补偿滚动，不顶走当前段。
    @State private var scrollCommentAnchorParagraph: Int?
    @State private var scrollCommentAnchorOffset: CGFloat?
    @State private var scrollCommentAnchorArmedAt = Date.distantPast
    /// PF-08：卡片图批量下载任务句柄，切章时取消，半成品不回填旧章。
    @State private var dpCardImagesTask: Task<Void, Never>?
    /// PF-08：预加载阶段下载失败的卡片图（key 为“章#src”），本章预热不再
    /// 反复请求；只约束预加载，当前章打开时 loadDpCardImages 仍会重试一次，
    /// 避免一次偶发失败让卡片永久缺席；换书时清空。
    @State private var failedDpCardImages: Set<String> = []
    /// PF-40：本章已触发过章末前预取的章节号，避免同一章内反复触发；
    /// 切章时清掉（loadChapter 里 next != index 时重置）。
    @State private var nextChapterPrefetchChapter = -1
    /// PF-05：开书时后台等待远端进度的纠偏任务句柄，退出阅读器时取消。
    @State private var openProgressTask: Task<Void, Never>?
    @State private var pollTask: Task<Void, Never>?
    @StateObject private var tts = TTSController()
    @State private var showTTS = false
    @State private var stream = ProgressStream()
    @State private var readSeconds = 0
    @State private var pendingChapters = 0
    @State private var boundaryLoadTarget: Int?
    @State private var wantsLastPage = false
    @State private var offsetsBox = OffsetsBox()
    @State private var lastScrollY: CGFloat = 0
    @State private var scrollDownAccum: CGFloat = 0
    @State private var scrollUpAccum: CGFloat = 0
    @State private var lastScrollAt = Date.distantPast
    /// 滚动顶段更新的节流窗口（PF-36）：onPreferenceChange 在滚动中高频触发，
    /// 顶段 @State 写入 100ms 合批一次；段落位置盒子（不参与渲染）仍每次都写。
    @State private var topParagraphThrottleDeadline = Date.distantPast
    @State private var pendingTopParagraphValues: [Int: CGFloat]?
    /// 节流器里攒着的那份快照是何时收到的：评论锚点只认装配之后的上报，
    /// 布局变化前上报、装配后才送达的旧快照不能消耗锚点（见 updateTopParagraph）。
    @State private var pendingTopParagraphReceivedAt = Date.distantPast
    @State private var topParagraphFlushTask: Task<Void, Never>?
    /// 本地最后一次保存进度的时间戳（毫秒，与 Progress.updatedAt 同单位）：
    /// 跨设备同步只跟随比它新的进度，旧进度不能把正在读的人拉走。
    @State private var lastLocalSaveAtMs = 0
    /// 最后一次接受的远程同步进度的时间戳（毫秒）：已跟随过的进度不再重复跟随。
    @State private var lastAcceptedAtMs = 0
    @State private var loadingChapter = false
    @State private var curlPageIndex = 0
    @State private var curlViewSize: CGSize = .zero
    /// 1.9.106：阅读器真实视口尺寸（窗口宽高，由 onReaderSizeChange 记录）。
    /// 点按分区、翻页快照动画用它，不用 UIScreen.main.bounds——分屏时
    /// 屏幕宽 ≠ 窗口宽，分区会错位、快照会超宽。
    @State private var readerViewportSize: CGSize = .zero
    /// 1.9.106：视口宽（分屏/旋转后的窗口宽），没量到时退回屏幕宽；iPhone
    /// 全屏下两者相等，行为不变。
    private var readerViewportWidth: CGFloat {
        readerViewportSize.width > 1 ? readerViewportSize.width : UIScreen.main.bounds.width
    }
    @State private var discussionsLoadedChapter = -1
    @State private var boundaryRequest = 0
    @State private var cancelBoundaryRequest = 0
    @State private var curlTargetOffset = 0
    @State private var lastCurlChapter = -1
    /// 当前页的真实页首偏移（正文坐标，不含标题前缀，与 curlTargetOffset 同一坐标系）。
    /// 由 onPageChanged / syncCurlPage 在每次定位后刷新，外观/设置重排时按它精确恢复本页。
    @State private var curlPageStartOffset = 0
    /// 尺寸变化/段评回填等重排计数：.task 靠它重新按页首锚点定位。
    @State private var curlReflowRevision = 0
    /// 1.9.96：开章排版快照——开章时同步读盘上缓存拼出的一份评论/卡片
    /// 材料（段评标记/卡片、热评、Top-3 状态、卡片原图），只供分页器
    /// body 构建与 plainOffset 用。
    /// 1.9.135：评论到达后在当前章内生效——live 态到达后经
    /// scheduleLayoutExtrasSnapshotRefresh 防抖合并（0.3 秒）一次写回
    /// 这份快照（见 refreshLayoutExtrasSnapshotIfChanged），卷页冷章首访
    /// 本章也能出气泡/神评卡，不等下一访；滚动模式仍是 live 态，不走这里。
    /// 快照指纹变了 body 才重算（curlLayoutBody 的盒子 key），指纹不变不重排。
    @State private var layoutExtrasSnapshot = LayoutExtrasSnapshot()
    /// 1.9.168 整章一次交付：已整包交付（完整缓存或四组齐了）的章号。
    /// 该章后台静默刷新只合并 live/落盘，不再写回快照触发重排，
    /// 不顶走正在读的页；新评论下次进章进包。
    @State private var wholeDeliveredChapter = -1
    /// 整章交付种子：present 在上屏前把四组材料拼成一份 bundle，
    /// applyContent 消费进快照+live，同帧上屏分页一次。
    @State private var pendingBundleSeed: ChapterCommentBundle?
    /// 1.9.135：快照刷新防抖任务——评论分批到达（markers → 热评 → 卡片图）
    /// 时合并成一次快照写回，避免反复重排；换章时取消。
    @State private var layoutExtrasSnapshotRefreshTask: Task<Void, Never>?
    @State private var layoutExtrasSnapshotRefreshChapter = -1
    /// 1.9.91 纯正文分页：页码/页数只由正文与排版参数决定，段评/热评/卡片图
    /// 不再进指纹——评论到了不再触发 .task 重跑与分页器重建，页码不再乱跳。
    /// 与 layoutBodyFingerprint 同一份口径（正文哈希 + 尺寸 + 主题/字体）。
    private var dpLayoutFingerprint: String {
        let config = curlLayoutConfig(title: chapterTitle)
        let size = curlLayoutSize(config: config)
        return layoutBodyFingerprint(size: size)
    }
    /// 外观面板打开时的排版参数快照 key；关闭时与当前 key 比较，没变就不重排。
    @State private var appearanceKeySnapshot: String?
    /// 外观面板打开时的背景快照 key（TH-L1）：背景变化不影响排版几何，
    /// 单独记、单独比，避免“只换背景”被当成排版变化触发无谓重排，
    /// 也避免只换背景时被当成“没变化”漏记快照。
    @State private var appearanceBackgroundSnapshot: String?
    /// 菜单落位：外观面板打开时的评论颜色指纹快照，只改色时靠它触发
    /// recolor（styleRevision 换 identity、布局缓存命中原地换色），不重排。
    @State private var appearanceColorSnapshot: String?
    /// 外观面板打开时所在的段落，滚动模式改完外观后按它恢复位置。
    @State private var appearanceScrollAnchor = 0
    /// 滚动模式 ScrollView 的精确滚动位置（内容坐标），随滚动实时更新（TH-M8）。
    @State private var scrollPosition = ScrollPosition()
    /// 旋转恢复锚点（PF-37）：旋转前顶段 + 段内 UTF-16 偏移；布局就绪后一次
    /// ScrollPosition 替换恢复，不再定时器盲等。锚点过期（2s）则丢弃。
    @State private var rotationAnchorParagraph: Int?
    @State private var rotationAnchorUTF16Offset = 0
    @State private var rotationAnchorArmedAt = Date.distantPast
    /// 待恢复的段落目标（PF-37）：目标段未布局时不盲等定时器，等
    /// onPreferenceChange 收到该段偏移后再一次定位；2s 过期兜底。
    @State private var pendingRestoreTarget: Int?
    @State private var pendingRestoreTargetArmedAt = Date.distantPast
    /// 最近一次旋转恢复已应用到的段落（PF-37）：偏好更新可能先于 onChange
    /// 到达，旋转锚点已被提前应用过；onChange 再看到同一目标时跳过段首
    /// 定位，不抵消段内偏移。2s 后过期，换章时清掉。
    @State private var rotationAppliedParagraph: Int?
    @State private var rotationAppliedAt = Date.distantPast
    /// 外观面板打开时的滚动位置快照；为 nil（从未滚动过）时退回段锚点恢复。
    @State private var appearanceScrollPoint: CGPoint?
    /// 设置面板打开时「会影响排版几何的屏幕设置」快照 key（方向/状态栏）。
    @State private var screenLayoutKeySnapshot: String?
    @State private var chapterPage = 1
    /// 1.9.129：大标题首帧门控——chapterPage 初值就是 1，续读恢复到
    /// 非第 1 页时首帧会先闪一下大标题；只在 onPageChanged /
    /// syncCurlPage 第一次按实际落点页刷新后才允许按页码判断大标题；
    /// 换章时 loadChapter 复位（与 titleScrolledOut 同一处）。
    @State private var titlePageSynced = false
    @State private var chapterPageCount = 1
    @State private var pageStarts: [Int] = []
    /// 1.9.129：恢复 1.9.95 的章节名 HUD 设置项（1.9.96 标题进流时删掉）。
    @AppStorage("reader.showChapterHUD") private var showChapterHUD = true
    @AppStorage("reader.chapterHUDAlign") private var chapterHUDAlign = "leading"
    @AppStorage("reader.showPageHUD") private var showPageHUD = true
    @AppStorage("reader.pageHUDAlign") private var pageHUDAlign = "leading"
    @AppStorage("reader.showPercentHUD") private var showPercentHUD = true
    @AppStorage("reader.percentHUDAlign") private var percentHUDAlign = "trailing"
    /// 1.9.95：加载动画可配（第 9 条）——style pulse/none，size 0.5...2 倍，
    /// speed 0.25...3 倍；默认值就是现在的紫色三点脉冲，外观不变。
    @AppStorage("reader.loadingStyle") private var loadingStyle = "pulse"
    @AppStorage("reader.loadingSize") private var loadingSize = 1.0
    @AppStorage("reader.loadingSpeed") private var loadingSpeed = 1.0
    /// 1.9.95：底部菜单可配（第 10 条）——每项单独开关，默认全开；
    /// 进度显示 book 全书 / chapter 本章 / hidden 隐藏，默认全书。
    @AppStorage("reader.menu.prevChapter") private var menuShowPrevChapter = true
    @AppStorage("reader.menu.toc") private var menuShowTOC = true
    @AppStorage("reader.menu.appearance") private var menuShowAppearance = true
    @AppStorage("reader.menu.settings") private var menuShowSettings = true
    @AppStorage("reader.menu.nextChapter") private var menuShowNextChapter = true
    @AppStorage("reader.menu.progressMode") private var menuProgressMode = "book"
    /// 菜单落位（设置→操作）：点击区域左/中/右动作 prev/next/menu/none，
    /// 默认与改版前一致（左上一页/中菜单/右下一页）；上滑退出默认关。
    @AppStorage("reader.tap.leftAction") private var tapLeftAction = "prev"
    @AppStorage("reader.tap.centerAction") private var tapCenterAction = "menu"
    @AppStorage("reader.tap.rightAction") private var tapRightAction = "next"
    @AppStorage("reader.gesture.swipeUpExit") private var swipeUpExit = false
    /// 菜单落位（外观→段评气泡/热评卡）：与 ReaderCommentStyle 同 key。
    @AppStorage("reader.bubble.style") private var bubbleStyle = "dialogue"
    @AppStorage("reader.bubble.numberMode") private var bubbleNumberMode = "capped"
    @AppStorage("reader.bubble.heatMode") private var bubbleHeatMode = "off"
    @AppStorage("reader.bubble.heatThreshold") private var bubbleHeatThreshold = 50
    @AppStorage("reader.bubble.followTheme") private var bubbleFollowTheme = true
    @AppStorage("reader.hotTemplate.preset") private var hotTemplatePreset = "default"
    @AppStorage("reader.hotTemplate.customJSON") private var hotTemplateCustomJSON = ""

    private var bubbleConfig: BubbleStyleConfig {
        BubbleStyleConfig(
            style: bubbleStyle, numberMode: bubbleNumberMode,
            heatMode: bubbleHeatMode, heatThreshold: bubbleHeatThreshold,
            followTheme: bubbleFollowTheme)
    }
    private var hotTemplate: HotCardTemplate {
        HotCardTemplateStore.effective(
            presetID: hotTemplatePreset, customJSON: hotTemplateCustomJSON)
    }
    /// 评论外观尺寸指纹（气泡+模板尺寸字段）：进排版失效键。
    private var commentSizeKey: String {
        bubbleConfig.sizeKey + ";" + hotTemplate.sizeKey
    }
    /// 评论外观颜色指纹：只改色走 recolor，不重排。
    private var commentColorKey: String {
        bubbleConfig.colorKey + ";" + hotTemplate.fullKey + "|" + cssResolved.colorFingerprint
    }
    @State private var showingCache = false
    /// 1.9.129：恢复 1.9.95 的浮层标题状态机（1.9.96 标题进流时删掉）。
    /// 滚动模式标题是否已滚出顶部（卷页模式不用它，看 chapterPage）。
    @State private var titleScrolledOut = false
    /// 滚动恢复期间标题切换的暂缓窗口（问题 2-5）：restoreTarget /
    /// pendingRestoreTarget / 旋转锚点生效时，handleScroll 只记下最新 y，
    /// 不立即切换 titleScrolledOut；窗口结束后按最终 y 结算一次。
    @State private var titleSwitchSuppressUntil = Date.distantPast
    @State private var titleSettlePendingY: CGFloat?
    @State private var titleSettleTask: Task<Void, Never>?
    /// 标题行显示用的章节名（问题 2-1）：nil 时跟随 chapterTitle；跨章卷页
    /// 等待期钉住旧章标题，loadChapter 换 index 时不立即跟随，只在
    /// onPageChanged 按实际落点页结算后才切到新章。
    @State private var displayedChapterTitle: String?
    /// 标题行显示标题的不透明度（问题 2-3）：跨章卷页触发时先降到 0，
    /// 落点确认后再淡回 1；只作用在标题文字上，不碰返回箭头与控制条动画。
    @State private var displayedTitleOpacity = 1.0
    @State private var discussions: [ParagraphDiscussion] = []
    @State private var discussionsFetchedChapter = -1
    /// 神评拉取进行中的章节：旧实现启动前就置 discussionsFetchedChapter，
    /// 它同时当“进行中”与“已成功”用，失败后本章内不再重试。拆开后，
    /// 成功拿到非空结果才置 fetched，失败记 failed，下次触发只重试一次（RC-L5）。
    @State private var discussionsFetchingChapter = -1
    @State private var discussionsFetchFailedChapter = -1
    /// Top-3 是否完整、失败段集合与当前 marker 指纹：部分失败不得冒充精确。
    @State private var discussionsCompleteChapter = -1
    @State private var discussionsFailedParagraphs: [Int] = []
    @State private var discussionsMarkerFingerprint = ""
    @State private var discussionsTask: Task<Void, Never>?
    @State private var discussionsGeneration = 0
    @State private var paragraphCommentsTask: Task<Void, Never>?
    @State private var paragraphCommentsGeneration = 0
    @State private var avatarRevision = 0
    @State private var failedDpCardNamespaces: Set<String> = []

    @AppStorage("reader.fontSize") private var fontSize = 19.0
    @AppStorage("reader.lineHeight") private var lineHeight = 1.9
    @AppStorage("reader.theme") private var themeRaw = ReaderTheme.lilac.rawValue
    /// 1.9.129：夜间模式（开关在我的页-显示-主题，AppThemePickerView）。
    @AppStorage("app.nightModeForReader") private var nightModeForReader = false
    /// 1.9.133 第 1 条：夜间改读 app.appearance（dark 档，或 system 档+
    /// 系统深色）&& app.nightModeForReader；口径与 AppThemePickerView /
    /// PanghuReaderApp 的 isNightActive 一致。旧 app.nightMode 由
    /// PanghuReaderApp 启动时迁移为 dark 档后退役，这里不再读它。
    @AppStorage("app.appearance") private var appearanceRaw = "system"
    /// 夜间模式是否正作用在阅读器上：夜间档（或跟随系统且系统深色）生效，
    /// 且阅读器跟随开关开着。
    private var nightModeActive: Bool {
        (appearanceRaw == "dark" || (appearanceRaw == "system" && colorScheme == .dark)) && nightModeForReader
    }

    /// 四期 CSS 叠加层解析（日夜单独样式：夜间生效且 separateNight 时
    /// 用夜间 CSS，否则日间 CSS + @dark 块）。CSS 出错回退底座。
    private var cssResolved: ReaderCSSResolved {
        themeOverlays.resolved(themeRaw: themeRaw, dark: nightModeActive || effectiveIsDark)
    }
    private var cssDark: Bool { nightModeActive || effectiveIsDark }
    /// 标题 CSS 上下文（整体/.text/伪元素/::match 共用）。
    private var titleCSSContext: ReaderCSSContext {
        ReaderCSSContext(
            text: titleForDisplay,
            count: sortedMarkers.first(where: { $0.paragraph == -1 })?.count ?? 0,
            dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            pageMode: turnMode)
    }
    /// 标题 CSS 求值（整体 + .text 部分，.text 优先）。
    private var titleCSSStyle: ReaderCSSStyle {
        let context = titleCSSContext
        var merged = cssResolved.title.resolve(part: nil, context: context, baseFontSize: fontSize)
        let textPart = cssResolved.title.resolve(part: "text", context: context, baseFontSize: fontSize)
        for (key, value) in textPart.values { merged.values[key] = value }
        return merged
    }
    /// 标题 ::match 是否实际命中：命中时高亮标题由
    /// ReaderCSSTitleAdvancedView 绘制，原标题行文字置空防重影。
    private var titleHasMatch: Bool {
        cssResolved.title.hasMatchRules
            && !cssResolved.title.matchStyles(
                basePart: nil, context: titleCSSContext,
                baseFontSize: fontSize).isEmpty
    }
    /// 标题伪元素图片行高：有图才预留（样式 height 或默认 48，
    /// 失败占位同高不改页码）；无图为 0，预留与旧版一致。
    private var titlePseudoImageHeight: CGFloat {
        let sheet = cssResolved.title
        guard sheet.hasPseudoRules else { return 0 }
        for pseudo in ["before", "after"] {
            let style = sheet.resolvePseudo(
                basePart: nil, pseudo: pseudo, context: titleCSSContext,
                baseFontSize: fontSize)
            if style.contentParts.contains(where: {
                if case .image = $0 { return true }
                return false
            }) {
                let height = style.length(
                    "height", baseFontSize: fontSize,
                    viewport: UIScreen.main.bounds.size) ?? 48
                return CGFloat(min(96, max(24, height)))
            }
        }
        return 0
    }
    /// 标题显示文本：CSS content 替换 + ::before/::after 文字拼接，
    /// 只改显示，不改目录/原始数据；伪元素图片走独占行 overlay。
    private var titleDisplayText: String {
        let style = titleCSSStyle
        if style.isHidden { return "" }
        var text = titleForDisplay
        if let content = style.contentText {
            text = content.replacingOccurrences(of: "{{text}}",
                                                with: titleForDisplay)
        }
        let before = style.beforeStyle.contentText ?? ""
        let after = style.afterStyle.contentText ?? ""
        return before + text + after
    }
    @AppStorage("reader.turnMode") private var turnMode = "curl"
    @AppStorage("reader.turnModeVersion") private var turnModeVersion = 0
    /// 需求 4：默认主题/字体改过一次；只迁移仍停留在旧默认值（米黄/系统字体）
    /// 的设备，明确选过其他主题/字体的不动。
    @AppStorage("reader.appearanceDefaultVersion") private var appearanceDefaultVersion = 0
    @AppStorage("reader.firstLineIndent") private var firstLineIndent = 2.0
    @AppStorage("reader.textAlignment") private var textAlignment = "leading"
    @AppStorage("reader.titleScale") private var titleScale = 1.3
    @AppStorage("reader.fontName") private var fontName = "Songti SC"

    private var pageMode: Bool { turnMode != "scroll" }
    @AppStorage("reader.convert") private var convertMode = ""
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = 0.85
    @AppStorage("reader.letterSpacing") private var letterSpacing = 0.0
    @AppStorage("reader.leftPadding") private var leftPadding = 8.0
    @AppStorage("reader.rightPadding") private var rightPadding = 8.0
    @AppStorage("reader.topPadding") private var topPadding = 0.0
    @AppStorage("reader.bottomPadding") private var bottomPadding = 0.0
    @AppStorage("reader.preloadCount") private var preloadCount = ReaderDeliveryDefaults.preloadCount
    @AppStorage("reader.preloadCountVersion") private var preloadCountVersion = 0
    /// 1.9.114：预载触发阈值——读到本章该比例时触发预载管线补位
    /// （默认 75%，50% / 75% / 90% 三档）。只影响触发时机，不影响预载
    /// 章数与顺序；开章那一轮与“缓存后 20 章”手动触发不受阈值影响。
    @AppStorage("reader.preloadThreshold") private var preloadThreshold = ReaderDeliveryDefaults.preloadThreshold

    // MARK: - 屏幕设置（对应设置 → 屏幕）
    @AppStorage("reader.screen.orientation") private var screenOrientation = ReaderOrientation.system.rawValue
    /// 需求 2：背景图平均色在后台算好后 bump 一次，触发 body 重算，
    /// 滚动模式的真玻璃与下次排版的位图卡片即用取样色；该值本身不参与显示。
    @State private var glassTintRevision = 0
    @AppStorage("reader.screen.keepAwake") private var keepScreenAwake = false
    @AppStorage("reader.screen.hideHomeIndicator") private var hideReaderHomeIndicator = false
    @AppStorage("reader.screen.hideStatusBar") private var hideReaderStatusBar = false
    @AppStorage("reader.screen.showBrightness") private var showBrightnessControl = true
    @AppStorage("reader.screen.followSystemBrightness") private var followSystemBrightness = true
    @AppStorage("reader.screen.brightness") private var readerBrightness = 0.65
    @State private var systemBrightness: Double?

    /// 1.9.100：当前自定义主题（themeRaw = "custom:<id>" 时才有），
    /// 被删了返回 nil，theme 回落淡紫（见下）。
    private var customTheme: CustomReaderTheme? {
        guard let id = CustomReaderThemeStore.id(from: themeRaw) else { return nil }
        return customThemes.theme(id: id)
    }

    /// 自定义主题没有背景图：来源成品主题的纹理不带过来，只带六个颜色。
    /// 1.9.129：夜间模式跟随时也不带背景图（纯黑底）。
    private var effectiveBackgroundImageName: String? {
        nightModeActive ? nil : (customTheme == nil ? theme.backgroundImage : nil)
    }

    /// 自定义主题的底色 / 字色 / 明暗 / hex：没自定义主题时就是成品主题的值。
    /// 1.9.129：夜间模式跟随时一律按“夜间”（.dark）取值，背景图也不带过来。
    private var effectiveBackground: Color {
        nightModeActive ? ReaderTheme.dark.background : (customTheme?.backgroundColor ?? theme.background)
    }

    private var effectiveText: Color {
        nightModeActive ? ReaderTheme.dark.text : (customTheme?.textColor ?? theme.text)
    }

    private var effectiveTintBaseColor: Color {
        nightModeActive ? ReaderTheme.dark.tintBaseColor : (customTheme?.backgroundColor ?? theme.tintBaseColor)
    }

    private var effectiveIsDark: Bool {
        nightModeActive ? true : (customTheme?.isDark ?? theme.isDark)
    }

    private var effectiveHex: String {
        customTheme?.background ?? theme.hex
    }

    private var theme: ReaderTheme {
        // 1.9.100：自定义主题只借来源成品主题的身份（纹理分支、明暗分支），
        // 六个颜色全走 palette 里的自定义值；背景图恒为空。
        if let custom = customTheme {
            guard let source = ReaderTheme(rawValue: custom.sourceTheme) else { return .lilac }
            if customBackground, customBackgrounds.image != nil {
                let sampledDark = GlassTintCache.sample(forKey: paletteSampleKey)?.isDark
                    ?? customBackgrounds.isDark
                if source.isDark == sampledDark { return source }
                return sampledDark ? .blackboard : .lilac
            }
            return source
        }
        // themeRaw 指向已被删的自定义主题：静默回落淡紫，不记非法日志
        //（删主题时面板已把 themeRaw 切回来源主题，这里只是兜底）。
        if themeRaw.hasPrefix(CustomReaderThemeStore.themeRawPrefix) { return .lilac }
        // 自定义背景：采样明暗与存储主题不一致时切到同明暗主题，
        // 自定义浅图 + 深色主题、自定义深图 + 浅色主题都保持文字可读。
        if customBackground, customBackgrounds.image != nil {
            let sampledDark = GlassTintCache.sample(forKey: paletteSampleKey)?.isDark
                ?? customBackgrounds.isDark
            if let stored = ReaderTheme(rawValue: themeRaw), stored.isDark == sampledDark {
                return stored
            }
            return sampledDark ? .blackboard : .lilac
        }
        if let stored = ReaderTheme(rawValue: themeRaw) { return stored }
        // TH-L7："auto" 分支已删——全工程无任何处写 "auto"，跟随系统无入口，
        // 留着只是死代码；非法 themeRaw 回落淡紫（需求 4 默认主题）时记一次日志，不再静默回落。
        Self.logInvalidThemeRaw(themeRaw)
        return .lilac
    }

    /// 已记过日志的非法 themeRaw：theme 是高频计算属性，同一非法值只记一次。
    private static var loggedInvalidThemeRaws: Set<String> = []

    private static func logInvalidThemeRaw(_ raw: String) {
        guard !loggedInvalidThemeRaws.contains(raw) else { return }
        loggedInvalidThemeRaws.insert(raw)
        os_log("非法的 reader.theme 值 %{public}@，已回落到淡紫", log: .default, type: .error, raw)
    }

    /// 段评气泡数字：>99 显示 99+（需求 4，三处气泡共用；链接里的原始
    /// count 与 marker.count 本身不变，只改显示）。
    static func dpCountText(_ count: Int) -> String {
        BubbleStyleConfig.current().label(count: count)
    }
    private var chapterTitle: String {
        chapters.indices.contains(index) ? chapters[index].title : book.durChapterTitle
    }

    /// 标题行实际显示的章节名：跨章卷页等待期显示旧章，平时与 chapterTitle 一致。
    private var titleForDisplay: String { displayedChapterTitle ?? chapterTitle }

    /// 段评标记去重并按段落顺序排好，气泡/章末/全部段评都用它，避免重复段落导致顺序乱。
    /// PF-07：结果缓存进盒子——dpMarkers 只在段评回包/清章时变，访问却极频
    ///（curlLayoutBody、plainOffset 每段一次）。盒子用数组 == 做失效判断
    ///（DpMarker 是 Hashable，逐元素比较 O(M) 且常量极小），命中直接返回，
    /// 不再每访问一次就重建 dict + 线性扫 + 排序。
    private var sortedMarkers: [DpMarker] { sortedMarkersBox.markers(for: dpMarkers) }

    /// 段号 → marker / 卡片组 / 讨论：每轮循环只建一次、循环内 O(1) 查（PF-07）。
    /// 注意它们是计算属性，每次访问都重建——调用方每轮只取一次，不要每段取一次。
    private var markerByParagraph: [Int: DpMarker] {
        // sortedMarkers 已规范化；这里仍用合并构建防御任何旧缓存/异常入口，
        // 绝不因重复段号在 Dictionary(uniqueKeysWithValues:) 里 trap。
        Dictionary(
            DpMarker.normalized(sortedMarkers).map { ($0.paragraph, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }
    private var cardsByParagraph: [Int: [DpCard]] {
        Dictionary(grouping: DpCard.normalized(dpCards), by: \.paragraph)
    }
    private var discussionByParagraph: [Int: ParagraphDiscussion] {
        Dictionary(
            ParagraphDiscussion.normalized(discussions).map { ($0.marker.paragraph, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }
    private var progressFraction: Double {
        guard !chapters.isEmpty else { return 0 }
        // PF-06：总字数在 applyContent 时已算好存起来；已读字数用 (NSString).length
        //（UTF-16 长度，O(1)，与 plainOffset 同系），不再对全章段落做两次
        // String.count 字素簇计数求和。
        let chars = cachedTotalChars
        var read = 0
        for paragraph in paragraphs.prefix(topParagraph) {
            read += (paragraph as NSString).length
        }
        let chapterRatio = chars > 0 ? Double(read) / Double(chars) : 0
        return min(1, (Double(index) + chapterRatio) / Double(chapters.count))
    }

    var body: some View {
        ZStack(alignment: .top) {
            ReaderBackgroundView(
                nightModeActive: nightModeActive,
                customImage: customBackground ? customBackgrounds.image : nil,
                palette: palette,
                isKraftTheme: customTheme == nil && theme == .kraft,
                isLandscapeTheme: theme == .landscape,
                backgroundImageName: effectiveBackgroundImageName,
                effectiveBackground: effectiveBackground,
                backgroundID: "\(themeRaw)-\(customBackground)-\(customBackgrounds.stableKey)",
                taskID: readerBackgroundKey,
                onBackgroundTask: {
                    // PF-35：背景出现/切换时即在后台解码 + 下采样进缓存，
                    // 后续排版直接取位图；首帧仍用原图，不等解码。
                    warmCurrentBackgroundBitmap()
                    // 需求 2：玻璃 tint / 位图卡片取样色在后台算好进缓存，算好后
                    // bump glassTintRevision 刷新一次；未算好前各处用 theme.background 兜底。
                    if let image = readerBackgroundImage {
                        GlassTintCache.warmSample(
                            for: image, key: paletteSampleKey,
                            fallback: UIColor(effectiveBackground),
                            mode: backgroundSampleMode,
                            viewportAspect: UIScreen.main.bounds.width / max(1, UIScreen.main.bounds.height)
                        ) {
                            glassTintRevision += 1
                        }
                    }
                }
            )
            Group {
                if turnMode != "scroll" {
                    curlPager.id(styleRevision)
                } else if seamlessActive {
                    seamlessContent
                } else {
                    content
                }
            }
                .ignoresSafeArea()
                .opacity(isContentDimmed ? 0.9 : 1)
                .animation(.easeInOut(duration: 0.18), value: isContentDimmed)
                .overlay(alignment: .top) {
                    if let syncBanner {
                        Text(syncBanner)
                            .font(.caption)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                            .padding(.top, 8)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: syncBanner)

            if showBrightnessControl, !followSystemBrightness {
                ReaderBrightnessStrip(palette: palette)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.leading, 2)
                    .zIndex(1)
            }

            if showChrome {
                ReaderTopBar(
                    bookName: book.name,
                    subtitle: chapters.isEmpty ? chapterTitle : "\(showingCache ? "离线 · " : "")\(chapterTitle) · \(index + 1)/\(chapters.count)",
                    palette: palette,
                    showDpEntry: interactionMarkers && (provider?.hasNativeComments == true || !dpMarkers.isEmpty || !dpCards.isEmpty),
                    showDiscussEntry: interactionChapter && (!dpMarkers.isEmpty || !dpCards.isEmpty),
                    ttsSpeaking: tts.speaking,
                    showCacheEntry: localFileBook == nil,
                    supportsSourceLines: provider?.supportsSourceLines == true,
                    sourceLines: sourceLines,
                    showWebEntry: provider?.readerWebURL() != nil,
                    showSearch: $showSearch,
                    showAppearance: $showAppearance,
                    showSettings: $showSettings,
                    showDpSheet: $showDpSheet,
                    showDiscussSheet: $showDiscussSheet,
                    showNotes: $showNotes,
                    showTTS: $showTTS,
                    lineTitle: { lineTitle($0) },
                    onBookmark: { Task { await addBookmark() } },
                    isBookmarked: bookmarkedPages.contains("\(index)-\(topParagraph)"),
                    onStartTTS: { startTTS() },
                    onCache: { Task { await cacheNextChapters(count: 20) } },
                    onFindSources: { Task { await findSources() } },
                    onToggleConvert: { toggleConvert() },
                    onRefreshLinesManual: { Task { await refreshSourceLines(manual: true) } },
                    onSwitchLine: { line in Task { await switchLine(line) } },
                    onOpenWeb: { openWebReader() }
                )
                    .frame(maxWidth: .infinity, alignment: .top)
                    .safeAreaPadding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(3)
            }

            if showChrome {
                VStack {
                    Spacer()
                    ReaderBottomBar(
                        pageText: turnMode == "scroll" ? scrollCharPositionText : "\(displayedPage)/\(max(1, chapterPageCount))",
                        progressValue: menuProgressMode == "chapter" ? chapterProgressFraction : progressFraction,
                        progressPercentText: progressPercentText,
                        palette: palette,
                        index: index,
                        chapterCount: chapters.count,
                        showTOC: $showTOC,
                        showAppearance: $showAppearance,
                        showSettings: $showSettings,
                        onPrevChapter: {
                            // 1.9.133 13b：底部菜单「上一章」也落上一章最后一页。
                            // 1.9.135：点按即时反馈——同步置轻量态（loadingTarget + loading，
                            // 旧章轻 dim 0.9），不等 loadChapter 的 Task 排到主线程；
                            // 同步作废当次排版预热（prewarmGeneration +1），换章优先。
                            prewarmGeneration += 1
                            loadingTarget = index - 1
                            loading = true
                            Task { await loadChapter(index - 1, startAtEnd: true) }
                        },
                        onNextChapter: {
                            // 1.9.135：点按即时反馈——同步置轻量态（loadingTarget + loading，
                            // 旧章轻 dim 0.9），不等 loadChapter 的 Task 排到主线程；
                            // 同步作废当次排版预热（prewarmGeneration +1），换章优先。
                            prewarmGeneration += 1
                            loadingTarget = index + 1
                            loading = true
                            Task { await loadChapter(index + 1) }
                        }
                    )
                }
                .safeAreaPadding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(3)
            }

            if !showChrome {
                // 1.9.129：左上角标题行恢复（1.9.95 的做法）——无框返回箭头 +
                // 章节名（第 1 页大标题、其他页小标题，二选一，互斥）；
                // 两种模式共用；菜单打开时整行隐藏，走 topBar。
                ReaderChapterTitleRow(
                    hasTitle: chapterTitleRowHasTitle,
                    bigVisible: bigChapterTitleVisible,
                    smallVisible: smallChapterTitleVisible,
                    titleText: titleHasMatch && bigChapterTitleVisible
                        ? "" : titleDisplayText,
                    displayedTitleOpacity: displayedTitleOpacity,
                    palette: palette,
                    themeBackgroundColor: theme.background,
                    isScrollMode: turnMode == "scroll",
                    titleMarker: interactionMarkers ? sortedMarkers.first(where: { $0.paragraph == -1 }) : nil,
                    titleFont: bodyFont(size: fontSize * titleScale),
                    cssStyle: titleCSSStyle,
                    onOpenDpPanel: { openDpPanel($0) },
                    onLastDpTap: { lastDPTap = Date() }
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: chapterTitleRowAlignment)
                    .safeAreaPadding(.top, 2)
                    .zIndex(3)
                // 五期标题高级面：::match 高亮标题 + 伪元素图片独占行。
                // 独立 struct overlay，不进 ReaderView body 类型链；
                // 图片行高已计入 bigTitleReserve，失败占位不改页码。
                if bigChapterTitleVisible
                    && (titleHasMatch || titlePseudoImageHeight > 0) {
                    ReaderCSSTitleAdvancedView(
                        titleText: titleDisplayText,
                        sheet: cssResolved.title,
                        context: titleCSSContext,
                        fontSize: CGFloat(fontSize * titleScale),
                        baseColor: UIColor(palette.titleText),
                        imageHeight: titlePseudoImageHeight,
                        showTitle: titleHasMatch
                    )
                    .opacity(displayedTitleOpacity)
                    .padding(.leading, chapterTitleRowAlignment == .topLeading
                             ? leftPadding + 18 : 0)
                    .padding(.trailing, chapterTitleRowAlignment == .topTrailing
                             ? rightPadding + 10 : 0)
                    .padding(.top, titleHasMatch
                             ? 4 : ceil(bigTitleLineHeight) + 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: chapterTitleRowAlignment)
                    .safeAreaPadding(.top, 2)
                    .zIndex(3)
                }
                if showPageHUD {
                    ReaderHUDView(text: pageHUDText, color: palette.footerText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hudBottomAlignment(pageHUDAlign))
                        .safeAreaPadding(.bottom, 2)
                        .allowsHitTesting(false)
                        .zIndex(2)
                }
                if showPercentHUD {
                    ReaderHUDView(text: progressPercentText, color: palette.footerText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hudBottomAlignment(percentHUDAlign))
                        .safeAreaPadding(.bottom, 2)
                        .allowsHitTesting(false)
                        .zIndex(2)
                }
            }

            if boundaryLoadTarget != nil {
                // PF-40：边界翻页等待期给一个轻量 loading（底部进度条），
                // 避免用户以为卡死；正文加载本身已有 loading 0.35 透明度。
                ProgressView()
                    .tint(palette.text.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .safeAreaPadding(.bottom, 8)
                    .allowsHitTesting(false)
                    .zIndex(2)
            }

            // 顶部不再叠三点：卷页首开只留中间占位（curlLayoutPlaceholder），
            // 滚动首开无指示，避免空白页上下两处三点。
            if let error, paragraphs.isEmpty {
                ErrorState(message: error) { Task { await loadChapters() } }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showChrome)
        .navigationBarBackButtonHidden(true)
        // 1.9.140：随老打开方式一起恢复 PopGestureGuard——阅读期间全程
        // 关掉系统左缘滑回（interactive pop），右滑是回上一章，不是退出
        // 阅读；退出只走左上角箭头 / 顶栏箭头。
        .background(PopGestureGuard())
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(hideReaderStatusBar && !showChrome)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { oldSize, newSize in
            onReaderSizeChange(from: oldSize, to: newSize)
        }
        .task {
            ensureProvider()
            // 1.9.133 15：本地也自动测（本地测速已改并发，不再串行阻塞）。
            guard let provider, provider.supportsSourceLines else { return }
            // 1.9.133 14C：开读测速暂缓到首章上屏后，别和 zoom 动画抢主线程；
            // 首章一直没上屏时本任务随视图消失取消，不常驻空转。
            while !Task.isCancelled, loadedIndex == nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled else { return }
            await refreshSourceLines()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3600_000_000_000)
                guard !Task.isCancelled else { return }
                await refreshSourceLines()
            }
        }
        .onChange(of: lineNotice) { value in
            guard let value else { return }
            notice = value
            lineNotice = nil
        }
        .onAppear {
            // 1.2.1 曾把翻页方式强制成滚动；这里只迁移一次，恢复卷页动画。
            if turnModeVersion < 2 {
                turnMode = "curl"
                turnModeVersion = 2
            }
            // 1.9.152 孤岛口径：严格交付默认开，老设备存量 false 一次性
            // 迁移为 true，之后用户在设置里关掉不再被改回。
            if commentsWaitAllVersion < 1 {
                commentsWaitAll = true
                commentsWaitAllVersion = 1
            }
            // 1.9.167 阶段0：预加载窗口 5→2 一次性迁移（下章+上章足够
            // 切章常驻，5 章全量评论/面板与当前章抢同一通道是卡顿来源）。
            // 迁移后主人可在设置里改回，不再被改。
            if preloadCountVersion < 1 {
                if preloadCount > ReaderDeliveryDefaults.preloadCountCap {
                    preloadCount = ReaderDeliveryDefaults.preloadCountCap
                }
                preloadCountVersion = 1
            }
            // 需求 4：默认主题改淡紫、默认字体改宋体；只迁移一次，且只动
            // 仍停留在旧默认值（米黄 / 系统字体）的设备，明确选过其他
            // 主题/字体的不动；改完可在设置里随时换回。
            if appearanceDefaultVersion < 1 {
                if themeRaw == ReaderTheme.paper.rawValue { themeRaw = ReaderTheme.lilac.rawValue }
                if fontName.isEmpty { fontName = "Songti SC" }
                appearanceDefaultVersion = 1
            }
            // TH-L16：先记下进入前的方向掩码，再应用阅读器方向；
            // 退出时 restoreOrientation 恢复它，而不是强制回竖屏。
            ReaderScreenController.shared.recordEntryMask()
            applyScreenSettings()
            // TH-L6：自定义背景文件丢失/损坏时标志仍为 true，会显示纸面主题、
            // 面板里却亮着“自定义”选中态——文件不在了就把标志复位回主题背景。
            if customBackground, customBackgrounds.image == nil {
                customBackground = false
            }
        }
        .onChange(of: readerBrightness) { _ in applyScreenBrightness() }
        .onChange(of: followSystemBrightness) { _ in applyScreenBrightness() }
        .onChange(of: showBrightnessControl) { _ in applyScreenBrightness() }
        .onChange(of: showAppearance) { presented in
            // 外观面板打开瞬间存排版快照和滚动锚点，关闭时靠它判断有没有真改动。
            if presented {
                appearanceKeySnapshot = appearanceLayoutKey
                appearanceBackgroundSnapshot = readerBackgroundKey
                appearanceColorSnapshot = commentColorKey
                appearanceScrollAnchor = topParagraph
                appearanceScrollPoint = scrollPosition.point
            }
        }
        .onChange(of: showSettings) { presented in
            if presented {
                screenLayoutKeySnapshot = screenLayoutKey
            }
        }
        .onChange(of: cancelBoundaryRequest) { _ in
            // 问题 2-1：跨章加载失败/取消后，显示标题回到当前章节，不残留新章标题。
            restoreDisplayedTitleAfterCancelledBoundary()
        }
        .onChange(of: dpLayoutFingerprint) { _ in
            if turnMode == "scroll" { refreshPageStats() }
            prefetchHotAvatars()
        }
        .onChange(of: interactionGateKey) { _ in
            handleInteractionGateChange()
        }
        .onChange(of: palette.signature) { _ in
            // 背景/平均色变化后按新参考色重新清洗后端卡图。
            if !dpCards.isEmpty { loadDpCardImages() }
        }
        .task {
            ensureProvider()
            // 1.9.135：后端模式进阅读器就同步一份书源密钥到 APP 本地
            // （2.0.18 新端点），面板直拉要用；与 loadChapters 并行跑，
            // 不阻塞开读。本地模式没有这一步。
            if let backend = provider as? BackendReaderDataProvider {
                Task { await backend.ensureSourceKey() }
            }
            guard provider != nil else {
                error = "未登录或后端未连接"
                loading = false
                return
            }
            await loadChapters()
            startProgressStream()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { return }
                if scenePhase == .active {
                    readSeconds += 30
                    if readSeconds >= 60 { flushReadingTime() }
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                saveProgress(force: true)
                flushReadingTime()
                // 1.9.156：切后台/锁屏预加载继续跑，申请后台运行时间。
                if preloadTask != nil { PreloadBackgroundKeeper.shared.begin() }
            } else {
                if !stream.isRunning { startProgressStream() }
                // 热评三档快速重试用完后，回前台低频兜底补拉一次。
                maybeHotFallback(minInterval: 15)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .phProgressRejected)) { note in
            guard let progress = note.object as? Progress, progress.bookUrl == book.bookUrl else { return }
            applyRejectedProgress(progress)
        }
        // 自动重登成功：当前章热评/markers 未齐立刻重触发差集补拉，
        // 快速重试档位清零重跑（登录失效期间的失败不占档位）。
        .onReceive(NotificationCenter.default.publisher(for: .panghuDidRelogin)) { _ in
            retriggerCurrentChapterHotDiff(resetRetry: true, forceMarkers: true)
        }
        .onDisappear {
            stream.stop()
            pollTask?.cancel()
            // 1.9.156：退出阅读器预加载不取消，后台继续跑完整窗
            // （正文+气泡+热评+本章说+卡片图+排版+面板首页）。
            if preloadTask != nil { PreloadBackgroundKeeper.shared.begin() }
            dpFetchTask?.cancel()
            hotPrefetchTask?.cancel()
            chapterInteractionTask?.cancel()
            dpRefreshTask?.cancel()
            dpCardImagesTask?.cancel()
            openProgressTask?.cancel()
            // 1.9.95：退出阅读器时取消热评 30 秒重试，退出后不再补拉。
            discussionsRetryTask?.cancel()
            // PF-36：退出阅读器时取消待处理的顶段节流刷新任务。
            topParagraphFlushTask?.cancel()
            // 二期：退出阅读器取消邻章装配任务，不后台空转。
            for task in sectionTasks.values { task.cancel() }
            sectionTasks = [:]
            sectionTopFlushTask?.cancel()
            tts.stop()
            // 1.9.133 14C：快照写盘与方向/亮度恢复挪到 pop 动画（约 0.35 秒）
            // 结束后再执行，pop 期间只做轻量取消；写的是消失瞬间的状态，
            // 视图已走也不影响落盘。
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                saveProgress(force: true)
                flushReadingTime()
                restoreScreenSettings()
            }
        }
        // 二期：无缝/保留已读开关或翻页模式变化时重建驻留窗口；
        // 关开关清窗口回退旧换章，开开关以当前章为中心重新接章。
        .onChange(of: seamlessReading) { _ in resetSeamlessSections() }
        .onChange(of: keepReadSections) { _ in
            if seamlessReading {
                sections = ReaderSectionStore.evict(
                    sections, current: index, keepRead: keepReadSections)
                ensureNeighborSections()
            }
        }
        .onChange(of: turnMode) { _ in resetSeamlessSections() }
        // 1.9.141 拆阅读器阶段 1：12 个 sheet + alert 摘到 ReaderSheetsModifier
        // （ReaderSheets.swift），body 只挂一层，不再逐层包进 body 类型。
        .modifier(ReaderSheetsModifier(
            showTOC: $showTOC,
            showTTS: $showTTS,
            showSettings: $showSettings,
            showAppearance: $showAppearance,
            showSearch: $showSearch,
            showSourceSwitch: $showSourceSwitch,
            showDiscussSheet: $showDiscussSheet,
            showDpSheet: $showDpSheet,
            showAllCommentsSheet: $showAllCommentsSheet,
            dpPanelTarget: $dpPanelTarget,
            showNotes: $showNotes,
            showQuickNote: $showQuickNote,
            notice: $notice,
            chapters: chapters,
            index: index,
            palette: palette,
            tts: tts,
            paragraphs: paragraphs,
            sourceCandidates: sourceCandidates,
            sourceLoading: sourceLoading,
            provider: provider,
            book: book,
            sortedMarkers: (interactionMarkers || interactionChapter) ? sortedMarkers : [],
            chapterTitle: chapterTitle,
            dpCards: interactionMarkers ? dpCards : [],
            discussions: (interactionHot || interactionChapter) ? discussions : [],
            theme: theme,
            discussionsCompleteChapter: discussionsCompleteChapter,
            discussionsFailedParagraphs: discussionsFailedParagraphs,
            authorNote: interactionAuthor && chapterInteractionChapter == index ? chapterInteractionResult.authorNote : nil,
            authorNoteComments: interactionAuthor && chapterInteractionChapter == index
                ? (chapterInteractionResult.authorNoteComments?.comments ?? []) : [],
            dpFocus: dpFocus,
            dpPanelQuote: dpPanelQuote,
            topParagraph: topParagraph,
            quickQuote: quickQuote,
            onRefreshTOC: { await refreshTOCUserInitiated() },
            onSelectChapter: { target in Task { await loadChapter(target) } },
            onApplyScreenSettings: { applyScreenSettingsFromPanel() },
            onApplyAppearance: { applyAppearanceIfChanged() },
            onSearchSelect: { restoreTarget = $0 },
            onSelectSource: { candidate in Task { await switchTo(candidate) } },
            onRetryDiscuss: { fetchChapterComments(sortedMarkers, force: true) }
        ))
        .onChange(of: tts.currentParagraphIndex) { _, target in
            // 跟读：读到哪段，阅读器就跟到哪段。scroll 模式走 onChange 里的
            // scrollTo，卷页模式走 restoreTarget 的 task 定位页码，两边同一口。
            guard tts.speaking, tts.followReading, let target else { return }
            restoreTarget = target
        }
        .onChange(of: tts.chapterFinishedToken) { _ in
            // 连续朗读：本章读完，自动进下一章继续读。
            // 续读代次防中途被停：加载期间用户点了停止就不重启；
            // 加载失败没换章也不重读刚读完的章。
            guard index + 1 < chapters.count else { return }
            let fromIndex = index
            let generation = tts.generation
            // 二期：无缝流里下一章已驻留就直接晋升续读，不重载整章；
            // 未驻留/未就绪回退 loadChapter 旧路径。
            if seamlessReading,
               let next = sections.first(where: { $0.chapterIndex == fromIndex + 1 }),
               next.state == .ready {
                promoteSection(chapter: fromIndex + 1, paragraph: 0)
                guard tts.generation == generation, index == fromIndex + 1 else { return }
                topParagraph = 0
                startTTS()
                return
            }
            Task {
                await loadChapter(fromIndex + 1)
                guard tts.generation == generation, index == fromIndex + 1 else { return }
                startTTS()
            }
        }
    }

    @MainActor
    private func ensureProvider() {
        guard provider == nil else { return }
        if let localFileBook {
            let local = LocalFileReaderDataProvider(localBook: localFileBook)
            provider = local
            book = local.book
        } else if let localBook {
            let local = LocalReaderDataProvider(localBook: localBook)
            provider = local
            book = local.book
        } else if let client = session.client {
            provider = BackendReaderDataProvider(book: book, client: client)
        }
    }

    // MARK: - 屏幕设置

    private func applyScreenSettings() {
        ReaderScreenController.shared.applyOrientation(screenOrientation)
        ReaderScreenController.shared.setHomeIndicator(hidden: hideReaderHomeIndicator)
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        applyScreenBrightness()
    }

    /// 屏幕设置里真正会影响排版几何的只有两项：屏幕方向（窗口尺寸变）和
    /// 状态栏显隐（状态栏占安全区顶部，分页的 topInset 取 max(上边距, 安全区顶部)）。
    /// 常亮、小横条、亮度都不参与正文排版，不纳入这个 key。
    private var screenLayoutKey: String {
        "\(screenOrientation)|\(hideReaderStatusBar)"
    }

    /// 设置面板的生效入口：面板内点「完成」先走 onApply、下滑关闭只走 onDismiss，
    /// 两处都调这里，靠快照 key 去重，同一组设置只重排一次。
    /// 屏幕设置本身每次都应用（方向/小横条/亮度，幂等无副作用）；
    /// 只有方向/状态栏变了才重建分页器并按页首锚点恢复，其余情况关面板位置不动。
    private func applyScreenSettingsFromPanel() {
        applyScreenSettings()
        let key = screenLayoutKey
        guard key != screenLayoutKeySnapshot else { return }
        screenLayoutKeySnapshot = key
        styleRevision += 1
        curlLayoutPrepareBox.attemptedKey = nil
        refreshPageStats()
        scheduleCurlLayoutPrepare()
        resetCurlAnchorForReflow()
    }

    private func applyScreenBrightness() {
        if showBrightnessControl, !followSystemBrightness {
            if systemBrightness == nil { systemBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = CGFloat(min(1, max(0.01, readerBrightness)))
        } else if let original = systemBrightness {
            UIScreen.main.brightness = original
            systemBrightness = nil
        }
    }

    private func restoreScreenSettings() {
        ReaderScreenController.shared.restoreOrientation()
        ReaderScreenController.shared.setHomeIndicator(hidden: false)
        UIApplication.shared.isIdleTimerDisabled = false
        if let original = systemBrightness {
            UIScreen.main.brightness = original
        }
        systemBrightness = nil
    }

    // MARK: - 仿真卷页

    /// 与 curlPager 完全相同的分页配置（边距、标题预留、背景、字号行距……）：
    /// 滚动模式的页码统计必须用同一份配置，否则页码是按假想几何算的。
    /// 卷页分页配置（1.9.96）：标题进正文流——title 传进 config，
    /// makeAttributed 按它把标题排成粗体大字行；不再给浮层预留高度。
    /// title 参数化：正式排版传当前章标题，预热传目标章标题，两边
    /// 配置必须同一口径，预热 key 才能与正式排版对上。
    private func curlLayoutConfig(title: String) -> CurlPageConfig {
        // 上下左右边距全部独立，并且都是相对屏幕物理边缘的绝对值：
        // 0 = 贴边，100 = 离边 100pt。
        let topInset = max(CGFloat(topPadding), windowSafeAreaInsets.top)
        // 页码/百分比 HUD 浮在底部安全区上方；分页时要把这块也预留出来，
        // 再加 2pt 给字体 descender，避免最后一行被裁或跟 HUD 重叠。
        let hudBottomReserve: CGFloat = (showPageHUD || showPercentHUD) ? 20 : 0
        let bottomInset = max(CGFloat(bottomPadding), windowSafeAreaInsets.bottom) + hudBottomReserve + 2
        var config = CurlPageConfig(
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphSpacing: paragraphSpacing,
            firstLineIndent: firstLineIndent,
            alignment: textAlignment,
            fontName: fontName,
            letterSpacing: letterSpacing,
            theme: theme,
            textInsets: UIEdgeInsets(top: topInset, left: leftPadding, bottom: bottomInset, right: rightPadding),
            title: title,
            titleFontSize: fontSize * titleScale,
            // 1.9.129：恢复 1.9.95 的浮层标题预留——标题已移出正文流，
            // 第一页正文整体下移、少排对应行数，不与浮层大标题重叠。
            firstPageTitleReserve: title.isEmpty ? 0 : bigTitleReserve,
            backgroundImage: readerBackgroundImage,
            backgroundDim: readerBackgroundDim,
            backgroundKey: readerBackgroundKey,
            palette: palette
        )
        config.bubble = bubbleConfig
        config.hotTemplate = hotTemplate
        config.css = cssResolved
        config.cssDark = cssDark
        config.cssPageMode = turnMode
        // 阶段2 主线程快照（孤岛口径）：后台分页不碰 UIScreen.main /
        // GlassTintCache，scale、viewport、气泡取样底色在这里冻进
        // config，layoutOffMain/cachedLayout 只读快照。
        config.snapshotScale = UIScreen.main.scale
        config.snapshotViewport = UIScreen.main.bounds.size
        config.snapshotArtFill = config.artFill
        return config
    }

    /// 与 curlPager 完全相同的分页尺寸：用分页控制器实际量到的页高，
    /// 还没量到时退回屏幕尺寸。
    /// 1.9.106：iPad 上正文列宽封顶 680pt——CurlChapterLayout.horizontalOffset
    /// 已把分页宽与页面实际宽的差平均分到左右，点按换算同口径，正文自动居中；
    /// iPhone 不封顶。分页键里含尺寸，iPad 首开按封顶宽重排一次。
    private func curlLayoutSize(config: CurlPageConfig) -> CGSize {
        let screen = UIScreen.main.bounds.size
        let availableWidth = (curlViewSize.width > 1 ? curlViewSize.width : screen.width) - config.textInsets.left - config.textInsets.right
        var textWidth = max(120, availableWidth)
        if iPadLayout.isPad { textWidth = min(textWidth, iPadLayout.maxReadingTextWidth) }
        return CGSize(
            width: textWidth,
            // 用分页控制器实际量到的页高来分页。
            height: max(160, (curlViewSize.height > 1 ? curlViewSize.height : screen.height) - config.textInsets.top - config.textInsets.bottom)
        )
    }

    /// 与 curlPager 完全相同的分页正文（1.9.129：标题已移出正文流）：段落文本 +
    /// CARD 标记（热评卡/图卡/章末 Top-3 的位图附件）。评论材料只来自
    /// 排版快照（layoutExtrasSnapshot）；1.9.135 起评论到达后防抖写回快照
    /// （refreshLayoutExtrasSnapshotIfChanged），指纹变了才重算一次。
    /// PF-06：结果缓存——指纹命中时直接返回，不再逐段拼全文、逐 UTF-16
    /// 建 paragraphMap；指纹见 layoutBodyFingerprint。
    /// textHash 随正文只算一次，供分页键复用（PF-39），不再每次全文 SHA-256。
    /// 盒子 key = 纯正文指纹 + 快照指纹：同章重开、盘上评论变了也要按
    /// 新快照重排；只用纯正文指纹会命中旧 body（旧卡片/旧 Top-3）。
    /// body 拼装结果的类型别名（peek 与 async 构建共用）。
    private typealias CurlLayoutBody = (text: String, paragraphMap: [Int], cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, textHash: String)

    /// 只读 peek（阶段2，孤岛口径）：body 求值/plainOffset/页码统计
    /// 只查已拼好的 body 缓存，未命中返回 nil 占位/近似，绝不在
    /// body 里同步拼全文、渲卡。拼装只发生在交付/备包的 async 路径。
    private func cachedCurlLayoutBody(size: CGSize) -> CurlLayoutBody? {
        let key = layoutBodyFingerprint(size: size) + "|" + layoutExtrasSnapshotFingerprint
        guard layoutBodyCacheBox.key == key else { return nil }
        return layoutBodyCacheBox.body
    }

    /// async 拼 body（交付/备包任务里跑）：逐卡预渲并 yield 让帧
    /// （见 buildChapterLayoutBodyAsync），拼好填盒子供 body 只读。
    /// 期间章节/快照变了不写盒子，防旧 body 顶掉新章缓存。
    private func curlLayoutBodyAsync(size: CGSize) async -> CurlLayoutBody {
        if let cached = cachedCurlLayoutBody(size: size) { return cached }
        let key = layoutBodyFingerprint(size: size) + "|" + layoutExtrasSnapshotFingerprint
        let chapter = index
        let built = await buildChapterLayoutBodyAsync(
            paragraphs: paragraphs,
            title: chapterTitle,
            markers: layoutExtrasSnapshot.markers,
            cards: layoutExtrasSnapshot.cards,
            discussions: layoutExtrasSnapshot.discussions,
            top3Markers: layoutExtrasSnapshot.top3Markers,
            top3Discussions: layoutExtrasSnapshot.top3Discussions,
            top3State: layoutExtrasSnapshot.top3State,
            sourceImages: layoutExtrasSnapshot.cardImages,
            cardWidth: max(140, size.width),
            chapter: chapter
        )
        let result: CurlLayoutBody = (built.text, built.paragraphMap, built.cardImages, built.cardWidth, built.cardIdentities, built.cardsPending, CurlLayoutDiskCache.sha256Hex(built.text))
        if chapter == index,
           key == layoutBodyFingerprint(size: size) + "|" + layoutExtrasSnapshotFingerprint {
            layoutBodyCacheBox.key = key
            layoutBodyCacheBox.body = result
        }
        return result
    }

    /// 当前章排版准备的去重 key：正文/快照/开关/尺寸/样式任一变
    /// 都是新一轮准备；同 key 在途不重复触发（body 高频求值防抖）。
    private func curlLayoutPrepareKey(size: CGSize) -> String {
        [book.bookUrl, String(index), layoutBodyFingerprint(size: size),
         layoutExtrasSnapshotFingerprint, interactionGateKey,
         String(styleRevision)].joined(separator: "|")
    }

    /// body 未命中时触发后台准备（只登记盒子 + 起任务，不写 @State，
    /// 可在 body 求值里调用）：拼 body/渲卡逐卡 yield、分页走
    /// layoutOffMain 后台串行队列，算完 prepareCurrentChapterLayout
    /// 写 lastCurlLayout 并 bump reflow，body 下一帧命中缓存换真包。
    /// 同 key 已试过且仍未命中（异常兜底）不再连环触发，等指纹变化。
    private func scheduleCurlLayoutPrepare() {
        guard turnMode != "scroll", !paragraphs.isEmpty,
              curlViewSize.width > 1, curlViewSize.height > 1 else { return }
        let size = curlLayoutSize(config: curlLayoutConfig(title: chapterTitle))
        let key = curlLayoutPrepareKey(size: size)
        guard curlLayoutPrepareBox.inFlightKey != key,
              curlLayoutPrepareBox.attemptedKey != key else { return }
        curlLayoutPrepareBox.inFlightKey = key
        curlLayoutPrepareBox.task = Task {
            await prepareCurrentChapterLayout()
            if curlLayoutPrepareBox.inFlightKey == key {
                curlLayoutPrepareBox.inFlightKey = nil
                // 1.9.171：准备没产出本章 layout（尺寸未到/早退）就
                // 清 attemptedKey，允许占位页重试触发，不永久卡占位。
                curlLayoutPrepareBox.attemptedKey =
                    lastCurlLayoutChapter == index ? key : nil
            }
            // 占位卡图在排版在途时渲完：收尾后补一次同高替换刷新。
            if cardArtRefreshBox.pendingChapters.remove(index) != nil {
                curlLayoutPrepareBox.attemptedKey = nil
                scheduleCurlLayoutPrepare()
            }
        }
    }

    /// 交付任务里预备当前章排版包（async，孤岛口径）：拼 body 只
    /// 查卡图内存缓存/同高占位（后台渲），分页走 layoutOffMain 算，
    /// SwiftUI body 只读 cachedLayout/lastCurlLayout。尺寸还没量到
    /// 时跳过，body 占位等尺寸到达后 scheduleCurlLayoutPrepare
    /// 后台补算，不同步兜底分页。
    private func prepareCurrentChapterLayout() async {
        guard turnMode != "scroll", !paragraphs.isEmpty,
              curlViewSize.width > 1, curlViewSize.height > 1 else { return }
        let chapter = index
        let bookUrl = book.bookUrl
        let baseConfig = curlLayoutConfig(title: chapterTitle)
        let size = curlLayoutSize(config: baseConfig)
        let body = await curlLayoutBodyAsync(size: size)
        guard chapter == index, bookUrl == book.bookUrl, !Task.isCancelled else { return }
        let config = configWithCards(
            baseConfig,
            cardImages: body.cardImages, cardWidth: body.cardWidth,
            cardIdentities: body.cardIdentities, cardsPending: body.cardsPending,
            top3Paragraph: paragraphs.count
        )
        let layout = await CurlPaginator.layoutOffMain(
            text: body.text, size: size, config: config,
            paragraphMap: body.paragraphMap, textHash: body.textHash,
            priority: true)
        guard chapter == index, bookUrl == book.bookUrl, !Task.isCancelled else { return }
        lastCurlLayout = layout
        lastCurlLayoutChapter = chapter
        pageStarts = layout.pages.map(\.start)
        chapterPageCount = max(1, layout.pages.count)
        chapterPage = min(chapterPage, chapterPageCount)
        curlReflowRevision += 1
    }

    /// 四组开关变化的生效入口：快照按新门控重拼（绕过整包冻结，
    /// 关掉的组立刻消失）、后台重排、页码统计刷新；新打开的组
    /// 立刻补拉（段评回填/热评/作者说各走自己的组）。
    private func handleInteractionGateChange() {
        curlLayoutPrepareBox.attemptedKey = nil
        layoutExtrasSnapshot = liveLayoutExtrasSnapshot(chapter: index)
        curlReflowRevision += 1
        refreshPageStats()
        scheduleCurlLayoutPrepare()
        if needsMarkers {
            refreshParagraphComments()
        }
        if interactionAuthor, provider?.supportsChapterInteraction == true {
            startChapterInteractionPrefetch(for: index)
        }
        prefetchHotAvatars()
    }

    /// DpCard 与热评同段优先级：有原生热评时本地渲染卡优先，图卡让位
    /// （后端模式与本地模式一致，图卡的白底不再出现）；无热评时图卡兜底——
    /// 面板未到、401 失败、本就无热评都走这里，卡片不会直接消失。
    /// hot 必须由调用方按当前章的 discussions 传入：prewarm 用的是目标章
    /// 的 discussions，不得用本章 state。滚动/卷页/prewarm/plainOffset 共用。
    private func shouldShowHot(paragraph: Int, cards: [DpCard], hot: DpComment?) -> Bool {
        if hot != nil { return true }
        if cards.isEmpty { return true }
        return cards.allSatisfy {
            failedDpCardNamespaces.contains(
                DpCardImageLoader.namespace(card: $0, provider: provider)
            )
        }
    }

    /// 章节级「本章讨论」图卡：后端把整章讨论渲染成一张图挂在末段（首行之前
    /// 的则段号 -1）；章末已有原生 Top-3 本章说卡，这张图卡是重复的，必须去掉，
    /// 只留 Top-3。识别两条，任一命中即章节卡：alt 带「本章讨论」；或原图含
    /// 绿徽标（DpCardImageStore 的分类，load 时对原图算好、重映射前）。
    /// -1 的卡本来就不进版（滚动/卷页/prewarm/plainOffset 四处循环都只走
    /// 0..<段数），这里防的是挂在真实段号（末段）上的那张。
    /// 插图/段级神评图卡不受影响：插图没有绿徽标，神评是红徽标。
    private func isChapterDiscussionCard(_ card: DpCard) -> Bool {
        if card.alt.localizedCaseInsensitiveContains("本章讨论") { return true }
        let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
        return DpCardImageStore.shared.isChapterDiscussionCard(namespace: namespace) ?? false
    }

    /// 去掉章节级讨论图卡后的段卡片：滚动模式段后图卡/热评卡共用同一口径；
    /// shouldShowHot 也必须传过滤后的卡片，否则只剩章节卡的段会被当成
    /// “有图卡兜底”，本地热评卡出不来。
    private func visibleCards(for paragraph: Int, from cards: [DpCard]? = nil) -> [DpCard] {
        let all = cards ?? (cardsByParagraph[paragraph] ?? [])
        return all.filter { !isChapterDiscussionCard($0) }
    }

    private func layoutBodyFingerprint(size: CGSize) -> String {
        // 排版指纹（1.9.91 起）：只覆盖正文与排版参数——正文（内容哈希，
        // applyContent 时算好）、章节、尺寸、主题/背景、字号/行距/字体。
        // 段评标记、卡片、讨论、卡片图一律不进指纹：评论到了正文与分页
        // 都不变，旧指纹命中即复用，不重排、不触发 .task 重跑。
        // 1.9.129：body 文本已不含标题前缀（含 CARD 标记），指纹仍按纯正文
        // 口径——标题是章节属性（已在指纹里），卡片是快照属性（curlLayoutBody
        // 的盒子 key 另加 layoutExtrasSnapshotFingerprint），不进这里。
        var parts: [String] = []
        parts.append(layoutBodyParagraphsHash)
        parts.append(book.bookUrl)
        parts.append(String(index))
        parts.append(chapterTitle)
        parts.append(String(Int((size.width * 100).rounded())))
        parts.append(String(Int((size.height * 100).rounded())))
        // 1.9.143 D：排版指纹只含几何——主题/调色板/背景是绘制色，
        // 不进指纹，换背景不重排（卡片位图色仍由 artKey 管）。
        parts.append(String(fontSize))
        parts.append(String(lineHeight))
        parts.append(fontName)
        parts.append(String(paragraphSpacing))
        parts.append(String(letterSpacing))
        parts.append("\(UIScreen.main.scale)")
        // 菜单落位：气泡/热评模板尺寸指纹进排版指纹（与 palette.signature
        // 同级失效键）；只改色不进这里，走 recolor。
        parts.append(commentSizeKey)
        parts.append(cssResolved.geometryFingerprint)
        // 四组互动开关进指纹：关组后旧 body（含气泡/卡）不命中。
        parts.append(interactionGateKey)
        return ReaderArtIdentity.hash(parts)
    }

    /// 当前章 Top-3 的讨论完成度：滚动/卷页/空态共用同一口径。
    private var currentTop3State: Top3DiscussionState {
        Top3DiscussionState(
            complete: discussionsCompleteChapter == index,
            failedParagraphs: discussionsFailedParagraphs
        )
    }

    /// 本章说 Top-3：拍平全部 discussions（含标题段、纯图片/纯音频/空正文），
    /// 按 agree 倒序取前 3——与 ChapterCommentsSection.items 同一口径。
    private func top3Items(discussions: [ParagraphDiscussion]) -> [(marker: DpMarker, comment: DpComment)] {
        // 本章说独立组派生收敛到 bundle 一处，不再另算一份。
        ChapterCommentBundle(chapter: index, discussions: discussions).top3Items
    }

    /// 排版快照指纹：决定 body 的快照输入（标记、卡片、热评内容、Top-3
    /// 状态、已就绪的卡片原图）。同章重开、盘上评论变了也要按新快照
    /// 重排，所以 curlLayoutBody 的盒子 key 要加这一份；评论到达不改
    /// 快照，到达本身不触发重算（第 4 条）。头像就绪与否不进指纹——
    /// 头像到了不重排，位图仍用占位头像，下次开章再换（与模板口径一致）。
    private var layoutExtrasSnapshotFingerprint: String {
        snapshotFingerprint(of: layoutExtrasSnapshot)
    }

    /// 排版快照指纹：决定 body 的快照输入（标记、卡片、热评内容、Top-3
    /// 状态、已就绪的卡片原图）。同章重开、盘上评论变了也要按新快照
    /// 重排，所以 curlLayoutBody 的盒子 key 要加这一份；1.9.135 起评论到达
    /// 也会写回快照（refreshLayoutExtrasSnapshotIfChanged），到达本身
    /// 只在指纹变了时触发一次重算（第 6 条）。头像就绪与否不进指纹——
    /// 头像到了不重排，位图仍用占位头像，下次开章再换（与模板口径一致）。
    private func snapshotFingerprint(of snap: LayoutExtrasSnapshot) -> String {
        let markers = DpMarker.normalized(snap.markers)
            .map { "\($0.paragraph)|\($0.count)" }.joined(separator: ",")
        let cards = DpCard.normalized(snap.cards)
            .map { "\($0.paragraph)|\($0.src)" }.joined(separator: ",")
        let hot = ParagraphDiscussion.normalized(snap.discussions).compactMap { d in
            d.hot.map { ReaderArtIdentity.comment($0, avatarToken: "") }
        }.joined(separator: ",")
        let top3Markers = DpMarker.normalized(snap.top3Markers)
            .map { "\($0.paragraph)|\($0.count)" }.joined(separator: ",")
        let top3 = ParagraphDiscussion.normalized(snap.top3Discussions).compactMap { d in
            d.hot.map { ReaderArtIdentity.comment($0, avatarToken: "") }
        }.joined(separator: ",")
        let images = snap.cardImages.keys.sorted().joined(separator: ",")
        let author = "\(snap.authorNote?.text ?? "")|\(snap.authorNoteComments.count)"
        return CurlLayoutDiskCache.stableHash([
            markers, cards, hot, images, snap.top3State.keyPart,
            top3Markers, top3, author, interactionGateKey,
        ].joined(separator: ";"))
    }

    private var cardArtFill: Color { hotTemplate.backgroundColor(palette: palette) }

    /// 卡图缓存 peek（目标2）：只查后台渲染器内存层，命中贴图、
    /// 未命中返回 nil 由占位/后台渲处理；主线程不再 ImageRenderer
    /// 现渲、也不再同步读盘解码 PNG（盘命中由后台 image() 载入内存）。
    private func cachedArtImage(key: String) -> UIImage? {
        ReaderCardBitmapRenderer.memoryCachedImage(
            key: key, scale: UIScreen.main.scale)
    }

    private func artKey(_ fields: [String], width: CGFloat) -> String {
        var parts: [String] = fields
        parts.append(String(Int((width * 100).rounded())))
        parts.append(theme.rawValue)
        parts.append(palette.signature)
        parts.append(readerBackgroundKey)
        parts.append(String(fontSize))
        parts.append(String(lineHeight))
        parts.append(fontName)
        parts.append("\(UIScreen.main.scale)")
        // 菜单落位：热评模板全量指纹（含颜色）进卡片位图 identity，
        // 改模板参数必重渲位图；尺寸字段另进 cardIdentities/layout key。
        parts.append(hotTemplate.fullKey)
        // 四期 CSS：卡位图含颜色+几何指纹，改 CSS 必重渲不串色。
        parts.append(cssResolved.colorFingerprint)
        parts.append(cssResolved.geometryFingerprint)
        // artv9：卡图改后台 CoreGraphics 渲染（ReaderCardBitmapRenderer），
        // 旧 ImageRenderer 位图高度可能与 spec measuredHeight 差几 pt，
        // 升版失效旧图，占位同高换真图不改页数（artv8 为 CSS 指纹版）。
        return "artv9|" + ReaderArtIdentity.hash(parts)
    }

    private func avatarToken(for comment: DpComment) -> String {
        guard let provider, !comment.avatar.isEmpty,
              let url = provider.mediaURL(comment.avatar) else { return "none" }
        return AvatarImageStore.shared.image(for: url) == nil
            ? "missing:\(AvatarImageStore.token(for: url))"
            : "ready:\(AvatarImageStore.token(for: url))"
    }

    /// 卡片原图就绪状态：images 是调用方传入的已就绪原图集（快照或
    /// 预热数据），不是 live 态——排版只认这一份。
    private func cardImageToken(_ card: DpCard, images: [String: UIImage]) -> String {
        let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
        if images[card.src] != nil { return "ready:\(namespace)" }
        if failedDpCardNamespaces.contains(namespace) { return "failed:\(namespace)" }
        return "pending:\(namespace)"
    }

    // MARK: 卡图 key/spec 共用（后台渲与 cacheOnly 贴图同一口径）

    private func godArtKey(_ comment: DpComment, width: CGFloat) -> String {
        artKey([
            ReaderArtIdentity.comment(comment, avatarToken: avatarToken(for: comment))
        ], width: width)
    }

    private func godCardJob(
        _ comment: DpComment, width: CGFloat
    ) -> (key: String, job: ReaderCardBitmapRenderer.Job) {
        (godArtKey(comment, width: width),
         .god(ReaderCardBitmapRenderer.godSpec(
            comment: comment, theme: theme, width: width,
            fill: cardArtFill, palette: palette,
            avatarImage: cachedAvatarImage(for: comment),
            template: hotTemplate)))
    }

    private func inlineArtKey(
        _ cards: [DpCard], width: CGFloat, images: [String: UIImage]
    ) -> String {
        artKey(
            DpCard.normalized(cards).map {
                ReaderArtIdentity.card(
                    $0, imageToken: cardImageToken($0, images: images))
            },
            width: width
        )
    }

    private func inlineCardJob(
        _ cards: [DpCard], width: CGFloat, images: [String: UIImage]
    ) -> (key: String, job: ReaderCardBitmapRenderer.Job)? {
        let normalized = DpCard.normalized(cards)
        guard width > 0, !normalized.isEmpty,
              normalized.allSatisfy({ images[$0.src] != nil }) else { return nil }
        return (inlineArtKey(normalized, width: width, images: images),
                .inline(ReaderCardBitmapRenderer.inlineSpec(
                    cards: normalized, images: images, theme: theme,
                    width: width, fill: cardArtFill, palette: palette,
                    template: hotTemplate)))
    }

    /// Top-3 内容签名：id + 点赞数 + 内容前缀，三者任一变了卡片图都必须重渲、
    /// 分页必须失效；只拼 hot.id 会漏掉第 2、3 名的 agree 变化。
    private func top3Signature(discussions: [ParagraphDiscussion]) -> String {
        ReaderArtIdentity.hash(top3Items(discussions: discussions).map {
            "\($0.marker.paragraph)|" + ReaderArtIdentity.comment(
                $0.comment, avatarToken: avatarToken(for: $0.comment)
            )
        })
    }

    private func top3ArtKey(
        discussions: [ParagraphDiscussion], markers: [DpMarker],
        width: CGFloat, chapter: Int, state: Top3DiscussionState
    ) -> String {
        let total = DpMarker.normalized(markers).reduce(0) { $0 + $1.count }
        return artKey([
            book.bookUrl, String(chapter), top3Signature(discussions: discussions),
            state.keyPart,
            String(total),
        ], width: width)
    }

    private func top3CardJob(
        discussions: [ParagraphDiscussion], markers: [DpMarker],
        width: CGFloat, chapter: Int, state: Top3DiscussionState
    ) -> (key: String, job: ReaderCardBitmapRenderer.Job)? {
        guard width > 0, !markers.isEmpty else { return nil }
        let items = top3Items(discussions: discussions)
        let total = DpMarker.normalized(markers).reduce(0) { $0 + $1.count }
        let rows: [(comment: DpComment, avatarImage: UIImage?)] = items.map {
            ($0.comment, cachedAvatarImage(for: $0.comment))
        }
        return (top3ArtKey(discussions: discussions, markers: markers,
                           width: width, chapter: chapter, state: state),
                .top3(ReaderCardBitmapRenderer.top3Spec(
                    total: total, rows: rows, emptyState: state.emptyState,
                    theme: theme, width: width, fill: cardArtFill,
                    palette: palette, incomplete: state.incomplete,
                    template: hotTemplate, css: cssResolved,
                    cssDark: cssDark)))
    }

    /// cacheOnly 贴图：只查内存，未命中 nil（占位/后台渲另走）。
    private func inlineDpCardImage(_ cards: [DpCard], width: CGFloat, images: [String: UIImage]) -> UIImage? {
        let normalized = DpCard.normalized(cards)
        guard width > 0, !normalized.isEmpty,
              normalized.allSatisfy({ images[$0.src] != nil }) else { return nil }
        return cachedArtImage(
            key: inlineArtKey(normalized, width: width, images: images))
    }

    private func godCommentImage(_ comment: DpComment, width: CGFloat) -> UIImage? {
        guard width > 0 else { return nil }
        return cachedArtImage(key: godArtKey(comment, width: width))
    }

    /// 章末 Top-3 位图 peek：state 必须由调用方按该章讨论的拉取状态
    /// 传入——当前章用快照的 top3State，预热用目标章的
    /// discussionState，不得用本章 state 猜目标章。空态进 artKey，
    /// 状态变了位图必重渲，不会复用旧的空态图。
    private func top3CommentsImage(discussions: [ParagraphDiscussion], markers: [DpMarker], width: CGFloat, chapter: Int, state: Top3DiscussionState) -> UIImage? {
        guard width > 0, !markers.isEmpty else { return nil }
        return cachedArtImage(key: top3ArtKey(
            discussions: discussions, markers: markers, width: width,
            chapter: chapter, state: state))
    }

    /// 占位卡图：与 spec 同宽同高（measuredHeight），只填卡底色；
    /// scale=1 省内存，附件 bounds 按 point 尺寸算、与真图同高，
    /// 图到后同高替换不改页数。cardsPending 标记防占位版落盘分页。
    private func placeholderCardImage(width: CGFloat, height: CGFloat) -> UIImage? {
        guard width > 0, height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let fill = UIColor(cardArtFill)
        return UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height), format: format
        ).image { context in
            fill.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func cachedAvatarImage(for comment: DpComment) -> UIImage? {
        guard let provider, !comment.avatar.isEmpty,
              let url = provider.mediaURL(comment.avatar) else { return nil }
        return AvatarImageStore.shared.image(for: url)
    }

    /// 卷页排版文本的唯一构建口径（1.9.96，第 4/7 条；1.9.98 气泡进流；
    /// 1.9.129 标题移出正文流）：段落文本 + 段末 💬 气泡标记 + CARD 标记。正式排版
    /// （curlLayoutBody）与预热（prewarmLayout）共用这一份，两边 key
    /// 才能对上、预热才有效。输入只来自开章快照（正式）或预热时拉到的
    /// 那份数据（预热）——评论到达不改这里，绝不重排。段评气泡是排版
    /// 文本里的 💬 标记，makeAttributed 把它换成气泡附件，随段末行
    /// 一起排版；快照里没有的段不拼标记、不留槽位。
    /// markers/discussions 是气泡/神评组输入（调用方已按开关过滤）；
    /// top3Markers/top3Discussions 是本章说组输入，独立门控——
    /// 关气泡不连带关 Top-3、关神评不连带关 Top-3 派生。
    /// 卡图恒 cacheOnly：只查后台渲染内存缓存；未命中用
    /// placeholderCardImages 同高占位进流（图到后同高替换）。
    /// 作者说不进卷页分页（现有分页无作者说卡位）：数据进 bundle
    /// 种子 + 滚动显示，卷页不占位、不造假卡。
    private func buildChapterLayoutBody(
        paragraphs: [String],
        title: String,
        markers: [DpMarker],
        cards: [DpCard],
        discussions: [ParagraphDiscussion],
        top3Markers: [DpMarker]? = nil,
        top3Discussions: [ParagraphDiscussion]? = nil,
        top3State: Top3DiscussionState,
        sourceImages: [String: UIImage],
        cardWidth: CGFloat,
        chapter: Int,
        placeholderCardImages: [Int: UIImage] = [:]
    ) -> (text: String, paragraphMap: [Int], cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, titlePrefixLength: Int) {
        var bodyText = ""
        var paragraphMap: [Int] = []
        var cardImages: [Int: UIImage] = [:]
        var cardIdentities: [Int: String] = [:]
        var cardsPending = false

        func appendText(_ value: String, paragraph: Int) {
            bodyText += value
            let length = (value as NSString).length
            if length > 0 {
                paragraphMap.append(contentsOf: Array(repeating: paragraph, count: length))
            }
        }

        // PF-07：段评标记查表每轮只建一次，循环内 O(1) 查。
        let markerByParagraph = Dictionary(
            DpMarker.normalized(markers).map { ($0.paragraph, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // 1.9.129：标题已移出正文流（浮层大标题/小标题 HUD，第 1 页
        // 靠 firstPageTitleReserve 让出高度），正文不再拼标题前缀；
        // 标题段（-1）气泡入口回到浮层标题行旁（chapterHUD /
        // bigChapterTitle）与滚动流内占位，不再进流。titlePrefixLength
        // 恒为 0，仅保留返回元组的形状，不再有调用方用它。
        let titlePrefixLength = 0

        // PF-07：两张表每轮只建一次，循环内 O(1) 查。
        let cardsByParagraph = Dictionary(grouping: DpCard.normalized(cards), by: \.paragraph)
        let discussionByParagraph = Dictionary(
            ParagraphDiscussion.normalized(discussions).map { ($0.marker.paragraph, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for (offset, paragraph) in paragraphs.enumerated() {
            appendText(paragraph, paragraph: offset)
            // 1.9.98：段评气泡进流——有段评的段在段末拼一个 💬 标记，
            // makeAttributed 把它换成气泡附件，随段末行一起排版，永不压字。
            // 只认开章快照：快照里没有的段（首次拉取、以前没缓存）本章
            // 不留槽位，评论到了也不现排，等下一章或重排时再进流。
            // 条数为 0 不拼——“0”气泡没有信息，点进去也是空面板。
            if let marker = markerByParagraph[offset], marker.count > 0 {
                appendText("💬\(marker.count)/\(offset)", paragraph: offset)
            }
            // 段后卡片：热评卡优先、图卡兜底（与滚动模式同一口径）。
            // 只认传入的 sourceImages——图没到就不进流，不等、不重排。
            let paragraphCards = visibleCards(for: offset, from: cardsByParagraph[offset] ?? [])
            let paragraphDiscussion = discussionByParagraph[offset]
            let inlineImage = paragraphCards.isEmpty ? nil
                : inlineDpCardImage(
                    paragraphCards, width: cardWidth, images: sourceImages)
            let hotImage = paragraphDiscussion?.hot.flatMap {
                godCommentImage($0, width: cardWidth)
            }
            if let hot = paragraphDiscussion?.hot,
               let image = hotImage ?? placeholderCardImages[offset] {
                if hotImage == nil { cardsPending = true }
                cardImages[offset] = image
                cardIdentities[offset] = "god:" + ReaderArtIdentity.hash([
                    ReaderArtIdentity.comment(hot, avatarToken: avatarToken(for: hot)),
                    palette.signature,
                    hotTemplate.sizeKey,
                ])
                appendText("\n\u{0003}CARD\(offset)\u{0003}", paragraph: offset)
            } else if !paragraphCards.isEmpty,
                      let image = inlineImage ?? placeholderCardImages[offset] {
                if inlineImage == nil { cardsPending = true }
                cardImages[offset] = image
                cardIdentities[offset] = "dp:" + ReaderArtIdentity.hash(
                    paragraphCards.map { ReaderArtIdentity.card($0, imageToken: cardImageToken($0, images: sourceImages)) }
                        + [palette.signature, hotTemplate.sizeKey]
                )
                appendText("\n\u{0003}CARD\(offset)\u{0003}", paragraph: offset)
            } else if !paragraphCards.isEmpty
                        || paragraphDiscussion?.hot != nil {
                // 有卡片数据但图还没出来：这次排的是无卡片版，别写入磁盘缓存。
                cardsPending = true
            }
            if offset + 1 < paragraphs.count { appendText("\n", paragraph: offset) }
        }
        // 章末 Top-3 本章说卡片：跟在正文流末尾（位图附件），放得下留在末页正文
        // 下方，放不下由 TextKit 整行推到下一页。段号用 paragraphs.count
        //（恒越界，不与真实段落冲突）；点按走 panghu-top3://。
        let chapterDiscussions = top3Discussions ?? discussions
        let sortedInputMarkers = DpMarker.normalized(top3Markers ?? markers).sorted { $0.paragraph < $1.paragraph }
        let top3Image = sortedInputMarkers.isEmpty ? nil
            : top3CommentsImage(
                discussions: chapterDiscussions, markers: sortedInputMarkers,
                width: cardWidth, chapter: chapter, state: top3State)
        if !sortedInputMarkers.isEmpty,
           let image = top3Image ?? placeholderCardImages[paragraphs.count] {
            if top3Image == nil { cardsPending = true }
            let top3Paragraph = paragraphs.count
            cardImages[top3Paragraph] = image
            cardIdentities[top3Paragraph] = "top3:" + ReaderArtIdentity.hash([
                book.bookUrl, String(chapter), top3Signature(discussions: chapterDiscussions),
                palette.signature,
                top3State.keyPart,
                hotTemplate.sizeKey,
            ])
            appendText("\n\u{0003}CARD\(top3Paragraph)\u{0003}", paragraph: top3Paragraph)
            // Top-3 未定稿（加载中/部分失败）时，这次排的是临时空态版，别写入磁盘缓存。
            if !top3State.isFinal { cardsPending = true }
        } else if !sortedInputMarkers.isEmpty {
            // Top-3 卡片图没出来：这次排的是无卡片版，别写入磁盘缓存。
            cardsPending = true
        }
        return (bodyText, paragraphMap, cardImages, cardWidth, cardIdentities, cardsPending, titlePrefixLength)
    }

    /// async 拼 body（交付/备包专用，目标2）：主线程只组装
    /// spec+artKey（与 cacheOnly 贴图共用 key 计算），卡图走
    /// ReaderCardBitmapRenderer 后台队列渲（当前章 high、邻章
    /// normal、其余缓存章 low），拼装 cacheOnly 命中贴图。
    /// 当前章不阻塞等图：未命中用 measuredHeight 同高占位卡
    /// 进流先排版，图到后触发一次同高替换刷新（不改页数）；
    /// 邻章备包/预排本就在后台，等后台渲齐再拼装，邻章包
    /// 不带空白占位卡。选卡口径与拼装完全一致。
    private func buildChapterLayoutBodyAsync(
        paragraphs: [String],
        title: String,
        markers: [DpMarker],
        cards: [DpCard],
        discussions: [ParagraphDiscussion],
        top3Markers: [DpMarker]? = nil,
        top3Discussions: [ParagraphDiscussion]? = nil,
        top3State: Top3DiscussionState,
        sourceImages: [String: UIImage],
        cardWidth: CGFloat,
        chapter: Int
    ) async -> (text: String, paragraphMap: [Int], cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, titlePrefixLength: Int) {
        let cardsByParagraph = Dictionary(grouping: DpCard.normalized(cards), by: \.paragraph)
        let discussionByParagraph = Dictionary(
            ParagraphDiscussion.normalized(discussions).map { ($0.marker.paragraph, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var jobs: [(paragraph: Int, key: String,
                    job: ReaderCardBitmapRenderer.Job)] = []
        for offset in paragraphs.indices {
            let paragraphCards = visibleCards(for: offset, from: cardsByParagraph[offset] ?? [])
            if let hot = discussionByParagraph[offset]?.hot {
                let item = godCardJob(hot, width: cardWidth)
                jobs.append((offset, item.key, item.job))
            } else if !paragraphCards.isEmpty,
                      let item = inlineCardJob(
                        paragraphCards, width: cardWidth, images: sourceImages) {
                jobs.append((offset, item.key, item.job))
            }
        }
        let chapterMarkers = DpMarker.normalized(top3Markers ?? markers)
        if !chapterMarkers.isEmpty,
           let item = top3CardJob(
            discussions: top3Discussions ?? discussions,
            markers: chapterMarkers, width: cardWidth,
            chapter: chapter, state: top3State) {
            jobs.append((paragraphs.count, item.key, item.job))
        }
        let scale = UIScreen.main.scale
        let priority: Operation.QueuePriority = chapter == index
            ? .high : (abs(chapter - index) == 1 ? .normal : .low)
        let missing = jobs.filter {
            ReaderCardBitmapRenderer.memoryCachedImage(
                key: $0.key, scale: scale) == nil
        }
        var placeholders: [Int: UIImage] = [:]
        if !missing.isEmpty, chapter == index {
            // 当前章：同高占位先上屏，后台渲完只刷新一次。
            for item in missing {
                if let placeholder = placeholderCardImage(
                    width: cardWidth, height: item.job.measuredHeight) {
                    placeholders[item.paragraph] = placeholder
                }
            }
            scheduleCardArtRefresh(
                chapter: chapter, missing: missing,
                scale: scale, priority: priority)
        } else if !missing.isEmpty {
            // 邻章/预排：后台并行渲齐（队列内最多 3 路、同 key
            // 去重），拼装时 cacheOnly 全命中，不带占位进邻章包。
            await withTaskGroup(of: Void.self) { group in
                for item in missing {
                    group.addTask {
                        _ = await ReaderCardBitmapRenderer.image(
                            key: item.key, job: item.job,
                            scale: scale, priority: priority)
                    }
                }
            }
        }
        return buildChapterLayoutBody(
            paragraphs: paragraphs, title: title, markers: markers,
            cards: cards, discussions: discussions,
            top3Markers: top3Markers, top3Discussions: top3Discussions,
            top3State: top3State, sourceImages: sourceImages,
            cardWidth: cardWidth, chapter: chapter,
            placeholderCardImages: placeholders)
    }

    /// 当前章占位卡后台渲完后的一次同高替换刷新：全部缺图
    /// 渲完（或失败收尾）只触发一次；至少一张真图进内存才
    /// 刷新，全失败不连环重排（下次进章/材料变化再试）。
    /// 排版任务在途时登记 pending，收尾钩子补触发。
    private func scheduleCardArtRefresh(
        chapter: Int,
        missing: [(paragraph: Int, key: String,
                   job: ReaderCardBitmapRenderer.Job)],
        scale: CGFloat, priority: Operation.QueuePriority
    ) {
        let bookUrl = book.bookUrl
        guard !cardArtRefreshBox.inFlightChapters.contains(chapter)
        else { return }
        cardArtRefreshBox.inFlightChapters.insert(chapter)
        Task {
            defer { cardArtRefreshBox.inFlightChapters.remove(chapter) }
            await withTaskGroup(of: Void.self) { group in
                for item in missing {
                    group.addTask {
                        _ = await ReaderCardBitmapRenderer.image(
                            key: item.key, job: item.job,
                            scale: scale, priority: priority)
                    }
                }
            }
            guard book.bookUrl == bookUrl, chapter == index else { return }
            let arrived = missing.contains {
                ReaderCardBitmapRenderer.memoryCachedImage(
                    key: $0.key, scale: scale) != nil
            }
            guard arrived else { return }
            DiagnosticsLog.shared.log(.card,
                "第\(chapter + 1)章占位卡图后台渲完 同高替换刷新 缺图=\(missing.count)")
            layoutBodyCacheBox.key = nil
            layoutBodyCacheBox.body = nil
            curlLayoutPrepareBox.attemptedKey = nil
            curlLayoutPrepareBox.statsKey = nil
            if curlLayoutPrepareBox.inFlightKey != nil {
                cardArtRefreshBox.pendingChapters.insert(chapter)
            } else {
                curlReflowRevision += 1
                scheduleCurlLayoutPrepare()
                refreshPageStats()
            }
        }
    }

    /// 四组门控后的排版输入（预热/邻章包共用）：气泡组关 markers/
    /// cards 清空，神评组关 discussions 清空，本章说组关 top3 输入
    /// 清空；各组互不连带（关气泡 Top-3 仍可派生）。
    private func gatedLayoutInputs(
        markers: [DpMarker], cards: [DpCard],
        discussions: [ParagraphDiscussion]
    ) -> (markers: [DpMarker], cards: [DpCard], discussions: [ParagraphDiscussion], top3Markers: [DpMarker], top3Discussions: [ParagraphDiscussion]) {
        (
            markers: interactionMarkers ? markers : [],
            cards: interactionMarkers ? cards : [],
            discussions: interactionHot ? discussions : [],
            top3Markers: interactionChapter ? markers : [],
            top3Discussions: interactionChapter ? discussions : []
        )
    }

    /// 把 body 的卡片附件接进分页配置（curlPager / refreshPageStats /
    /// prewarmLayout 共用）：三边配置必须同一份，key 才对得上、开章只
    /// 排一次版（PF-02）、预热才能命中。
    /// top3Paragraph 是 Top-3 CARD 标记的段号（= 该章段数，恒越界）：
    /// 正式排版传当前章段数，预热传目标章段数，不能混用。
    private func configWithCards(_ config: CurlPageConfig, cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, top3Paragraph: Int) -> CurlPageConfig {
        var config = config
        config.inlineCardImages = cardImages
        config.inlineCardWidth = cardWidth
        config.inlineCardKeys = cardIdentities
        config.top3CardParagraph = top3Paragraph
        config.cardsPending = cardsPending
        return config
    }

    /// 卷页尺寸上报（分页器 onSizeChange 与占位页 GeometryReader
    /// 共用）：尺寸变了按页首锚点重定位、清准备尝试标记、补预热
    /// 暂存章，并触发后台准备当前章排版。
    private func updateCurlViewSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        if abs(size.width - curlViewSize.width) > 1 || abs(size.height - curlViewSize.height) > 1 {
            curlViewSize = size
            // 旋转/分屏：尺寸变化后按当前页首锚点重定位，而不是只保页码。
            curlTargetOffset = curlPageStartOffset
            lastCurlChapter = -1
            curlReflowRevision += 1
            curlLayoutPrepareBox.attemptedKey = nil
            // PF-01：尺寸到达后补预热之前因尺寸未知而暂存的章节。
            replayPendingPrewarms()
            scheduleCurlLayoutPrepare()
        }
    }

    /// 首开/无旧 layout 时的占位页：只量尺寸上报，等尺寸 + 后台
    /// 算完再换真页，不同步兜底分页（孤岛口径）。
    private var curlLayoutPlaceholder: some View {
        ThreeDotPulse(tint: palette.text.opacity(0.5), size: loadingSize, speed: loadingSpeed, style: loadingStyle)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { updateCurlViewSize(geometry.size) }
                        .onChange(of: geometry.size) { _, newSize in
                            updateCurlViewSize(newSize)
                        }
                }
            )
    }

    private var curlPager: some View {
        // 阶段2 body 只读（孤岛口径）：只 peek 已拼 body + 内存
        // layout，未命中用旧 layout 占位并触发后台准备，绝不在
        // body 同步拼全文/渲卡/分页。首开尺寸未知/无旧 layout
        // 时占位页量尺寸，后台算完换真页。
        let baseConfig = curlLayoutConfig(title: chapterTitle)
        let size = curlLayoutSize(config: baseConfig)
        let body = cachedCurlLayoutBody(size: size)
        let cachedLayout = body.flatMap { body in
            CurlPaginator.cachedLayout(
                text: body.text, size: size,
                config: configWithCards(
                    baseConfig,
                    cardImages: body.cardImages, cardWidth: body.cardWidth,
                    cardIdentities: body.cardIdentities, cardsPending: body.cardsPending,
                    top3Paragraph: paragraphs.count
                ),
                paragraphMap: body.paragraphMap, textHash: body.textHash)
        }
        if cachedLayout == nil { scheduleCurlLayoutPrepare() }
        // 1.9.171：晋升帧优先用刚落的邻章包；旧章 layout 章号
        // 不一致时不冒充新章（落点被旧页表覆盖成中间页的根因）。
        let layout = cachedLayout
            ?? flowLayoutBox.bundles[index]?.bundle.layout
            ?? (lastCurlLayoutChapter == index ? lastCurlLayout : nil)
        // 三期 真页流邻章包（关 seamless 时为空，旧边界换章）：
        // 邻章包同样只 peek，miss 给占位页、备包任务后台补。
        let flowNeighbors = layout.map {
            flowNeighborChapters(size: size, placeholderLayout: $0)
        } ?? []
        let flowRevision = flowNeighbors
            .map { "\($0.chapterIndex):\($0.pages.count):\($0.isPlaceholder ? "ph" : $0.revision)" }
            .joined(separator: ",") + "|\(flowBundleRevision)"
        // displayPages 恒等于 layout.pages：页数只由排版快照与排版参数决定，
        // 评论到达后快照防抖写回、指纹变了才重排一次。
        let displayPages = layout?.pages ?? []
        return Group {
            if let layout, !displayPages.isEmpty {
                CurlPagerView(
                    layout: layout,
                    pages: displayPages,
                    chapterKey: "\(book.bookUrl)#\(index)",
                    canGoPrevious: index > 0,
                    canGoNext: index + 1 < chapters.count,
                    turnMode: turnMode,
                    currentIndex: $curlPageIndex,
                    boundaryRequest: $boundaryRequest,
                    cancelBoundaryRequest: $cancelBoundaryRequest,
                    onPageChanged: { page, _, isUserGesture in
                        // 章末意图只认用户手势清零：程序定位/rebuild/
                        // 重排落到中间页（评论未齐时页表先短）不许清，
                        // 否则本章说页长出来后不再落最后一页。
                        if isUserGesture, wantsLastPage,
                           page < displayPages.count - 1 {
                            wantsLastPage = false
                        }
                        if isUserGesture { lastScrollAt = Date() }
                        let paragraph = displayPages.indices.contains(page) ? displayPages[page].paragraph : 0
                        topParagraph = min(max(0, paragraph), max(0, paragraphs.count - 1))
                        // 1.9.114：读到本章阈值比例时触发预载管线补位（替代
                        // 原来的“章末前 2–3 页”位置触发；与底栏本章进度同
                        // 一口径 chapterProgressFraction）；本章说页不触发。
                        if displayPages.indices.contains(page),
                           displayPages[page].kind == .text,
                           chapterProgressFraction >= effectivePreloadThreshold {
                            ensureNextChapterPrefetched()
                        }
                        chapterPage = page + 1
                        chapterPageCount = displayPages.count
                        titleScrolledOut = page > 0
                        // 1.9.129：实际落点页已确认，大标题首帧门控打开。
                        titlePageSynced = true
                        if displayPages.indices.contains(page) {
                            // 记下本页真实页首（body 坐标：含 CARD 标记，
                            // 与 curlTargetOffset 同系），外观/设置重排后按它恢复；
                            // 不能用页首段的段首——页从段落中间开始时段首在上一页，会回翻一页。
                            curlPageStartOffset = displayPages[page].start
                        }
                        scheduleSave()
                        // 热评快速重试用完后，用户翻页低频兜底补拉（节流）；
                        // 程序定位不算翻页，不触发。
                        if isUserGesture { maybeHotFallback(minInterval: 30) }
                        // 问题 2-1：以实际落点页结算显示标题（跨章翻页完成时才切到新章）。
                        settleDisplayedTitle()
                    },
                    onBoundary: { forward in
                        let target = forward ? index + 1 : index - 1
                        guard chapters.indices.contains(target), boundaryLoadTarget == nil else { return }
                        boundaryLoadTarget = target
                        Task {
                            // 边界转圈 8 秒兜底清除，不常驻底部。
                            Task {
                                try? await Task.sleep(nanoseconds: 8_000_000_000)
                                if boundaryLoadTarget == target { boundaryLoadTarget = nil }
                            }
                            let fromIndex = index
                            await loadChapter(target, startAtEnd: !forward)
                            boundaryLoadTarget = nil
                            // 加载失败章节未切换：取消挂起的边界翻页，分页器立即恢复响应，
                            // 并提示用户；成功切换时 rebuild 已处理 pendingBoundary，不取消。
                            if index == fromIndex {
                                cancelBoundaryRequest += 1
                                if let message = error, !message.isEmpty { notice = message }
                            }
                        }
                    },
                    onBoundaryTurnStarted: {
                        beginBoundaryTitleTransition()
                    },
                    tapLeftAction: tapLeftAction,
                    tapCenterAction: tapCenterAction,
                    tapRightAction: tapRightAction,
                    onCenterTap: {
                        if Date().timeIntervalSince(lastDPTap) < 0.45 { return }
                        withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
                    },
                    onDpTap: { _, paragraph in
                        lastDPTap = Date()
                        // 1.9.98：点气泡先进 live 标记；快照有、live 还没有的段
                        // （评论刚到、标记还没回填）用快照标记开面板，别点着没反应。
                        if let marker = sortedMarkers.first(where: { $0.paragraph == paragraph })
                            ?? DpMarker.normalized(layoutExtrasSnapshot.markers).first(where: { $0.paragraph == paragraph }) {
                            openDpPanel(marker)
                        }
                    },
                    onCardTap: { paragraph in
                        if let marker = sortedMarkers.first(where: { $0.paragraph == paragraph }) {
                            openDpPanel(marker)
                        }
                    },
                    onTop3Tap: {
                        // 章末 Top-3 卡片整卡一个动作：点任意处进全章扁平列表。
                        // 空态（拉完 0 条）或部分失败时点按卡片先重试拉讨论——
                        // 位图里没有能单独点的按钮，整卡点按就是重试入口；
                        // 重试在后台跑，卡片随后按新状态重渲，同时照常打开列表。
                        // 加载中不重试（已在拉），已有 Top-3 时只打开列表。
                        if currentTop3State.emptyState != .loading,
                           top3Items(discussions: discussions).isEmpty {
                            fetchChapterComments(sortedMarkers, force: true)
                        }
                        showAllCommentsSheet = true
                    },
                    onSizeChange: { size in
                        updateCurlViewSize(size)
                    },
                    contentRevision: dpLayoutFingerprint,
                    revealedBubbles: revealedCommentParagraphs,
                    chapterIndex: pagedSeamlessActive ? index : -1,
                    flowNeighbors: flowNeighbors,
                    flowRevision: flowRevision,
                    onFlowPageChanged: { chapter, localPage, start, paragraph, pageCount, _ in
                        // 落点是该章末页且方向向后（回上一章）才记章末意图：
                        // 重排后 .task 凭 wantsLastPage 仍落本章说最后一页；
                        // 向前落下章末页不记，避免粘住末页。
                        promotePagedChapter(chapter: chapter, localPage: localPage,
                                            paragraph: paragraph, pageCount: pageCount,
                                            pageStart: start,
                                            atChapterEnd: chapter < index && pageCount > 0
                                                && localPage >= pageCount - 1)
                    },
                    onFlowDpTap: { chapter, _, paragraph in
                        // 邻章气泡：先晋升该章再开面板，不串章（与滚动流同口径）。
                        guard let section = sections.first(where: { $0.chapterIndex == chapter }),
                              let marker = section.sortedMarkers.first(where: { $0.paragraph == paragraph })
                        else { return }
                        let neighbor = flowNeighbors.first(where: { $0.chapterIndex == chapter })
                        let page = neighbor?.pages.lastIndex(where: { $0.paragraph <= paragraph }) ?? 0
                        promotePagedChapter(chapter: chapter, localPage: page, paragraph: paragraph,
                                           pageCount: neighbor?.pages.count ?? 0,
                                           pageStart: neighbor?.pages.indices.contains(page) == true ? neighbor!.pages[page].start : 0,
                                           atChapterEnd: false)
                        openDpPanel(marker)
                    },
                    onFlowCardTap: { chapter, paragraph in
                        guard let section = sections.first(where: { $0.chapterIndex == chapter }),
                              let marker = section.sortedMarkers.first(where: { $0.paragraph == paragraph })
                        else { return }
                        let neighbor = flowNeighbors.first(where: { $0.chapterIndex == chapter })
                        let page = neighbor?.pages.lastIndex(where: { $0.paragraph <= paragraph }) ?? 0
                        promotePagedChapter(chapter: chapter, localPage: page, paragraph: paragraph,
                                           pageCount: neighbor?.pages.count ?? 0,
                                           pageStart: neighbor?.pages.indices.contains(page) == true ? neighbor!.pages[page].start : 0,
                                           atChapterEnd: false)
                        openDpPanel(marker)
                    },
                    onFlowTop3Tap: { chapter in
                        let neighbor = flowNeighbors.first(where: { $0.chapterIndex == chapter })
                        let page = max(0, (neighbor?.pages.count ?? 1) - 1)
                        promotePagedChapter(chapter: chapter, localPage: page, paragraph: 0,
                                           pageCount: neighbor?.pages.count ?? 0,
                                           pageStart: neighbor?.pages.indices.contains(page) == true ? neighbor!.pages[page].start : 0,
                                           atChapterEnd: true)
                        showAllCommentsSheet = true
                    },
                    onFlowPlaceholder: { chapter in
                        // 占位页原地等待：立刻补备该章材料+排版，
                        // 备齐后页流原地替换，不走 loadChapter。
                        loadSectionIfNeeded(chapter: chapter, force: true)
                        startPreload(after: index)
                    }
                )
                .task(id: "\(index)-\(displayPages.count)-\(restoreTarget ?? -1)-\(wantsLastPage)-\(curlReflowRevision)-\(dpLayoutFingerprint)-\(styleRevision)") {
                    // task id 显式加入 styleRevision（TH-M1）：外观/设置改动触发重排时，
                    // 本 task 必然重跑并按页首锚点（resetCurlAnchorForReflow + syncCurlPage）
                    // 重新定位，不再只依赖 .id 换 identity 的隐式重跑。
                    // 搜索跳转和同章远程同步在卷页模式没有 ScrollViewReader，
                    // 需要先把段落号换算成字符偏移，再让 syncCurlPage 定位页码。
                    if wantsLastPage {
                        // 回上一章末尾时落到最后一页（正文末页）。
                        curlTargetOffset = Int.max / 4
                        lastCurlChapter = -1
                    } else if let target = restoreTarget {
                        curlTargetOffset = plainOffset(ofParagraph: max(0, target))
                        lastCurlChapter = -1
                        restoreTarget = nil
                    } else if flowLandedChapter == index, lastCurlChapter == index {
                        // 1.9.171 页流晋升已定位：不拿旧偏移重算落点；
                        // 重排时走下方锚点恢复（curlPageStartOffset 已是真页首）。
                        resetCurlAnchorForReflow()
                    } else if lastCurlChapter == index {
                        // 重排（旋转/分屏、段评回填等）后按当前页首锚点恢复，
                        // 而不是沿用旧页码；初次定位时 lastCurlChapter == -1，不走这支。
                        resetCurlAnchorForReflow()
                    }
                    syncCurlPage(displayPages)
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 40).onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        // 菜单落位：上滑退出（默认关）。仲裁：仅分页模式且
                        // 非上下翻页（vertical 上滑是翻页）；滚动模式上滑是
                        // 浏览正文，不触发。须明显纵向快速上滑才退出。
                        if swipeUpExit, turnMode != "vertical",
                           dy < -90, abs(dy) > abs(dx) * 1.8,
                           value.predictedEndTranslation.height < -160 {
                            exitReaderBySwipeUp()
                            return
                        }
                        guard abs(dx) > 60, abs(dx) > abs(dy) * 1.5 else { return }
                        // 页流开时章首/章末滑动由分页器页流翻到邻章
                        // （占位页原地等包），这里再发 boundaryRequest
                        // 会与页流晋升双触发 loadChapter 抢落点；只有
                        // 关页流的旧边界换章才走 boundaryRequest。
                        guard !pagedSeamlessActive, boundaryLoadTarget == nil,
                              displayPages.indices.contains(curlPageIndex)
                        else { return }
                        if dx < 0 {
                            if index + 1 < chapters.count,
                               curlPageIndex >= displayPages.count - 1 {
                                boundaryRequest = 1
                            }
                        } else if curlPageIndex == 0, index > 0 {
                            boundaryRequest = -1
                        }
                    }
                )
                .id("curl-style-\(styleRevision)-\(theme.rawValue)-\(turnMode)-\(readerBackgroundKey)-\(palette.signature)")
            } else {
                curlLayoutPlaceholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.base)
        .ignoresSafeArea()
    }

    private func loadDpCardImages() {
        // 段评组关：图卡不拉不显示（已下到的图留缓存，重开即用）。
        guard interactionMarkers else { return }
        let cards = DpCard.normalized(dpCards)
        guard !cards.isEmpty else {
            dpCardImages = [:]
            failedDpCardNamespaces = []
            return
        }
        let reference = UIColor(palette.hotCardFill)
        // 只保留当前章所需图片，换章/换背景清理旧图，避免字典无上限增长。
        let currentSrcs = Set(cards.map(\.src))
        dpCardImages = dpCardImages.filter { currentSrcs.contains($0.key) }
        for card in cards where dpCardImages[card.src] == nil {
            let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
            if let cached = DpCardImageStore.shared.cleanedImage(
                namespace: namespace, reference: reference,
                accent: UIColor(palette.accent)
            ) {
                dpCardImages[card.src] = cached
                failedDpCardNamespaces.remove(namespace)
            }
        }
        let chapter = index
        let bookUrl = book.bookUrl
        let pending = cards.filter { !$0.src.isEmpty && dpCardImages[$0.src] == nil }
        guard !pending.isEmpty else { return }
        dpCardImagesTask?.cancel()
        dpCardImagesTask = Task {
            let results = await withTaskGroup(of: (DpCard, UIImage?).self) { group in
                for card in pending {
                    group.addTask { (card, await self.loadDpCardImage(card)) }
                }
                var collected: [(DpCard, UIImage?)] = []
                for await item in group { collected.append(item) }
                return collected
            }
            if Task.isCancelled { return }
            guard chapter == index, bookUrl == book.bookUrl else { return }
            var filled: [String: UIImage] = [:]
            var failed = failedDpCardNamespaces
            for (card, image) in results {
                let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
                if let image {
                    filled[card.src] = image
                    failed.remove(namespace)
                } else {
                    failed.insert(namespace)
                }
            }
            failedDpCardNamespaces = failed
            if !filled.isEmpty {
                dpCardImages.merge(filled) { _, new in new }
                // 1.9.135：卡片图到了也写回排版快照（防抖合并），冷章首访
                // 本章就能出图卡，不等下一访。
                scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
            }
        }
    }

    private func loadDpCardImage(_ card: DpCard) async -> UIImage? {
        await DpCardImageLoader.load(
            card: card, provider: provider,
            reference: UIColor(palette.hotCardFill),
            accent: UIColor(palette.accent)
        )
    }


    private func prefetchHotAvatars() {
        guard let provider, interactionHot || interactionChapter else { return }
        var comments: [DpComment] = []
        if interactionHot {
            for discussion in ParagraphDiscussion.normalized(discussions) {
                if let hot = discussion.hot { comments.append(hot) }
            }
        }
        if interactionChapter {
            comments.append(contentsOf: top3Items(discussions: discussions).map(\.comment))
        }
        let urls = comments.compactMap { comment -> URL? in
            guard !comment.avatar.isEmpty else { return nil }
            return provider.mediaURL(comment.avatar)
        }
        guard !urls.isEmpty else { return }
        currentAvatarPrefetchHandle?.cancel()
        currentAvatarPrefetchHandle = AvatarImageStore.shared.prefetch(urls: urls) {
            avatarRevision += 1
        }
    }

    private func syncCurlPage(_ pages: [CurlPage]) {
        guard lastCurlChapter != index, !pages.isEmpty else { return }
        lastCurlChapter = index
        // curlTargetOffset 与 page.start 同为 body 坐标（CARD 标记都已计入），直接比对。
        let target = curlTargetOffset
        // 整页本章说已删除，全部页都是正文页；回上一章末尾（wantsLastPage）时
        // 直接落到 displayPages 最后一页。
        // 注意：enumerated 在过滤前做，match.offset 才是页在 pages 里的真实下标。
        guard let match = pages.enumerated().last(where: { $0.element.start <= target }) ?? pages.enumerated().first else { return }
        let page = match.offset
        curlPageIndex = page
        chapterPage = page + 1
        chapterPageCount = pages.count
        titleScrolledOut = page > 0
        // 1.9.129：已按实际落点页同步，大标题首帧门控打开。
        titlePageSynced = true
        topParagraph = min(max(0, pages[page].paragraph), max(0, paragraphs.count - 1))
        // 定位成功后把本页真实页首记下来（body 坐标），供外观/设置重排时精确恢复。
        curlPageStartOffset = pages[page].start
        // 1.9.94：不走 onPageChanged 的定位（重排/恢复/同步）也要把标题
        // 透明度恢复——否则 beginBoundaryTitleTransition 淡出后标题一直
        // 钉在透明态（1.9.93 录屏 f_032/f_036 同步后标题消失的另一半根因）。
        settleDisplayedTitle()
    }

    // 正文段落子视图拆分（防 content 大表达式类型检查超时）。
    @ViewBuilder private func justifiedParagraph(offset: Int, paragraph: String, markerCount: Int) -> some View {
            JustifiedParagraphView(
                text: indented(paragraph),
                fontName: fontName,
                fontSize: CGFloat(fontSize),
                lineHeight: CGFloat(lineHeight),
                letterSpacing: CGFloat(letterSpacing),
                alignment: textAlignment == "center" ? .center : (textAlignment == "justify" ? .justified : .left),
                color: UIColor(palette.text),
                cssStyle: cssResolved.content.resolve(
                    part: nil,
                    context: ReaderCSSContext(
                        text: paragraph,
                        count: markerCount,
                        index: offset, total: paragraphs.count,
                        dark: cssDark,
                        width: Double(UIScreen.main.bounds.width),
                        height: Double(UIScreen.main.bounds.height),
                        pageMode: turnMode),
                    baseFontSize: fontSize)
            )
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func paragraphBubble(offset: Int, paragraph: String, marker: DpMarker) -> some View {
                Button {
                    lastDPTap = Date()
                    dpPanelQuote = paragraph
                    dpPanelTarget = marker
                } label: {
                    DpBubbleLabel(count: marker.count, palette: palette,
                                  config: bubbleConfig)
                        .opacity(isCommentRevealed(offset) ? 1 : 0)
                        .scaleEffect(isCommentRevealed(offset) ? 1 : 0.6)
                        .animation(.easeOut(duration: 0.25), value: isCommentRevealed(offset))
                }
                .buttonStyle(.plain)
                .background(
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: DPBubbleFrameKey.self,
                            value: [offset: geometry.frame(in: .named("reader"))]
                        )
                    }
                )
                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in lastDPTap = Date() })
                .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private func hotCommentCard(offset: Int, discussion: ParagraphDiscussion, hot: DpComment) -> some View {
                GodCommentCard(comment: hot, theme: theme, tint: glassTint, palette: palette, template: hotTemplate, css: cssResolved, cssDark: cssDark, provider: provider) {
                    openDpPanel(discussion.marker)
                }
                // 热评卡按一行算：上留白与段距一致（段内 VStack 间距 6 已含一份，补齐差额）；
                // 下留白由段间 LazyVStack 段距给出，上下相等。
                .padding(.top, max(0, fontSize * paragraphSpacing - 6))
                .opacity(isCommentRevealed(offset) ? 1 : 0)
                .scaleEffect(isCommentRevealed(offset) ? 1 : 0.98)
                .animation(.easeOut(duration: 0.25), value: isCommentRevealed(offset))
    }

    // MARK: - 正文

    private var content: some View {
        // PF-36：段评查表每轮只建一次（复用 PF-07 的字典），滚动行里不再每段
        // first(where:)/filter 线性扫。
        // 显示层门控（滚动）：关组不显示——气泡/图卡认 markers 组，
        // 神评卡认 hot 组，本章说/作者说在下方各自认组。
        let markerMap = interactionMarkers ? markerByParagraph : [:]
        let cardMap = interactionMarkers ? cardsByParagraph : [:]
        let discussionMap = interactionHot ? discussionByParagraph : [:]
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: max(0, fontSize * paragraphSpacing)) {
                    Color.clear
                        .frame(height: 0)
                        .background(
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ScrollOffsetKey.self,
                                    value: geometry.frame(in: .named("reader")).minY
                                )
                            }
                        )
                    if !chapterTitle.isEmpty {
                        // 1.9.129：大章节名改由浮层绘制（bigChapterTitle，与小章节名 HUD 同一左上位置）；
                        // 流里只留等高空白：占位与分页预留、滚动收起阈值共用 bigTitleReserve，
                        // 正文第一行起始位置两模式一致、不与浮层重叠。
                        // "title" id 挂在占位上，翻章/续读 scrollTo("title") 回顶部行为不变。
                        ZStack(alignment: .bottomTrailing) {
                            Color.clear.frame(height: bigTitleReserve)
                            if let titleMarker = markerMap[-1] {
                                Button {
                                    lastDPTap = Date()
                                    dpPanelQuote = chapterTitle
                                    dpPanelTarget = titleMarker
                                } label: {
                                    DpBubbleLabel(count: titleMarker.count, palette: palette,
                                                  config: bubbleConfig)
                                        .opacity(isCommentRevealed(-1) ? 1 : 0)
                                        .scaleEffect(isCommentRevealed(-1) ? 1 : 0.6)
                                        .animation(.easeOut(duration: 0.25), value: isCommentRevealed(-1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .id("title")
                    }
                    // 在正文第一行之前的热评 / 本章说卡片，后端把段落序号标记成 -1
                    // 章节级“本章讨论”卡片不在这里铺，统一放到章末“本章说”。
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { offset, paragraph in
                        VStack(alignment: .leading, spacing: 6) {
                            justifiedParagraph(offset: offset, paragraph: paragraph,
                                               markerCount: markerMap[offset]?.count ?? 0)
                            if let marker = markerMap[offset] {
                                paragraphBubble(offset: offset, paragraph: paragraph, marker: marker)
                            }
                            // 有原生热评的段不显示图卡，本地热评卡取而代之；
                            // 无热评的段仍显示图卡兜底（插图段没有讨论，不受影响）。
                            // 章节级「本章讨论」图卡不在这里铺——章末已有原生 Top-3。
                            if discussionMap[offset]?.hot == nil {
                                ParagraphCardList(
                                    cards: visibleCards(for: offset, from: cardMap[offset] ?? []),
                                    theme: theme, provider: provider, tint: glassTint,
                                    palette: palette, revealed: isCommentRevealed(offset),
                                    onRetry: { refreshParagraphComments() })
                            }
                            if shouldShowHot(paragraph: offset, cards: visibleCards(for: offset, from: cardMap[offset] ?? []), hot: discussionMap[offset]?.hot),
                               let discussion = discussionMap[offset],
                               let hot = discussion.hot {
                                hotCommentCard(offset: offset, discussion: discussion, hot: hot)
                            }
                        }
                        .id(offset)
                        // 跟读高亮（滚动模式）：正在读的段落淡淡底色标出来。
                        // 卷页模式页是整页 baked，没法段内高亮，只跟页。
                        .background(
                            tts.speaking && tts.followReading && tts.currentParagraphIndex == offset
                                ? palette.accent.opacity(0.13) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .background(
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ParagraphOffsetKey.self,
                                    value: [offset: geometry.frame(in: .named("reader")).minY]
                                )
                            }
                        )
                        .contextMenu {
                            Button {
                                quickQuote = paragraph
                                showQuickNote = true
                            } label: {
                                Label("以此段做笔记", systemImage: "note.text")
                            }
                            Button {
                                UIPasteboard.general.string = paragraph
                            } label: {
                                Label("复制本段", systemImage: "doc.on.doc")
                            }
                        }
                    }
                    if interactionAuthor, chapterInteractionChapter == index,
                       let authorNote = chapterInteractionResult.authorNote,
                       !authorNote.isEmpty {
                        AuthorNoteSection(
                            note: authorNote,
                            comments: chapterInteractionResult.authorNoteComments?.comments ?? [],
                            theme: theme, palette: palette,
                            mediaURL: { provider?.mediaURL($0) }
                        )
                        .padding(.top, 10)
                    }
                    if interactionChapter, !(sortedMarkers.isEmpty ? layoutExtrasSnapshot.top3Markers : sortedMarkers).isEmpty {
                        ChapterCommentsSection(
                            discussions: discussions,
                            markers: sortedMarkers.isEmpty ? layoutExtrasSnapshot.top3Markers : sortedMarkers,
                            theme: theme,
                            provider: provider,
                            onOpen: { marker in openDpPanel(marker) },
                            onOpenAll: { showAllCommentsSheet = true },
                            tint: glassTint,
                            palette: palette,
                            incomplete: discussionsCompleteChapter != index
                                && !discussionsFailedParagraphs.isEmpty,
                            css: cssResolved, cssDark: cssDark,
                            discussionsComplete: discussionsCompleteChapter == index,
                            onRetry: { fetchChapterComments(sortedMarkers, force: true) },
                            template: hotTemplate
                        )
                        // 1.9.133 13b：本章说锚点，回翻落章末后评论后到时补滚到这里。
                        .id("chapter-end")
                        .padding(.top, 10)
                        .opacity(isCommentRevealed(paragraphs.count) ? 1 : 0)
                        .scaleEffect(isCommentRevealed(paragraphs.count) ? 1 : 0.98)
                        .animation(.easeOut(duration: 0.25), value: isCommentRevealed(paragraphs.count))
                    }
                    Button {
                        lastDPTap = Date()
                        Task { await loadChapter(index + 1) }
                    } label: {
                        Text(index + 1 < chapters.count ? "下一章 →" : "已是最后一章")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(palette.text.opacity(0.7))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 34)
                    }
                    .disabled(index + 1 >= chapters.count)
                }
                .id("chapter-\(index)")
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.18), value: index)
                // 先占满 ScrollView 可用宽度，再叠加左右 padding；
                // 否则 LazyVStack 只按内容理想宽度收缩，右边会多出一截空白。
                // 1.9.106：iPad 上内层列宽封顶 680pt、外层再居中，横屏不拉满整屏；
                // iPhone 上内层仍是 .infinity、外层居中满宽列不变。
                .frame(maxWidth: iPadLayout.isPad ? iPadLayout.maxReadingTextWidth : .infinity, alignment: .leading)
                .padding(.leading, leftPadding)
                .padding(.trailing, rightPadding)
                .padding(.top, CGFloat(topPadding) + windowSafeAreaInsets.top)
                .padding(.bottom, CGFloat(bottomPadding) + windowSafeAreaInsets.bottom + scrollHUDReservedBottom)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .coordinateSpace(name: "reader")
            // 精确滚动位置绑定（TH-M8）：面板关闭时按打开时的偏移精确恢复，
            // 并供重试核对；平时它只是跟随实际位置，不干预滚动。
            .scrollPosition($scrollPosition)
            .onPreferenceChange(ParagraphOffsetKey.self) { values in
                updateTopParagraphThrottled(values)
            }
            .onPreferenceChange(ScrollOffsetKey.self) { y in
                handleScroll(y)
            }
            .onPreferenceChange(DPBubbleFrameKey.self) { frames in
                dpBubbleFrames = frames
            }
            .gesture(
                SpatialTapGesture().onEnded { value in
                    handleTap(at: value.location)
                }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 40)
                    .onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        guard abs(dx) > 60, abs(dx) > abs(dy) * 1.5 else { return }
                        if dx < 0 {
                            if pageMode {
                                pageForward()
                            } else if index + 1 < chapters.count {
                                Haptics.tap()
                                Task { await loadChapter(index + 1) }
                            }
                        } else {
                            if pageMode {
                                pageBackward()
                            } else if index > 0 {
                                Haptics.tap()
                                // 1.9.133 13b：滚动回翻落上一章最后一页。
                                Task { await loadChapter(index - 1, startAtEnd: true) }
                            }
                        }
                    }
            )
            .onChange(of: restoreTarget) { target in
                guard let target else { return }
                // 问题 2-5：滚动复位（翻章/续读/搜索跳转/旋转恢复）期间暂缓标题切换，
                // 待 scrollTo / ScrollPosition 落稳后再按最终 y 结算一次。
                suppressTitleSwitch()
                // PF-37：滚动恢复统一为单次 ScrollPosition 替换，不再 0.12s + 0.3s
                // 两段定时器盲等。目标段已布局时直接按内容坐标一次定位；
                // 未布局时 scrollTo 一次触发布局，布局就绪后由 updateTopParagraph
                // 的待恢复分支一次定位（带 2s 过期兜底，不一直挂起）。
                // 旋转恢复走待恢复分支：它要按段内 UTF-16 偏移定位，不能先按
                // 段首贴顶，这里只 scrollTo 让锚点段布局。
                restoreTarget = nil
                // 1.9.133 13b 哨兵：restoreTarget == paragraphs.count 表示
                // 落本章说锚点（段号只到 count - 1，不会撞上）；无评论时锚点
                // 不存在，scrollTo 是空操作，用户仍停在末段。
                if target >= paragraphs.count {
                    pendingRestoreTarget = nil
                    proxy.scrollTo("chapter-end", anchor: .top)
                    return
                }
                // PF-37：旋转恢复若已被 updateTopParagraph 提前应用过（偏好更新
                // 先于 onChange 到达），不再按段首重定位，避免抵消段内偏移。
                if rotationAppliedParagraph == target,
                   Date().timeIntervalSince(rotationAppliedAt) < 2 {
                    return
                }
                if target < 0 {
                    pendingRestoreTarget = nil
                    proxy.scrollTo("title", anchor: .top)
                    return
                }
                if rotationAnchorParagraph == target {
                    proxy.scrollTo(target, anchor: .top)
                    return
                }
                if let minY = offsetsBox.values[target], let point = scrollPosition.point {
                    // 段落内容坐标 = 当前滚动偏移 + 视口相对位置（minY）。
                    scrollPosition = ScrollPosition(point: CGPoint(x: point.x, y: point.y + minY))
                    return
                }
                pendingRestoreTarget = target
                pendingRestoreTargetArmedAt = Date()
                proxy.scrollTo(target, anchor: .top)
            }
        }
    }

    // MARK: - 二期 无缝接章·滚动

    /// 无缝滚动流生效条件：开关开 + 滚动模式（二期）。
    private var seamlessActive: Bool {
        seamlessReading && turnMode == "scroll"
    }

    /// 三期 分页真页流生效条件：开关开 + 分页类模式（curl/slide/
    /// cover/fold/vertical/ripple/fade/none 全覆盖）；关 seamless
    /// 回退旧边界挂起换章。
    private var pagedSeamlessActive: Bool {
        seamlessReading && turnMode != "scroll"
    }

    /// 邻章材料驻留条件（三期泛化）：滚动流与分页页流共用同一份
    /// sections 材料（正文+段评+热评+本章说种子），模式切换不重拉。
    private var seamlessMaterialActive: Bool { seamlessReading }

    /// 当前章 live 态拼成的 section（渲染覆盖快照，评论回填实时可见）。
    private var liveSection: ReaderSection {
        ReaderSection(
            chapterIndex: index,
            title: chapterTitle,
            paragraphs: paragraphs,
            markers: interactionMarkers ? dpMarkers : [],
            cards: interactionMarkers ? dpCards : [],
            discussions: (interactionHot || interactionChapter) ? discussions : [],
            discussionsComplete: discussionsCompleteChapter == index,
            failedParagraphs: discussionsFailedParagraphs,
            authorNote: interactionAuthor
                && chapterInteractionChapter == index
                ? chapterInteractionResult.authorNote : nil,
            authorNoteComments: interactionAuthor
                && chapterInteractionChapter == index
                ? (chapterInteractionResult.authorNoteComments?.comments ?? [])
                : [],
            state: .ready
        )
    }

    private var sectionStyle: ReaderSectionStyle {
        ReaderSectionStyle(
            fontName: fontName, fontSize: fontSize, lineHeight: lineHeight,
            letterSpacing: letterSpacing, textAlignment: textAlignment,
            firstLineIndent: firstLineIndent, paragraphSpacing: paragraphSpacing,
            titleScale: titleScale, theme: theme, palette: palette,
            glassTint: glassTint, bubbleConfig: bubbleConfig, hotTemplate: hotTemplate,
            css: cssResolved, cssDark: cssDark
        )
    }

    /// 以当前章为中心重建驻留窗口（上屏/跳章/开关切换时）。
    /// 1.9.168 邻章常驻：窗口内已备齐的邻章材料与装配任务保留，
    /// 只取消窗口外任务、淘汰超窗 section，不再整窗推倒重建。
    private func resetSeamlessSections() {
        sectionOffsetsBox.values = [:]
        pendingPrependAnchor = nil
        pendingPrependOffset = nil
        guard seamlessMaterialActive, !paragraphs.isEmpty else {
            sectionGeneration += 1
            for task in sectionTasks.values { task.cancel() }
            sectionTasks = [:]
            sections = []
            return
        }
        for (chapter, task) in sectionTasks where abs(chapter - index) > 1 {
            task.cancel()
            sectionTasks[chapter] = nil
        }
        let preserved = sections.filter {
            $0.chapterIndex != index && abs($0.chapterIndex - index) <= 1
        }
        sections = ReaderSectionStore.evict(
            preserved + [liveSection], current: index,
            keepRead: keepReadSections)
        ensureNeighborSections()
    }

    /// 卸载上方 section 前钉住锚点，布局后由 handleSectionOffsets
    /// 同量补偿 scrollPosition，视口不跳（与 prepend 共用机制）。
    private func armScrollCompensation() {
        // 分页页流没有滚动补偿概念，晋升/淘汰不钉锚点。
        guard seamlessActive, pendingPrependAnchor == nil else { return }
        let anchor = ChapterAnchor(chapter: index, paragraph: topParagraph)
        pendingPrependAnchor = anchor
        pendingPrependOffset = sectionOffsetsBox.values[anchor]
        pendingPrependArmedAt = Date()
    }

    /// 补齐相邻章：下一章恒预接；上一章 keepRead 开或分页页流时恒备
    /// （1.9.168 回翻高频，上一章现成页面常驻、切章只换页面）。
    private func ensureNeighborSections() {
        guard seamlessMaterialActive else { return }
        if index + 1 < chapters.count {
            loadSectionIfNeeded(chapter: index + 1)
        }
        if keepReadSections || pagedSeamlessActive, index > 0 {
            loadSectionIfNeeded(chapter: index - 1)
        }
        // 窗口外装配任务取消，不抢当前章/邻章名额（滚动 keepRead 长窗除外）。
        if pagedSeamlessActive {
            for (chapter, task) in sectionTasks where abs(chapter - index) > 1 {
                task.cancel()
                sectionTasks[chapter] = nil
            }
            for (chapter, task) in flowLayoutBox.prepareTasks where abs(chapter - index) > 1 {
                task.cancel()
                flowLayoutBox.prepareTasks[chapter] = nil
                flowLayoutBox.prepareKeys[chapter] = nil
            }
        }
        if keepReadSections || pagedSeamlessActive {
            armScrollCompensation()
            sections = ReaderSectionStore.evict(sections, current: index, keepRead: keepReadSections)
        }
    }

    /// 邻章材料是否未齐：markers 未知空、或热评未覆盖全部段。
    /// 真无段评（settled）与关掉的组不算未齐。
    private func sectionMaterialIncomplete(_ section: ReaderSection) -> Bool {
        guard localFileBook == nil else { return false }
        if needsMarkers, section.markers.isEmpty,
           !markersSettledChapters.contains(section.chapterIndex) {
            return true
        }
        if needsDiscussions, !section.markers.isEmpty,
           !(section.discussionsComplete
             && hotCoverageComplete(markers: section.markers,
                                    discussions: section.discussions)) {
            return true
        }
        return false
    }

    private func loadSectionIfNeeded(chapter: Int, force: Bool = false) {
        guard seamlessMaterialActive, chapters.indices.contains(chapter), chapter != index else { return }
        if let existing = sections.first(where: { $0.chapterIndex == chapter }) {
            if existing.state == .ready {
                if sectionMaterialIncomplete(existing) {
                    // section 未齐允许后台补拉重备包：保留现成页面，
                    // 不换 loading 占位；补齐后 upsert + 重备排版包。
                    // 节流 15 秒防 ensureNeighbor 高频触发连打。
                    guard sectionTasks[chapter] == nil else { return }
                    if !force, let last = sectionMaterialRetryAt[chapter],
                       Date().timeIntervalSince(last) < 15 { return }
                    sectionMaterialRetryAt[chapter] = Date()
                    startSectionMaterialTask(chapter: chapter,
                                             title: chapters[chapter].title)
                    return
                }
                if !force { return }
            }
            if existing.state == .loading, sectionTasks[chapter] != nil, !force { return }
        }
        let title = chapters[chapter].title
        let isPrepend = seamlessActive && (sections.first?.chapterIndex ?? chapter) > chapter
        if isPrepend {
            // prepend 前钉住当前锚点段屏内位置，布局后补偿防跳动。
            let anchor = ChapterAnchor(chapter: index, paragraph: topParagraph)
            pendingPrependAnchor = anchor
            pendingPrependOffset = sectionOffsetsBox.values[anchor]
            pendingPrependArmedAt = Date()
        }
        sections = ReaderSectionStore.upsert(
            ReaderSection(chapterIndex: chapter, title: title, state: .loading),
            into: sections
        )
        if keepReadSections || sections.count > ReaderSectionStore.maxResidentSections {
            sections = ReaderSectionStore.evict(sections, current: index, keepRead: keepReadSections)
        }
        startSectionMaterialTask(chapter: chapter, title: title)
    }

    /// 邻章材料装配任务（首装与未齐补拉共用）：完成 upsert 材料
    /// 并后台重备排版包；期间已晋升为当前章则转差集补拉上屏。
    private func startSectionMaterialTask(chapter: Int, title: String) {
        sectionTasks[chapter]?.cancel()
        let generation = sectionGeneration
        let bookUrl = book.bookUrl
        sectionTasks[chapter] = Task {
            let section = await fetchSectionMaterial(chapter: chapter, title: title)
            guard !Task.isCancelled, generation == sectionGeneration,
                  bookUrl == book.bookUrl, seamlessMaterialActive else { return }
            sectionTasks[chapter] = nil
            // 装配期间用户已滚进该章并晋升：live 态为准，不覆盖；
            // 材料已落盘，当前章未齐主动差集补拉合并上屏。
            guard chapter != index else {
                // 预取完成时已是当前章：材料直接并集上屏（不只落盘
                // 等差集重拉），未齐再差集补拉。
                if section.state == .ready {
                    mergeCommentMaterialIntoCurrent(
                        chapter: chapter, markers: section.markers,
                        cards: section.cards,
                        discussions: section.discussions,
                        discussionsComplete: section.discussionsComplete,
                        failedParagraphs: section.failedParagraphs)
                }
                retriggerCurrentChapterHotDiff()
                return
            }
            // 补拉失败/材料变差不覆盖已有 ready section：只增不减合并，
            // 空 markers/更少热评不把现成页面换差。
            var mergedSection = section
            if let existing = sections.first(where: {
                $0.chapterIndex == chapter && $0.state == .ready
            }) {
                guard section.state == .ready else { return }
                if mergedSection.markers.isEmpty, !existing.markers.isEmpty {
                    mergedSection.markers = existing.markers
                    mergedSection.cards = existing.cards
                }
                let freshParagraphs = Set(
                    mergedSection.discussions.map { $0.marker.paragraph })
                let kept = existing.discussions.filter {
                    !freshParagraphs.contains($0.marker.paragraph)
                }
                if !kept.isEmpty {
                    mergedSection.discussions = ParagraphDiscussion.normalized(
                        mergedSection.discussions + kept)
                }
                mergedSection.discussionsComplete =
                    (section.discussionsComplete || existing.discussionsComplete)
                    && hotCoverageComplete(markers: mergedSection.markers,
                                           discussions: mergedSection.discussions)
            }
            armScrollCompensation()
            sections = ReaderSectionStore.upsert(mergedSection, into: sections)
            if keepReadSections || sections.count > ReaderSectionStore.maxResidentSections {
                sections = ReaderSectionStore.evict(sections, current: index, keepRead: keepReadSections)
            }
            // 1.9.168 邻章现成页面常驻：材料一就绪就在后台任务里
            // 把排版包备齐（卡图渲染+分页），body 只读现成包，
            // 翻到章末/章首直接换页面、零回填零现场排版。
            if mergedSection.state == .ready, pagedSeamlessActive,
               curlViewSize.width > 1, curlViewSize.height > 1 {
                let config = curlLayoutConfig(title: mergedSection.title)
                let size = curlLayoutSize(config: config)
                await prepareFlowChapterBundle(section: mergedSection, size: size)
            }
        }
    }

    /// 邻章材料装配：正文先查缓存（ChapterPack/旧缓存同口径）再拉取，
    /// 评论先用数据包种子、缺了后台补段评+热评批量；失败降级为
    /// failed 占位可重试，绝不阻塞当前章阅读。
    private func fetchSectionMaterial(chapter: Int, title: String) async -> ReaderSection {
        guard let provider else {
            return ReaderSection(chapterIndex: chapter, title: title,
                                 state: .failed("本章加载失败，请重试"))
        }
        // 作者说组与正文/段评/热评并行（邻章装配传 .preload 分道）：
        // 关 author 不发；无接口返回空不造假，空不算未齐。
        let authorTask: Task<ChapterInteractionResult, Never>? =
            (interactionAuthor && provider.supportsChapterInteraction
             && localFileBook == nil
             && authorNoteByChapter[chapter] == nil)
            ? Task { await provider.chapterInteraction(index: chapter, priority: .preload) }
            : nil
        var text: String?
        if localFileBook == nil,
           let cached = ReaderCache.loadChapter(bookUrl: book.bookUrl, index: chapter, convert: convertMode),
           cached.title.isEmpty || cached.title == title {
            text = cached.text
        }
        if text == nil {
            do {
                let fetched = try await provider.content(
                    index: chapter, convert: convertMode.isEmpty ? nil : convertMode,
                    priority: .preload)
                if ReaderKeyPrompt.isPrompt(fetched) {
                    return ReaderSection(chapterIndex: chapter, title: title,
                                         state: .failed("这个书源需要密钥，请到书源管理填写后再阅读"))
                }
                text = fetched
                if localFileBook == nil {
                    ReaderCache.saveChapter(bookUrl: book.bookUrl, index: chapter,
                                            title: title, text: fetched, convert: convertMode)
                }
            } catch {
                return ReaderSection(chapterIndex: chapter, title: title,
                                     state: .failed("本章加载失败：\(error.localizedDescription)"))
            }
        }
        var rawText = text ?? ""
        if provider.kind == .local,
           rawText.hasPrefix("@html:") || rawText.contains("<") {
            rawText = LocalDpParser.parse(rawText).text
        }
        let sectionParagraphs = rawText.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var section = ReaderSection(
            chapterIndex: chapter, title: title,
            paragraphs: sectionParagraphs, state: .ready
        )
        // 评论种子：数据包 identity 与当前来源同源才用
        // （sameCommentSource 等价口径，切线不丢种子、切源不串章）。
        if localFileBook == nil,
           let pack = ReaderCache.loadChapterPack(bookUrl: book.bookUrl, index: chapter),
           ReaderCache.sameCommentSource(pack.identity, provider.commentCacheIdentity) {
            section.markers = pack.markers ?? []
            section.cards = pack.dpCards
            section.discussions = pack.discussions ?? []
            // complete 认实际覆盖，不只认数据包旧标记。
            section.discussionsComplete = pack.discussionsComplete
                && hotCoverageComplete(markers: section.markers,
                                       discussions: section.discussions)
            section.failedParagraphs = pack.failedParagraphs
        }
        // 1.9.168 邻章整包备齐：缺段评补段评（单项失败留空），
        // 热评/本章说走 fetchHotData 整章批量第一路+差集补齐
        // （本地书源自动逐段回退），预加载优先级分道不抢当前章。
        // 备齐的邻章晋升时零回填；没备齐才在晋升后补差集。
        if needsMarkers, section.markers.isEmpty, localFileBook == nil,
           !markersSettledChapters.contains(chapter) {
            if let result = try? await dedupedCommentRequest(
                key: "dp#\(book.bookUrl)#\(chapter)#\(provider.commentCacheIdentity)"
            ) { try await provider.paragraphComments(index: chapter, priority: .preload) } {
                // 单次空成功不记 settled（真空须两次确认，见
                // noteMarkersResult）；失败（nil）是未知，同样不记。
                noteMarkersResult(chapter: chapter, markers: result.markers)
                if !result.markers.isEmpty || !result.cards.isEmpty {
                    section.markers = DpMarker.normalized(result.markers)
                    section.cards = provider.kind == .server ? DpCard.normalized(result.cards) : []
                    if result.cacheSavedAt == nil {
                        ReaderCache.saveDPAuthoritative(
                            bookUrl: book.bookUrl, index: chapter,
                            markers: section.markers, cards: section.cards,
                            identity: provider.commentCacheIdentity)
                    }
                }
            }
        }
        if (interactionHot || interactionChapter),
           !section.markers.isEmpty,
           !(section.discussionsComplete
             && hotCoverageComplete(markers: section.markers,
                                    discussions: section.discussions)),
           localFileBook == nil {
            let hot = await fetchHotData(
                markers: section.markers, chapter: chapter,
                provider: provider, bookUrl: book.bookUrl, priority: .preload)
            if !hot.discussions.isEmpty || hot.complete {
                // 只增不减合并种子，空结果不覆盖已有讨论。
                let fresh = Set(hot.discussions.map { $0.marker.paragraph })
                let kept = section.discussions.filter { !fresh.contains($0.marker.paragraph) }
                section.discussions = ParagraphDiscussion.normalized(kept + hot.discussions)
                section.failedParagraphs = hot.failedParagraphs
                section.discussionsComplete = hot.complete
            }
        }
        // 作者说进邻章 section bundle（字典暂存保留兼容晋升种子）。
        if let authorTask {
            let authorResult = await authorTask.value
            if !Task.isCancelled {
                authorNoteByChapter[chapter] = authorResult
                section.authorNote = authorResult.authorNote
                section.authorNoteComments =
                    authorResult.authorNoteComments?.comments ?? []
            }
        } else if let cachedAuthor = authorNoteByChapter[chapter] {
            section.authorNote = cachedAuthor.authorNote
            section.authorNoteComments =
                cachedAuthor.authorNoteComments?.comments ?? []
        }
        return section
    }

    /// 滚进邻章时晋升为当前章：旧章 live 态先落快照，新章材料直接
    /// 上 live 态（不走 loadChapter、不重载、不清评论），随后单路回填
    /// 补齐评论、预加载补位、进度按复合锚点结算（格式不变）。
    private func promoteSection(chapter: Int, paragraph: Int) {
        guard chapter != index,
              let section = sections.first(where: { $0.chapterIndex == chapter }),
              section.state == .ready else { return }
        sections = ReaderSectionStore.upsert(liveSection, into: sections)
        index = chapter
        paragraphs = section.paragraphs
        // 晋升种子按组门控进 live 态；作者说从邻章 bundle 暂存
        // 种子进 live（关 author 不显示，数据留暂存重开即用）。
        dpMarkers = needsMarkers ? section.markers : []
        dpCards = interactionMarkers ? section.cards : []
        discussions = needsDiscussions ? section.discussions : []
        if section.authorNote != nil || !section.authorNoteComments.isEmpty {
            chapterInteractionChapter = chapter
            chapterInteractionResult = ChapterInteractionResult(
                authorNote: section.authorNote,
                authorNoteComments: section.authorNoteComments.isEmpty
                    ? nil
                    : ChapterCommentsPage(comments: section.authorNoteComments))
            authorNoteByChapter[chapter] = chapterInteractionResult
        } else if let authorResult = authorNoteByChapter[chapter] {
            chapterInteractionChapter = chapter
            chapterInteractionResult = authorResult
        }
        discussionsCompleteChapter = discussionsGroupComplete(
            chapter: chapter, markers: section.markers,
            discussions: section.discussions,
            completeFlag: section.discussionsComplete)
            ? chapter : -1
        discussionsFailedParagraphs = section.failedParagraphs
        discussionsLoadedChapter = discussions.isEmpty ? -1 : chapter
        discussionsFetchingChapter = -1
        discussionsFetchFailedChapter = -1
        // 换章快速重试档位清零；章末意图先清，分页晋升再按落点写。
        resetHotRetry()
        wantsLastPage = false
        discussionsMarkerFingerprint = ReaderCache.markerFingerprint(section.markers)
        revealedCommentParagraphs = interactionMarkers
            ? Set(section.markers.map(\.paragraph)) : []
        if interactionChapter, !section.discussions.isEmpty {
            revealedCommentParagraphs.insert(section.paragraphs.count)
        }
        cachedTotalChars = section.charCount
        layoutBodyParagraphsHash = CurlLayoutDiskCache.sha256Hex(
            section.paragraphs.joined(separator: "\n"))
        // 阶段1：晋升快照直接由 section 材料生成并与盘上种子合并，
        // 不再只靠重读盘（未落盘/identity 变化时晋升瞬间卡片全没）。
        var promoted = takeLayoutExtrasSnapshot(chapter: chapter)
        if interactionMarkers, promoted.markers.isEmpty { promoted.markers = section.markers }
        if interactionMarkers, promoted.cards.isEmpty { promoted.cards = section.cards }
        if interactionChapter, promoted.top3Markers.isEmpty {
            promoted.top3Markers = section.markers
        }
        let promotedParagraphs = Set(promoted.discussions.map { $0.marker.paragraph })
        let promotedExtra = section.discussions.filter {
            !promotedParagraphs.contains($0.marker.paragraph)
        }
        if interactionHot, !promotedExtra.isEmpty {
            promoted.discussions = ParagraphDiscussion.normalized(
                promoted.discussions + promotedExtra)
        }
        if interactionChapter {
            let top3Paragraphs = Set(promoted.top3Discussions.map { $0.marker.paragraph })
            let top3Extra = section.discussions.filter {
                !top3Paragraphs.contains($0.marker.paragraph)
            }
            if !top3Extra.isEmpty {
                promoted.top3Discussions = ParagraphDiscussion.normalized(
                    promoted.top3Discussions + top3Extra)
            }
        }
        if promoted.discussions.isEmpty && promoted.top3Discussions.isEmpty {
            promoted.top3State = Top3DiscussionState(
                complete: section.discussionsComplete
                    && markersKnown(chapter: chapter, markers: section.markers),
                failedParagraphs: section.failedParagraphs)
        }
        layoutExtrasSnapshot = promoted
        // 加固：晋升快照材料与邻章包一致时认邻章包 layout，
        // 跳过首次重排（attemptedKey 钉住当前准备 key，快照再变
        // key 变自动重排）；材料不一致不认，走正常后台准备。
        if pagedSeamlessActive, curlViewSize.width > 1, curlViewSize.height > 1,
           let bundle = flowLayoutBox.bundles[chapter]?.bundle,
           !bundle.pages.isEmpty {
            let size = curlLayoutSize(config: curlLayoutConfig(title: section.title))
            let snapshotMarkers = DpMarker.normalized(
                promoted.markers + promoted.top3Markers)
            let snapshotDiscussions = ParagraphDiscussion.normalized(
                promoted.discussions + promoted.top3Discussions)
            let materialsMatch =
                (!(interactionMarkers || interactionChapter)
                 || snapshotMarkers == DpMarker.normalized(section.markers))
                && (!interactionMarkers
                    || DpCard.normalized(promoted.cards)
                        == DpCard.normalized(section.cards))
                && (!interactionMarkers
                    || Set(promoted.cardImages.keys)
                        == Set(cleanedCardImages(for: section.cards).keys))
                && (!(interactionHot || interactionChapter)
                    || snapshotDiscussions
                        == ParagraphDiscussion.normalized(section.discussions))
                && promoted.top3State.complete == section.discussionsComplete
                && promoted.top3State.failedParagraphs == section.failedParagraphs
                && abs(bundle.layout.textContainer.size.width - size.width) < 1
            if materialsMatch {
                lastCurlLayout = bundle.layout
                lastCurlLayoutChapter = chapter
                pageStarts = bundle.pages.map(\.start)
                chapterPageCount = max(1, bundle.pages.count)
                curlLayoutPrepareBox.attemptedKey = curlLayoutPrepareKey(size: size)
            }
        }
        loadedBookUrl = book.bookUrl
        loadedIndex = chapter
        displayedChapterTitle = chapterTitle
        titleScrolledOut = false
        topParagraph = min(max(0, paragraph), max(0, paragraphs.count - 1))
        pendingChapters += 1
        if keepReadSections {
            armScrollCompensation()
            sections = ReaderSectionStore.evict(sections, current: index, keepRead: keepReadSections)
        }
        ensureNeighborSections()
        // 1.9.168 零回填晋升：邻章 bundle 已备齐（无段评或热评完整）
        // 直接整包交付，不再 refreshParagraphComments 回填重排；
        // 没备齐才补差集。预加载只补新窗口缺口。作者说空不算未齐，
        // 关掉的组不算未齐。
        // 整包齐判定：markers 未知空不算齐（真空 settled 才算），
        // 神评/本章说任一组开，discussions 都须覆盖全部段才算齐
        // （只开本章说时 Top-3 未齐不许整包定稿冻结）；未齐不
        // 定稿，后台差集补齐上屏并重排落本章说最后一页。
        let bundleComplete = discussionsGroupComplete(
            chapter: chapter, markers: section.markers,
            discussions: section.discussions,
            completeFlag: section.discussionsComplete)
        if bundleComplete {
            wholeDeliveredChapter = chapter
            discussionsFetchedChapter = chapter
        } else {
            wholeDeliveredChapter = -1
            if section.markers.isEmpty {
                // markers 未知：先回填段评，到达后差集补热评/本章说。
                if needsMarkers { refreshParagraphComments() }
            } else if needsDiscussions {
                fetchChapterComments(section.markers)
            } else if needsMarkers {
                refreshParagraphComments()
            }
        }
        // 晋升后当前章排版后台准备（邻章包已备齐时 body 直接命中）。
        scheduleCurlLayoutPrepare()
        if dpCards.contains(where: { dpCardImages[$0.src] == nil }) {
            loadDpCardImages()
        }
        startPreload(after: chapter)
        scheduleSave()
    }

    // MARK: - 三期 分页真页流

    /// 邻章排版包：材料取 sections，排版包在材料就绪时已后台备齐
    /// （loadSectionIfNeeded），body 只读指纹盒现成包。上一章与
    /// 下一章恒入流；没备齐的邻章放一页占位原地等待替换，
    /// 不回退整章 loadChapter（1.9.168 孤岛邻章常驻）。
    private func flowNeighborChapters(
        size: CGSize, placeholderLayout: CurlChapterLayout
    ) -> [CurlFlowChapter] {
        guard pagedSeamlessActive else { return [] }
        var result: [CurlFlowChapter] = []
        for chapter in [index - 1, index + 1] {
            guard chapters.indices.contains(chapter) else { continue }
            if let section = sections.first(where: { $0.chapterIndex == chapter }),
               section.state == .ready, !section.paragraphs.isEmpty,
               let bundle = flowChapterBundlePeek(section: section, size: size) {
                result.append(bundle)
            } else {
                // body miss 只给占位页并触发邻章备包任务（async），
                // 不在 body 现排邻章（孤岛邻章常驻口径）。
                if let section = sections.first(where: { $0.chapterIndex == chapter }),
                   section.state == .ready, !section.paragraphs.isEmpty {
                    scheduleFlowChapterBundlePrepare(section: section, size: size)
                }
                result.append(CurlFlowChapter(
                    chapterIndex: chapter,
                    layout: placeholderLayout,
                    pages: [CurlPage(
                        kind: .placeholder,
                        glyphRange: NSRange(location: 0, length: 0),
                        pageTop: 0, start: 0, paragraph: 0)],
                    revealedBubbles: [],
                    isPlaceholder: true,
                    title: chapters[chapter].title
                ))
            }
        }
        return result
    }

    /// 已清洗卡图（内存 live 图优先，缺的读盘清洗图），邻章包与快照共用口径。
    private func cleanedCardImages(for cards: [DpCard]) -> [String: UIImage] {
        var images: [String: UIImage] = [:]
        let reference = UIColor(palette.hotCardFill)
        let accent = UIColor(palette.accent)
        for card in DpCard.normalized(cards) {
            if let image = dpCardImages[card.src] {
                images[card.src] = image
                continue
            }
            let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
            if let image = DpCardImageStore.shared.cleanedImage(
                namespace: namespace, reference: reference, accent: accent
            ) {
                images[card.src] = image
            }
        }
        return images
    }

    /// 邻章包指纹：内容（段号+条数、卡 src、热评 id+agree）+
    /// 尺寸/样式/四组开关，任一变了旧包不复用。
    private func flowChapterBundleFingerprint(section: ReaderSection, size: CGSize) -> String {
        let markerKey = DpMarker.normalized(section.markers)
            .map { "\($0.paragraph):\($0.count)" }.joined(separator: ",")
        let cardKey = DpCard.normalized(section.cards)
            .map { "\($0.paragraph):\($0.src)" }.joined(separator: ",")
        let hotKey = ParagraphDiscussion.normalized(section.discussions)
            .flatMap { d in d.comments.map { "\(d.marker.paragraph):\($0.id):\($0.agree)" } }
            .joined(separator: ",")
        return [
            book.bookUrl, String(section.chapterIndex), section.title,
            String(section.paragraphs.count), markerKey, cardKey, hotKey,
            section.discussionsComplete ? "1" : "0",
            section.failedParagraphs.map(String.init).joined(separator: ","),
            String(Int(size.width * 100)), String(Int(size.height * 100)),
            String(styleRevision), dpLayoutFingerprint, interactionGateKey,
        ].joined(separator: "|")
    }

    /// 邻章包 peek（body 只读）：指纹命中返回现成包，未命中 nil
    /// 给占位页，绝不在 body 拼全文/渲卡/分页。
    private func flowChapterBundlePeek(section: ReaderSection, size: CGSize) -> CurlFlowChapter? {
        let fingerprint = flowChapterBundleFingerprint(section: section, size: size)
        guard let cached = flowLayoutBox.bundles[section.chapterIndex],
              cached.fingerprint == fingerprint else { return nil }
        return cached.bundle
    }

    /// 触发邻章备包任务（body miss 时登记盒子去重，不写 @State）：
    /// 备包在任务里 async 拼 body/逐卡 yield/layoutOffMain 后台
    /// 分页，备齐 bump flowBundleRevision 换掉占位页。
    private func scheduleFlowChapterBundlePrepare(section: ReaderSection, size: CGSize) {
        let fingerprint = flowChapterBundleFingerprint(section: section, size: size)
        guard flowLayoutBox.prepareKeys[section.chapterIndex] != fingerprint else { return }
        flowLayoutBox.prepareKeys[section.chapterIndex] = fingerprint
        flowLayoutBox.prepareTasks[section.chapterIndex] = Task {
            await prepareFlowChapterBundle(section: section, size: size)
            if flowLayoutBox.prepareKeys[section.chapterIndex] == fingerprint {
                flowLayoutBox.prepareKeys[section.chapterIndex] = nil
                flowLayoutBox.prepareTasks[section.chapterIndex] = nil
            }
        }
    }

    /// 邻章备包（async，材料就绪/占位触发时跑）：四组门控输入
    /// 拼 body、逐卡预渲 yield、layoutOffMain 后台分页，成品存
    /// 指纹盒供 body peek。作者说不进卷页分页（无卡位），只进
    /// bundle 暂存 + 滚动显示。
    @discardableResult
    private func prepareFlowChapterBundle(section: ReaderSection, size: CGSize) async -> CurlFlowChapter? {
        let fingerprint = flowChapterBundleFingerprint(section: section, size: size)
        if let cached = flowLayoutBox.bundles[section.chapterIndex],
           cached.fingerprint == fingerprint {
            return cached.bundle
        }
        let gated = gatedLayoutInputs(
            markers: section.markers, cards: section.cards,
            discussions: section.discussions)
        let baseConfig = curlLayoutConfig(title: section.title)
        let body = await buildChapterLayoutBodyAsync(
            paragraphs: section.paragraphs,
            title: section.title,
            markers: gated.markers,
            cards: gated.cards,
            discussions: gated.discussions,
            top3Markers: gated.top3Markers,
            top3Discussions: gated.top3Discussions,
            top3State: Top3DiscussionState(
                complete: section.discussionsComplete,
                failedParagraphs: section.failedParagraphs
            ),
            // 邻章包带已清洗卡图，图卡在邻章页不再恒 pending。
            sourceImages: cleanedCardImages(for: gated.cards),
            cardWidth: max(140, size.width),
            chapter: section.chapterIndex
        )
        guard !Task.isCancelled else { return nil }
        let config = configWithCards(
            baseConfig,
            cardImages: body.cardImages, cardWidth: body.cardWidth,
            cardIdentities: body.cardIdentities, cardsPending: body.cardsPending,
            top3Paragraph: section.paragraphs.count
        )
        let layout = await CurlPaginator.layoutOffMain(
            text: body.text, size: size, config: config,
            paragraphMap: body.paragraphMap,
            textHash: CurlLayoutDiskCache.sha256Hex(body.text)
        )
        guard !layout.pages.isEmpty, !Task.isCancelled else { return nil }
        var bundle = CurlFlowChapter(
            chapterIndex: section.chapterIndex,
            layout: layout,
            pages: layout.pages,
            revealedBubbles: interactionMarkers
                ? Set(section.markers.map(\.paragraph))
                    .union(interactionChapter ? [section.paragraphs.count] : [])
                : (interactionChapter ? [section.paragraphs.count] : [])
        )
        bundle.revision = String(CurlLayoutDiskCache.stableHash(fingerprint).prefix(12))
        flowLayoutBox.bundles[section.chapterIndex] = (fingerprint, bundle)
        // 只留当前章 ±1 的包，窗口滑动后旧包释放（产物在盘上）。
        flowLayoutBox.bundles = flowLayoutBox.bundles.filter {
            abs($0.key - index) <= 1
        }
        flowBundleRevision += 1
        return bundle
    }

    /// 页流落点在邻章：晋升为当前章（与二期滚动晋升同口径——
    /// live 态换材料、评论单路回填、预加载补位、进度复合锚点结算），
    /// 再按落点页结算页码/标题/HUD。窗口随后静默重心到新当前章，
    /// 画面停在同一页不动画、不闪。
    private func promotePagedChapter(chapter: Int, localPage: Int, paragraph: Int, pageCount: Int = 0, pageStart: Int = 0, atChapterEnd: Bool) {
        guard pagedSeamlessActive, chapter != index,
              sections.contains(where: { $0.chapterIndex == chapter && $0.state == .ready })
        else { return }
        promoteSection(chapter: chapter, paragraph: paragraph)
        guard index == chapter else { return }
        // 1.9.171 落点钉死：用真实落点页（跨章翻页即上章末页/
        // 下章首页，点气泡即所在页），同时写齐定位锚点——旧代码
        // 漏写 curlTargetOffset/lastCurlChapter，.task 拿旧章偏移
        // 在新章页表重算，把落点覆盖成中间页。
        let landed = pageCount > 0
            ? min(max(0, localPage), pageCount - 1)
            : max(0, localPage)
        curlPageIndex = landed
        chapterPage = landed + 1
        if pageCount > 0 { chapterPageCount = pageCount }
        curlPageStartOffset = pageStart
        curlTargetOffset = pageStart
        lastCurlChapter = chapter
        flowLandedChapter = chapter
        // 落章末记意图不写死 false：快照合并/重排后 .task 仍落
        // 最后一页（本章说页）；用户章内往前翻 onPageChanged 清零，不粘。
        wantsLastPage = atChapterEnd
        restoreTarget = nil
        titleScrolledOut = landed > 0
        titlePageSynced = true
        displayedChapterTitle = chapterTitle
        lastScrollAt = Date()
        if chapterProgressFraction >= effectivePreloadThreshold {
            ensureNextChapterPrefetched()
        }
        scheduleSave()
        settleDisplayedTitle()
    }

    /// 无缝流偏移上报（节流合批）：prepend 补偿、顶段锚点结算、
    /// 跨章晋升、接章触发、进度保存。
    private func handleSectionOffsetsThrottled(_ values: [ChapterAnchor: CGFloat]) {
        sectionOffsetsBox.values = values
        let now = Date()
        guard now >= sectionTopThrottleDeadline else {
            pendingSectionOffsets = values
            guard sectionTopFlushTask == nil else { return }
            sectionTopFlushTask = Task {
                try? await Task.sleep(nanoseconds: 100_000_000)
                sectionTopFlushTask = nil
                if let pending = pendingSectionOffsets {
                    pendingSectionOffsets = nil
                    handleSectionOffsets(pending)
                }
            }
            return
        }
        sectionTopThrottleDeadline = now.addingTimeInterval(0.1)
        handleSectionOffsets(values)
    }

    private func handleSectionOffsets(_ values: [ChapterAnchor: CGFloat]) {
        sectionOffsetsBox.values = values
        // prepend 补偿：锚点段被新插入的上一章顶下去多少，滚动同量
        // 下移多少，正在看的段回到原屏内位置；2 秒过期不补偿。
        if let anchor = pendingPrependAnchor {
            if Date().timeIntervalSince(pendingPrependArmedAt) > 2 {
                pendingPrependAnchor = nil
                pendingPrependOffset = nil
            } else if let minY = values[anchor],
                      let before = pendingPrependOffset,
                      let point = scrollPosition.point {
                let delta = minY - before
                if abs(delta) > 0.5 {
                    scrollPosition = ScrollPosition(
                        point: CGPoint(x: point.x, y: point.y + delta))
                }
                pendingPrependAnchor = nil
                pendingPrependOffset = nil
            }
        }
        let visible = values.filter { $0.value <= 140 && $0.value > -500 }
        let candidate = visible.max { $0.value < $1.value }?.key
            ?? values.min { $0.value < $1.value }?.key
        guard let candidate else { return }
        if candidate.chapter != index {
            promoteSection(chapter: candidate.chapter, paragraph: candidate.paragraph)
        } else if candidate.paragraph != topParagraph {
            topParagraph = candidate.paragraph
            curlPageStartOffset = plainOffset(ofParagraph: candidate.paragraph)
            if !paragraphs.isEmpty, chapterProgressFraction >= effectivePreloadThreshold {
                ensureNextChapterPrefetched()
            }
            scheduleSave()
        }
        // keepRead 关：滚过本章开头后再卸载已读 section（带补偿），
        // 刚跨章时不抽走视口上方内容。
        if !keepReadSections, candidate.chapter == index, candidate.paragraph > 6,
           sections.contains(where: { $0.chapterIndex < index }) {
            armScrollCompensation()
            sections = ReaderSectionStore.evict(
                sections, current: index, keepRead: keepReadSections)
        }
        // 接章触发：近流尾 append、近流首 prepend（keepRead 开时）。
        if ReaderSectionStore.shouldAppend(
            sections: sections, anchor: candidate, chapterCount: chapters.count),
           let last = sections.last {
            loadSectionIfNeeded(chapter: last.chapterIndex + 1)
        }
        if ReaderSectionStore.shouldPrepend(
            sections: sections, anchor: candidate, keepRead: keepReadSections),
           let first = sections.first {
            loadSectionIfNeeded(chapter: first.chapterIndex - 1)
        }
    }

    private func openSectionBubble(anchor: ChapterAnchor, marker: DpMarker, quote: String) {
        lastDPTap = Date()
        // 面板按当前章取数：邻章气泡先晋升该章再开面板，不串章。
        if anchor.chapter != index {
            promoteSection(chapter: anchor.chapter, paragraph: max(0, anchor.paragraph))
        }
        dpPanelQuote = quote
        dpPanelTarget = marker
    }

    private func openSectionHot(anchor: ChapterAnchor, marker: DpMarker) {
        if anchor.chapter != index {
            promoteSection(chapter: anchor.chapter, paragraph: max(0, anchor.paragraph))
        }
        openDpPanel(marker)
    }

    /// 无缝流 section 显示门控：关气泡只清 cards 并靠
    /// showBubbles 隐藏气泡按钮，markers 保留供本章说组
    /// （旧口径清 markers 会连带让章末本章说消失）；
    /// 神评/本章说都关才清 discussions。
    private func gatedSection(_ section: ReaderSection, live: ReaderSection) -> ReaderSection {
        var copy = section.chapterIndex == index ? live : section
        if !interactionMarkers { copy.cards = [] }
        if !interactionHot && !interactionChapter { copy.discussions = [] }
        if !interactionAuthor {
            copy.authorNote = nil
            copy.authorNoteComments = []
        }
        return copy
    }

    /// 无缝流正文：同一 LazyVStack 多 section，大标题进流，
    /// 「下一章 →」按钮删除（流自然接续），关开关回退单章 content。
    private var seamlessContent: some View {
        let style = sectionStyle
        let live = liveSection
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: max(0, fontSize * paragraphSpacing)) {
                    Color.clear
                        .frame(height: 0)
                        .background(
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ScrollOffsetKey.self,
                                    value: geometry.frame(in: .named("reader")).minY
                                )
                            }
                        )
                    ForEach(sections) { section in
                        ReaderSectionView(
                            section: gatedSection(section, live: live),
                            isCurrent: section.chapterIndex == index,
                            style: style,
                            provider: provider,
                            revealed: { paragraph in
                                section.chapterIndex != index || isCommentRevealed(paragraph)
                            },
                            ttsHighlightParagraph: (tts.speaking && tts.followReading)
                                ? tts.currentParagraphIndex : nil,
                            visibleCards: { paragraph, cards in
                                interactionMarkers ? visibleCards(for: paragraph, from: cards) : []
                            },
                            shouldShowHot: { paragraph, cards, hot in
                                interactionHot && shouldShowHot(paragraph: paragraph, cards: cards, hot: hot)
                            },
                            onBubble: { anchor, marker, quote in
                                openSectionBubble(anchor: anchor, marker: marker, quote: quote)
                            },
                            onHot: { anchor, marker in
                                openSectionHot(anchor: anchor, marker: marker)
                            },
                            onOpenAll: { chapter in
                                if chapter != index {
                                    promoteSection(chapter: chapter, paragraph: 0)
                                }
                                showAllCommentsSheet = true
                            },
                            onRetrySection: { chapter in
                                loadSectionIfNeeded(chapter: chapter, force: true)
                            },
                            onRetryComments: { chapter in
                                if chapter == index {
                                    fetchChapterComments(sortedMarkers, force: true)
                                } else {
                                    loadSectionIfNeeded(chapter: chapter, force: true)
                                }
                            },
                            onQuote: { quote in
                                quickQuote = quote
                                showQuickNote = true
                            },
                            showChapterComments: interactionChapter,
                            showBubbles: interactionMarkers
                        )
                        // 作者说（无缝滚动）：section bundle 为主、
                        // 按章暂存兜底，在该章 section 后显示。
                        if interactionAuthor,
                           let authorNote = section.authorNote
                               ?? authorNoteByChapter[section.chapterIndex]?.authorNote,
                           !authorNote.isEmpty {
                            AuthorNoteSection(
                                note: authorNote,
                                comments: section.authorNoteComments.isEmpty
                                    ? (authorNoteByChapter[section.chapterIndex]?
                                        .authorNoteComments?.comments ?? [])
                                    : section.authorNoteComments,
                                theme: theme, palette: palette,
                                mediaURL: { provider?.mediaURL($0) }
                            )
                            .padding(.top, 10)
                        }
                    }
                    if let last = sections.last, last.chapterIndex + 1 >= chapters.count {
                        Text("已是最后一章")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(palette.text.opacity(0.7))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 34)
                    }
                }
                .frame(maxWidth: iPadLayout.isPad ? iPadLayout.maxReadingTextWidth : .infinity,
                       alignment: .leading)
                .padding(.leading, leftPadding)
                .padding(.trailing, rightPadding)
                .padding(.top, CGFloat(topPadding) + windowSafeAreaInsets.top)
                .padding(.bottom, CGFloat(bottomPadding) + windowSafeAreaInsets.bottom
                         + scrollHUDReservedBottom)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .coordinateSpace(name: "reader")
            .scrollPosition($scrollPosition)
            .onPreferenceChange(SectionParagraphOffsetKey.self) { values in
                handleSectionOffsetsThrottled(values)
            }
            .onPreferenceChange(ScrollOffsetKey.self) { y in
                handleScroll(y)
            }
            .gesture(
                SpatialTapGesture().onEnded { value in
                    handleTap(at: value.location)
                }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 40)
                    .onEnded { value in
                        // 横滑在无缝流里按页翻动（跨章同流），不再换章。
                        let dx = value.translation.width
                        let dy = value.translation.height
                        guard abs(dx) > 60, abs(dx) > abs(dy) * 1.5 else { return }
                        if dx < 0 {
                            pageForwardSeamless(proxy: proxy)
                        } else {
                            pageBackwardSeamless(proxy: proxy)
                        }
                    }
            )
            .onChange(of: restoreTarget) { target in
                guard let target else { return }
                suppressTitleSwitch()
                restoreTarget = nil
                if target >= paragraphs.count {
                    pendingRestoreTarget = nil
                    proxy.scrollTo(ChapterAnchor.endID(chapter: index), anchor: .top)
                    return
                }
                if target < 0 {
                    pendingRestoreTarget = nil
                    proxy.scrollTo(ChapterAnchor.titleID(chapter: index), anchor: .top)
                    return
                }
                let anchor = ChapterAnchor(chapter: index, paragraph: target)
                if let minY = sectionOffsetsBox.values[anchor],
                   let point = scrollPosition.point {
                    scrollPosition = ScrollPosition(
                        point: CGPoint(x: point.x, y: point.y + minY))
                    return
                }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(anchor.id, anchor: .top)
                }
            }
        }
    }

    private func pageForwardSeamless(proxy: ScrollViewProxy) {
        Haptics.tap()
        let viewport = UIScreen.main.bounds.height
        let candidates = sectionOffsetsBox.values
            .filter { $0.value > viewport * 0.72 }
            .sorted { $0.value < $1.value }
        if let next = candidates.first?.key {
            withAnimation(.easeInOut(duration: 0.2)) {
                proxy.scrollTo(next.id, anchor: .top)
            }
        }
    }

    private func pageBackwardSeamless(proxy: ScrollViewProxy) {
        Haptics.tap()
        let viewport = UIScreen.main.bounds.height
        let candidates = sectionOffsetsBox.values
            .filter { $0.value < -viewport * 0.35 }
            .sorted { $0.value > $1.value }
        if let previous = candidates.first?.key {
            withAnimation(.easeInOut(duration: 0.2)) {
                proxy.scrollTo(previous.id, anchor: .top)
            }
        }
    }

    // MARK: - 覆盖控制条

    private var scrollHUDReservedBottom: CGFloat {
        guard turnMode == "scroll", showPercentHUD || showPageHUD, !showChrome else { return 0 }
        return 24
    }

    /// 1.9.129：恢复 1.9.95 的浮层标题（1.9.96 标题进流时删掉）。
    /// 小章节名恒显——第 1 页也显示，和其他页一致。
    /// 旧实现卷页按 chapterPage > 1、滚动按 titleScrolledOut，标题的
    /// 有无全系在页码/滚动状态上；重排、同步、开屏初值任一环节页码
    /// 没跟上，标题就时有时无（1.9.93 录屏 f_032/f_036/f_040/f_050/
    /// f_100/f_110）。标题只跟章节走，不跟页码走。
    private var smallChapterTitleVisible: Bool {
        true
    }

    /// 跨章卷页触发时（问题 2-1/2-3）：把显示标题钉在旧章上，翻页动画完成前
    /// 不跟随新 index；落点确认后由 settleDisplayedTitle() 切到新章。
    /// 触发时 index 仍是旧章，chapterTitle 就是旧章标题，直接钉住即可。
    /// 同时把显示标题先淡出（turnMode == "none" 时跨章是瞬切，无动画可配合，不淡出）。
    private func beginBoundaryTitleTransition() {
        displayedChapterTitle = chapterTitle
        guard turnMode != "none" else { return }
        withAnimation(.easeInOut(duration: 0.2)) { displayedTitleOpacity = 0 }
    }

    /// 以实际落点页结算显示标题（问题 2-1）：onPageChanged 在翻页动画完成后
    /// 才调到，此时 index 已是落点章节；章内翻页时标题不变，这行是空操作。
    /// 落点确认后把淡出的标题淡回（问题 2-3）；未淡出时不产生多余动画事务。
    private func settleDisplayedTitle() {
        displayedChapterTitle = chapterTitle
        guard displayedTitleOpacity < 1 else { return }
        withAnimation(.easeInOut(duration: 0.2)) { displayedTitleOpacity = 1 }
    }

    /// 跨章加载失败/取消（问题 2-1）：显示标题回到跟随当前章节，
    /// 不残留新章标题；若触发时已淡出，一并淡回（问题 2-3）。
    private func restoreDisplayedTitleAfterCancelledBoundary() {
        displayedChapterTitle = nil
        guard displayedTitleOpacity < 1 else { return }
        withAnimation(.easeInOut(duration: 0.2)) { displayedTitleOpacity = 1 }
    }

    /// 滚动标题收起/展开的双阈值回滞（问题 2-4）：向下越过
    /// -bigTitleReserve - 6 才收起，向上回到 -bigTitleReserve + 6 才展开，
    /// 阈值附近来回晃不再反复横跳。2-5 的恢复期结算也复用它。
    private func applyTitleScrollHysteresis(y: CGFloat) {
        if titleScrolledOut {
            if y > -bigTitleReserve + 6 { titleScrolledOut = false }
        } else if y < -bigTitleReserve - 6 {
            titleScrolledOut = true
        }
    }

    /// 暂缓标题切换（问题 2-5）：恢复/旋转引发的滚动复位期间，标题不跟随
    /// 中间位置反复横跳；0.35s 后按抑制期内最后一次 y 结算一次。
    /// 只暂缓标题，控制条自动收起/展开不受影响。
    private func suppressTitleSwitch() {
        titleSwitchSuppressUntil = Date().addingTimeInterval(0.35)
        titleSettleTask?.cancel()
        titleSettleTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            titleSettleTask = nil
            settleTitleSwitch()
        }
    }

    /// 恢复期结束：按抑制期内最后一次滚动位置结算标题（问题 2-5）。
    /// 期间没有收到滚动位置时不做任何事，标题保持原状。
    private func settleTitleSwitch() {
        guard let y = titleSettlePendingY else { return }
        titleSettlePendingY = nil
        applyTitleScrollHysteresis(y: y)
    }

    /// 左上角标题行当前是否有标题可显示：大标题优先，其次小章节名 HUD；
    /// 两者都没有时标题行只剩返回箭头。
    private var chapterTitleRowHasTitle: Bool {
        bigChapterTitleVisible || (showChapterHUD && smallChapterTitleVisible)
    }

    /// 标题行在 body 浮层块里的对齐：有标题时跟随 chapterHUDAlign（与此前标题浮层一致）；
    /// 只有箭头时固定左上（与旧返回按钮一致）。
    private var chapterTitleRowAlignment: Alignment {
        chapterTitleRowHasTitle ? hudAlignment(chapterHUDAlign) : .topLeading
    }

    /// 浮层标题的留白统一按它算，保证分页预留、滚动占位与实际绘制的标题同高。
    private var bigTitleLineHeight: CGFloat {
        let size = CGFloat(fontSize * titleScale)
        let font = fontName.isEmpty
            ? UIFont.boldSystemFont(ofSize: size)
            : (UIFont(name: fontName, size: size) ?? UIFont.boldSystemFont(ofSize: size))
        return font.lineHeight
    }

    /// 大标题预留高度（单点定义）：标题行高 + 浮层上下内边距 4 + 与正文的间隔 6。
    /// 分页预留、滚动占位、滚动收起阈值三处共用，改一处即三处一致；
    /// 以前滚动用行高 + 6、分页用 ceil(行高) + 10，两端差约 4pt（RC-L6）。
    private var bigTitleReserve: CGFloat {
        // 五期：标题伪元素图片独占行计入预留（分页/滚动占位同口径，
        // 图片失败占位同高，不改页码）；无图时与旧版一致。
        let imageHeight = titlePseudoImageHeight
        return ceil(bigTitleLineHeight) + 10
            + (imageHeight > 0 ? imageHeight + 6 : 0)
    }

    /// 大标题浮层是否显示：分页第 1 页、滚动未滚出顶部时。
    /// 与小章节名 HUD 互斥，两者在同一个左上位置做大小切换。
    /// 1.9.129：主人定稿——大标题回来（第 1 页显示），不再沿用 1.9.94
    /// 的“大标题取消”（当时为修开屏 chapterPage 初值 1 导致大标题
    /// 先闪到非第 1 页上的 d_013 而硬关）；小标题恒显（1.9.95 的做法）
    /// 仍保留，大小切换只跟章节/页码走。
    private var bigChapterTitleVisible: Bool {
        guard !chapterTitle.isEmpty else { return false }
        if turnMode == "scroll" { return !seamlessActive && !titleScrolledOut }
        // 首帧未同步：chapterPage 还是初值 1 / 旧章页码，不按它判断，
        // 先不显示大标题，等 onPageChanged / syncCurlPage 刷新后再定。
        guard titlePageSynced else { return false }
        return chapterPage == 1
    }

    private func hudAlignment(_ value: String) -> Alignment {
        switch value {
        case "center": return .top
        case "trailing": return .topTrailing
        default: return .topLeading
        }
    }

    private var pageHUDText: String {
        if turnMode == "scroll" {
            guard !paragraphs.isEmpty else { return "第 1 段/共 1 段" }
            return "第 \(min(topParagraph + 1, paragraphs.count)) 段/共 \(paragraphs.count) 段"
        }
        return "\(displayedPage)/\(max(1, chapterPageCount))"
    }

    /// 1.9.95（第 6 条）：滚动模式字符位置——当前字符偏移/全章总字符，
    /// 与模板 13/1618 同口径。plain 系 UTF-16 偏移（与 plainOffset 同系，
    /// 含段间 "\n"）；顶段段内偏移按 PF-37 口径换算（顶段在视口内的已滚过
    /// 比例 × 段长）。topParagraph 每 100ms 节流刷新，数字滚动时约每秒
    /// 变 10 次，连续感够用，不另起高频状态。
    private var scrollCharPositionText: String {
        let total = plainOffset(ofParagraph: paragraphs.count)
        guard total > 0 else { return "0/0" }
        var current = plainOffset(ofParagraph: topParagraph)
        if let anchorTop = offsetsBox.values[topParagraph],
           let nextTop = offsetsBox.values.filter({ $0.key > topParagraph }).values.min(),
           nextTop > anchorTop,
           paragraphs.indices.contains(topParagraph) {
            let yInto = max(0, -anchorTop)
            let fraction = min(1, yInto / (nextTop - anchorTop))
            current += Int(fraction * Double((paragraphs[topParagraph] as NSString).length))
        }
        return "\(min(current, total))/\(total)"
    }

    /// 1.9.95（第 10 条）：本章进度——与 progressFraction 同一套已读字数
    /// 算法（topParagraph 之前各段 UTF-16 长度之和），只去掉全书章数折算。
    private var chapterProgressFraction: Double {
        let chars = cachedTotalChars
        guard chars > 0 else { return 0 }
        var read = 0
        for paragraph in paragraphs.prefix(topParagraph) {
            read += (paragraph as NSString).length
        }
        return min(1, Double(read) / Double(chars))
    }

    /// 1.9.91 进度显示：全书 921 章时第 5 章约 0.5%，旧的 Int(*100) 截断
    /// 成 0%，全程 0% 不动就是这么来的——分数本身一直在动，只是显示截断了。
    /// 1.9.92：<10% 显示两位小数（0.54%），章内翻页时百分比也会动，
    /// 接近模板连续位置感；>=10% 仍显示整数，避免小数点后无意义抖动。
    private var progressPercentText: String {
        // 1.9.95（第 10 条）：进度显示模式——book 全书（默认）、chapter 本章；
        // hidden 时返回空串：底栏整段进度隐藏，百分比 HUD 同样不显示数字
        // （HUD 自身的 showPercentHUD 开关仍独立生效）。
        if menuProgressMode == "hidden" { return "" }
        let fraction = menuProgressMode == "chapter" ? chapterProgressFraction : progressFraction
        let percent = fraction * 100
        if percent < 10 {
            return String(format: "%.2f%%", percent)
        }
        return "\(Int(percent))%"
    }

    private func hudBottomAlignment(_ value: String) -> Alignment {
        switch value {
        case "center": return .bottom
        case "trailing": return .bottomTrailing
        default: return .bottomLeading
        }
    }

    private var displayedPage: Int {
        // 1.9.91：卷页模式的页码直接取分页器自身持有的可见页（curlPageIndex），
        // 与屏幕上实际显示的页同一份来源——旧的 chapterPage 由 onPageChanged /
        // syncCurlPage / refreshPageStats 三处钳制写入，与 Coordinator 的
        // currentIndex 各算各的，评论一到重排就会跳页（d_028 的 1/11→10/10）。
        // chapterPage 继续维护（供调试与内部页码判断使用；1.9.129 起
        // 大标题显示又依赖它：卷页第 1 页显示大标题）。
        // curlPageIndex -1 是落末页哨兵（回上一章），页码按末页显示。
        if turnMode != "scroll" {
            return curlPageIndex < 0 ? max(1, chapterPageCount)
                : min(curlPageIndex + 1, max(1, chapterPageCount))
        }
        guard !pageStarts.isEmpty else { return 1 }
        // pageStarts 是 body 系页首（与 curlPager 同一份布局），用 plainOffset 换算才对得上。
        if topParagraph >= paragraphs.count - 1 {
            return pageStarts.count
        }
        let offset = plainOffset(ofParagraph: topParagraph)
        let page = pageStarts.lastIndex(where: { $0 <= offset }) ?? 0
        return min(pageStarts.count, page + 1)
    }

    /// 页码统计（阶段2）：只读 cachedLayout 命中直接更新；未命中
    /// 触发后台任务 async 拼 body + layoutOffMain 算完再更新页数，
    /// 不在 applyContent/body 同步分页。期间旧页数占位。
    private func refreshPageStats() {
        guard !paragraphs.isEmpty else {
            pageStarts = []
            chapterPageCount = 1
            return
        }
        let baseConfig = curlLayoutConfig(title: chapterTitle)
        let size = curlLayoutSize(config: baseConfig)
        if let body = cachedCurlLayoutBody(size: size),
           let layout = CurlPaginator.cachedLayout(
               text: body.text, size: size,
               config: configWithCards(
                   baseConfig,
                   cardImages: body.cardImages, cardWidth: body.cardWidth,
                   cardIdentities: body.cardIdentities,
                   cardsPending: body.cardsPending,
                   top3Paragraph: paragraphs.count),
               paragraphMap: body.paragraphMap, textHash: body.textHash) {
            pageStarts = layout.pages.map(\.start)
            chapterPageCount = max(1, layout.pages.count)
            chapterPage = min(chapterPage, chapterPageCount)
            return
        }
        let key = curlLayoutPrepareKey(size: size) + "|stats|\(turnMode)"
        guard curlLayoutPrepareBox.statsKey != key else { return }
        curlLayoutPrepareBox.statsKey = key
        let chapter = index
        let bookUrl = book.bookUrl
        let storeInCache = turnMode != "scroll"
        curlLayoutPrepareBox.statsTask = Task {
            let body = await curlLayoutBodyAsync(size: size)
            guard chapter == index, bookUrl == book.bookUrl,
                  !Task.isCancelled else { return }
            let layout = await CurlPaginator.layoutOffMain(
                text: body.text, size: size,
                config: configWithCards(
                    baseConfig,
                    cardImages: body.cardImages, cardWidth: body.cardWidth,
                    cardIdentities: body.cardIdentities,
                    cardsPending: body.cardsPending,
                    top3Paragraph: paragraphs.count),
                paragraphMap: body.paragraphMap,
                // 卷页模式统计布局进共享缓存，body 随后直接命中；
                // 滚动模式不常驻，避免挤占预热布局（RC-L1）。
                storeInMemoryCache: storeInCache,
                textHash: body.textHash)
            guard chapter == index, bookUrl == book.bookUrl,
                  !Task.isCancelled else { return }
            if curlLayoutPrepareBox.statsKey == key {
                curlLayoutPrepareBox.statsKey = nil
            }
            pageStarts = layout.pages.map(\.start)
            chapterPageCount = max(1, layout.pages.count)
            chapterPage = min(chapterPage, chapterPageCount)
            if storeInCache { lastCurlLayout = layout; lastCurlLayoutChapter = chapter }
        }
    }

    /// 1.9.133 15：线路检测静默用最快线——测完、切线都不弹；只在全部线路
    /// 不可用时弹一次（自动/手动同一条），其余失败只在手动点检测时提示。
    /// manual=true 只影响“接口抛错 / 不支持”两条手动提示，不影响选线。
    private func refreshSourceLines(manual: Bool = false) async {
        guard let provider, provider.supportsSourceLines else {
            if manual { notice = "本地书源没有线路检测" }
            return
        }
        guard let result = try? await provider.sourceLines() else {
            if manual { notice = "检测失败：书源线路接口没有返回数据" }
            return
        }
        sourceLines = result.lines
        currentLineURL = result.current
        guard !result.lines.isEmpty else {
            // 这个书源没有内置线路：不弹，菜单状态本身已说明。
            return
        }
        let usable = result.lines.filter { $0.ok && $0.latency > 0 }.sorted { $0.latency < $1.latency }
        if usable.isEmpty {
            // 全部线路不可用：弹一次，继续用当前线路读，不动 currentLineURL、不清缓存。
            let detail = result.lines
                .map { $0.ok ? "\($0.name) \($0.latency)ms" : "\($0.name) 超时" }
                .joined(separator: "、")
            notice = "书源线路全部不可用：\(detail)，继续使用当前线路"
            return
        }
        guard let best = usable.first, best.url != result.current else { return }
        // 防抖动：只在当前线路不可用、或最快比当前快 >100ms 时才切；
        // 当前线路不在返回列表里时视为不可用，直接切。
        let current = result.lines.first { $0.url == result.current }
        let currentLatency = current?.latency ?? -1
        let currentUsable = (current?.ok == true) && currentLatency > 0
        guard !currentUsable || best.latency + 100 < currentLatency else { return }
        // 阶段1：自动切线不清整书评论缓存，旧卡作种子、后台合并刷新。
        try? await provider.setSourceLine(best.url)
        currentLineURL = best.url
        if provider.kind == .local {
            await reloadAfterLocalLineChange()
        }
        refreshParagraphComments()
    }

    private func lineTitle(_ line: SourceLine) -> String {
        let latency = line.ok ? "\(line.latency)ms" : "超时"
        let mark = line.url == currentLineURL ? " ✓" : ""
        return "\(line.name) · \(latency)\(mark)"
    }

    private func switchLine(_ line: SourceLine) async {
        guard let provider, provider.supportsSourceLines else { return }
        do {
            // 阶段1：手动切线同样不清缓存（同书源只换线路）。
            try await provider.setSourceLine(line.url)
            currentLineURL = line.url
            // 1.9.133 15：手动点选线路不弹，只改菜单 ✓ 标记。
            if provider.kind == .local {
                await reloadAfterLocalLineChange()
            }
            refreshParagraphComments()
        } catch {
            lineNotice = error.localizedDescription
        }
    }

    /// 本地线路会影响目录/正文的地址解析，切完重新拉一次目录和当前章。
    private func reloadAfterLocalLineChange() async {
        guard let provider, provider.kind == .local else { return }
        cancelPreloadPipeline()
        pendingChapter = nil
        loadGeneration += 1
        loadedBookUrl = ""
        loadedIndex = nil
        let position = paragraphs.prefix(topParagraph).reduce(0) { $0 + $1.count }
        guard let fresh = try? await provider.chapters() else {
            lineNotice = "线路已切换，但重新拉取目录失败"
            return
        }
        chapters = fresh
        ReaderCache.saveTOCAuthoritative(bookUrl: book.bookUrl, chapters: fresh)
        let target = min(max(0, index), max(0, fresh.count - 1))
        discussionsTask?.cancel()
        paragraphCommentsTask?.cancel()
        await loadChapter(
            target,
            restorePosition: position,
            restoring: false,
            ignoringCache: true
        )
    }

    // MARK: - 行为

    private func handleTap(at point: CGPoint) {
        // 气泡、热评卡片、「下一章」都是正文里的按钮，和 ScrollView 的同步手势
        // 谁先响应并不确定。延后一小会儿再判断：按钮动作会先设置 lastDPTap，
        // 命中就直接放弃翻页/呼出菜单（气泡命中优先，菜单落位后保留）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard Date().timeIntervalSince(lastDPTap) >= 0.6 else { return }
            // 坐标兜底：气泡可能出现在任何位置，命中气泡只开段评。
            for rect in dpBubbleFrames.values where rect.insetBy(dx: -10, dy: -10).contains(point) {
                return
            }
            // 菜单落位：左/中/右动作可配（设置→操作），分区仍 30/40/30，
            // 按真实视口宽算（分屏时窗口比屏幕窄）。
            let width = readerViewportWidth
            let action = point.x < width * 0.3 ? tapLeftAction
                : (point.x > width * 0.7 ? tapRightAction : tapCenterAction)
            performTapAction(action)
        }
    }

    /// 点击区域动作（滚动模式）：prev/next 在分页模式翻页、滚动模式换章
    ///（回翻落上一章最后一页，与手势回翻一致）；menu 呼出/收起控制条；
    /// none 无动作。卷页模式的同名动作在 CurlPagerView Coordinator 里执行。
    private func performTapAction(_ action: String) {
        switch action {
        case "prev":
            if pageMode {
                pageBackward()
            } else if index > 0 {
                Task { await loadChapter(index - 1, startAtEnd: true) }
            }
        case "next":
            if pageMode {
                pageForward()
            } else if index + 1 < chapters.count {
                Task { await loadChapter(index + 1) }
            }
        case "menu":
            showChrome.toggle()
        default:
            break
        }
    }

    /// 上滑退出（菜单落位，默认关）：走 readerOnClose 封面缩回同路径；
    /// 有面板打开/跨章加载中不退，避免退出与 sheet/边界翻页打架。
    private func exitReaderBySwipeUp() {
        guard !showTOC, !showSettings, !showAppearance, !showDpSheet,
              !showDiscussSheet, !showAllCommentsSheet, dpPanelTarget == nil,
              boundaryLoadTarget == nil else { return }
        if let readerOnClose { readerOnClose() } else { dismiss() }
    }

    /// 按页翻动：把视口下方最近的段落顶到顶部，约等于翻一页。
    private func bodyFont(size: Double) -> Font {
        fontName.isEmpty ? .system(size: size) : .custom(fontName, size: size)
    }

    private func indented(_ paragraph: String) -> String {
        let count = max(0, min(2, Int(firstLineIndent.rounded())))
        return String(repeating: "　", count: count) + paragraph
    }

    private func pageForward() {
        Haptics.tap()
        let viewport = UIScreen.main.bounds.height
        let candidates = offsetsBox.values
            .filter { $0.value > viewport * 0.72 }
            .sorted { $0.value < $1.value }
        if let next = candidates.first?.key, next != topParagraph {
            restoreTarget = next
        } else if index + 1 < chapters.count {
            Task { await loadChapter(index + 1) }
        }
    }

    private func pageBackward() {
        Haptics.tap()
        let viewport = UIScreen.main.bounds.height
        let candidates = offsetsBox.values
            .filter { $0.value < -viewport * 0.35 }
            .sorted { $0.value > $1.value }
        if let previous = candidates.first?.key {
            restoreTarget = previous
        } else if index > 0 {
            // 1.9.133 13b：回翻落上一章最后一页（卷页由 wantsLastPage 接手）。
            Task { await loadChapter(index - 1, startAtEnd: true) }
        }
    }

    /// 滚动时段落位置偏好的节流入口（PF-36）：offsetsBox 立即写（不参与渲染，
    /// 无 body 求值）；顶段计算与 @State 写入 100ms 合批——窗口内只记最新值，
    /// 窗口结束时补处理一次，避免滚动每帧都触发 body 求值与全章扫描。
    private func updateTopParagraphThrottled(_ values: [Int: CGFloat]) {
        offsetsBox.values = values
        let now = Date()
        guard now < topParagraphThrottleDeadline else {
            topParagraphThrottleDeadline = now.addingTimeInterval(0.1)
            updateTopParagraph(values, receivedAt: now)
            return
        }
        pendingTopParagraphValues = values
        pendingTopParagraphReceivedAt = now
        guard topParagraphFlushTask == nil else { return }
        topParagraphFlushTask = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            topParagraphFlushTask = nil
            if let pending = pendingTopParagraphValues {
                let receivedAt = pendingTopParagraphReceivedAt
                pendingTopParagraphValues = nil
                updateTopParagraph(pending, receivedAt: receivedAt)
            }
        }
    }

    private func updateTopParagraph(_ values: [Int: CGFloat], receivedAt: Date = Date()) {
        // 段落位置只存进不参与渲染的盒子：每次滚动都写 @State 会让整个正文重新求值
        offsetsBox.values = values
        // PF-37：待恢复分支——布局就绪后一次定位。放在顶段守卫之前：
        // 恢复定位时顶段往往没变，走不到后面的守卫后逻辑。
        if let pending = pendingRestoreTarget {
            if Date().timeIntervalSince(pendingRestoreTargetArmedAt) > 2 {
                pendingRestoreTarget = nil
                rotationAnchorParagraph = nil
            } else if rotationAnchorParagraph == pending {
                if applyRotationAnchor() {
                    pendingRestoreTarget = nil
                    // 问题 2-5：旋转锚点定位会再次改写滚动位置，暂缓标题切换，落稳后结算。
                    suppressTitleSwitch()
                }
            } else if let minY = values[pending], let point = scrollPosition.point {
                scrollPosition = ScrollPosition(point: CGPoint(x: point.x, y: point.y + minY))
                pendingRestoreTarget = nil
                // 问题 2-5：待恢复目标定位会再次改写滚动位置，暂缓标题切换，落稳后结算。
                suppressTitleSwitch()
            }
            // 目标段仍未布局：等下一次偏好更新，不盲等定时器。
        }
        // 1.9.91 滚动模式评论插入锚点：评论逐个淡入是段后内流视图，到达会把
        // 顶段往下顶。锚点装配后第一次偏好上报时，若锚点段的屏内位置相对
        // 装配时下移了，就把滚动位置同量下移，正在看的那段回到原屏内位置。
        // 一次生效、2 秒过期；锚点段不在视口里（未布局）时不补偿、不消耗，
        // 等下一次上报。只在滚动模式生效，卷页模式评论走覆盖层不顶内容。
        // 1.9.92 竞态修复：节流器会把布局变化前上报的快照攒 100ms 再送达，
        // 那份旧快照里的顶段位置还是评论插入前的，delta ≈ 0 是假的——
        // 若按旧代码直接消耗锚点，布局更新后的上报再来时锚点已没了，
        // 顶段会被评论顶下去。快照收到时间早于装配时间时不动锚点，
        // 等布局更新后的上报再消费；其余顶段更新照常走。
        if turnMode == "scroll", let anchor = scrollCommentAnchorParagraph {
            if Date().timeIntervalSince(scrollCommentAnchorArmedAt) > 2 {
                scrollCommentAnchorParagraph = nil
            } else if receivedAt < scrollCommentAnchorArmedAt {
                // 陈旧快照：不补偿、不消耗锚点。
            } else if let minY = values[anchor],
                      let anchorOffset = scrollCommentAnchorOffset,
                      let point = scrollPosition.point {
                let delta = minY - anchorOffset
                if abs(delta) > 0.5 {
                    scrollPosition = ScrollPosition(point: CGPoint(x: point.x, y: point.y + delta))
                }
                scrollCommentAnchorParagraph = nil
            }
        }
        let visible = values.filter { $0.value <= 140 && $0.value > -500 }
        let candidate = visible.max { $0.value < $1.value }?.key ?? values.min { $0.value < $1.value }?.key
        guard let candidate, candidate != topParagraph else { return }
        topParagraph = candidate
        // 1.9.114：滚动模式读到本章阈值比例时触发预载管线补位（替代
        // 原来的“最后 3 段”位置触发）；topParagraph 已在上面更新，
        // chapterProgressFraction 与底栏本章进度同一口径。
        if turnMode == "scroll", !paragraphs.isEmpty, chapterProgressFraction >= effectivePreloadThreshold {
            ensureNextChapterPrefetched()
        }
        // 滚动模式下同步维护分页锚点：切回分页时按当前段首（plain 系）定位，
        // 而不是用上次分页时留下的陈旧页首偏移。
        if turnMode == "scroll" {
            curlPageStartOffset = plainOffset(ofParagraph: candidate)
        }
        scheduleSave()
    }

    /// 旋转恢复：把锚点段按段内 UTF-16 偏移一次定位（PF-37）。
    /// 段内点数 =（段内偏移 / 段长）× 新布局下的段高；目标内容坐标 =
    /// 锚点段顶（当前滚动偏移 + 视口相对位置）+ 段内点数。
    /// 锚点段未布局、段高算不出或锚点过期时返回 false，调用方等下一次
    /// 偏好更新再试；过期时清掉锚点，待恢复分支退回段首定位。
    private func applyRotationAnchor() -> Bool {
        guard let anchor = rotationAnchorParagraph else { return false }
        guard Date().timeIntervalSince(rotationAnchorArmedAt) <= 2 else {
            rotationAnchorParagraph = nil
            return false
        }
        guard let anchorTop = offsetsBox.values[anchor],
              let nextTop = offsetsBox.values.filter({ $0.key > anchor }).values.min(),
              nextTop > anchorTop,
              paragraphs.indices.contains(anchor),
              let point = scrollPosition.point else { return false }
        let paragraphLength = max(1, (paragraphs[anchor] as NSString).length)
        let yInto = CGFloat(rotationAnchorUTF16Offset) / CGFloat(paragraphLength) * (nextTop - anchorTop)
        scrollPosition = ScrollPosition(point: CGPoint(x: point.x, y: point.y + anchorTop + yInto))
        rotationAnchorParagraph = nil
        // PF-37：记下已应用到的段落，供 onChange 跳过重复的段首定位（见上）。
        rotationAppliedParagraph = anchor
        rotationAppliedAt = Date()
        return true
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            saveProgress()
        }
    }

    /// 远程进度水位：只有 updatedAt 比它新的进度才值得跟随。
    /// book.durChapterTime 只是打开时的书架快照，本地保存成功后不会更新，
    /// 所以还要和本地最后一次保存/接受同步的时间戳取最大。
    /// 注意：updatedAt 是服务端毫秒时间戳，本地时间戳是设备时间；设备时钟
    /// 落后服务端时水位偏低，仍可能跟随一份旧进度（见 CT-B01 的时钟问题）。
    private var remoteProgressWatermarkMs: Int {
        max(book.durChapterTime, lastLocalSaveAtMs, lastAcceptedAtMs)
    }

    /// force = 立即保存（切后台/退出时用）：取消 1.2 秒防抖等待，马上发出去，
    /// 并用后台任务兜底——切后台后系统随时可能挂起进程，裸 Task 的网络保存
    /// 可能没发出去就被中断。普通防抖保存不需要后台任务。
    private func saveProgress(force: Bool = false) {
        guard let provider,
              !chapters.isEmpty,
              !paragraphs.isEmpty,
              loadedBookUrl == book.bookUrl,
              loadedIndex == index else { return }
        if force {
            saveTask?.cancel()
            saveTask = nil
        }
        let position = paragraphs.prefix(topParagraph).reduce(0) { $0 + $1.count }
        // 捕获当前章节：异步 Task 真正执行时 index 可能已经被翻页改掉。
        let chapterIndex = index
        let title = chapterTitle
        let bookUrl = book.bookUrl
        // 手机本地先落一份快照再发服务端：App 被杀、断网、服务端拒写时，
        // 下次打开仍能回到这章；服务端更新时再以服务端为准。
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        ReaderCache.saveLocalProgress(bookUrl: bookUrl, index: chapterIndex, position: position, chapterTitle: title, updatedAt: nowMs)
        lastLocalSaveAtMs = max(lastLocalSaveAtMs, nowMs)
        Task {
            // 后台任务只在 force 时申请；过期后系统会挂起进程，defer 负责收尾。
            // 手机本地快照在发服务端之前已经落盘（见上），这里只负责服务端那份。
            let backgroundTask: UIBackgroundTaskIdentifier = force
                ? UIApplication.shared.beginBackgroundTask()
                : .invalid
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
            // 换源/切线路会把 loadedBookUrl 清空，旧书进度不能再写到新书上。
            guard loadedBookUrl == bookUrl else { return }
            await provider.saveProgress(index: chapterIndex, position: position, chapterTitle: title)
            // 保存发出后刷新本地水位：之后到达的、比这次保存旧的远程进度不再跟随。
            lastLocalSaveAtMs = Int(Date().timeIntervalSince1970 * 1000)
        }
    }

    private var windowSafeAreaInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?.safeAreaInsets ?? .zero
    }

    private var readerBackgroundImage: UIImage? {
        if customBackground, let image = customBackgrounds.image {
            return downsampledBackground(image, identity: customBackgrounds.stableKey)
        }
        if let name = effectiveBackgroundImageName, let image = UIImage(named: name) {
            // 牛皮纸是原图平铺（patternImage），不下采样（PF-35）。
            if customTheme == nil, theme == .kraft { return image }
            return downsampledBackground(image, identity: "theme-\(name)")
        }
        return nil
    }

    /// 背景位图（PF-35）：缓存命中用下采样位图，draw 时直接复用已解码的位图，
    /// 不再每页重新解码/缩放；未命中返回原图保证正确，同时后台预热进缓存。
    private func downsampledBackground(_ image: UIImage, identity: String) -> UIImage {
        let target = UIScreen.main.bounds.size
        if let cached = ReaderBackgroundBitmapCache.bitmap(for: image, identity: identity, targetPoints: target) {
            return cached
        }
        ReaderBackgroundBitmapCache.warmBitmap(for: image, identity: identity, targetPoints: target)
        return image
    }

    /// 后台预热当前背景的下采样位图（PF-35）：出现/切换时即预热，
    /// 后续排版直接取位图；首帧仍用原图，不等解码。
    private func warmCurrentBackgroundBitmap() {
        _ = readerBackgroundImage
    }

    private var backgroundSampleMode: ReaderBackgroundStore.SampleMode {
        if customBackground, customBackgrounds.image != nil { return .aspectFill }
        // 1.9.100：自定义主题没有背景图，恒按纯色走 stretch 分支。
        if customTheme != nil { return .stretch }
        if theme == .kraft { return .tile }
        if theme == .landscape || UIScreen.main.bounds.width > UIScreen.main.bounds.height {
            return .aspectFill
        }
        return .stretch
    }

    private var paletteSampleKey: String {
        let aspect = UIScreen.main.bounds.width / max(1, UIScreen.main.bounds.height)
        let aspectBucket = Int((aspect * 10).rounded())
        return "palette-v1|\(readerBackgroundKey)|\(backgroundSampleMode.rawValue)|\(aspectBucket)|\(themeRaw)"
    }

    /// 当前阅读背景统一调色板：采样平均色/明暗/scrim 派生 accent、玻璃
    /// tint、位图底色、sheet 底色。平均色未算好时用主题底色兜底，
    /// 算好后 glassTintRevision bump，palette.signature 变化使位图失效。
    /// 1.9.100：自定义主题的底色/字色/明暗走 effective*，标题/热评卡/
    /// 气泡/页脚四色经 make(custom:) 进 palette；自定义背景图在时，
    /// 底色与字色仍按采样走（与成品主题同一口径），四色仍用自定义值。
    private var palette: ReaderPalette {
        _ = glassTintRevision
        // 1.9.129：夜间模式跟随开时（nightModeActive：app.appearance
        // 夜间档、或跟随系统且系统深色，且 app.nightModeForReader 开），
        // 整套调色板按成品主题“夜间”（ReaderTheme.dark）派生，
        // 不用自定义背景图；不改用户存的 reader.theme，开关一关，下面的
        // 常规派生立即恢复。palette.isDark 因此变 true，8 处
        // preferredColorScheme（都读 palette.isDark）跟着切深色。
        if nightModeActive {
            // 独立夜间样式开时不整套切黑：底座仍夜间，CSS 夜间层覆盖颜色。
            return applyingCSS(to: ReaderPalette.make(
                base: ReaderTheme.dark.background,
                text: ReaderTheme.dark.text,
                isDark: true,
                scrimOpacity: 0,
                custom: nil
            ))
        }
        let sample = GlassTintCache.sample(forKey: paletteSampleKey)
        let base = sample.map { Color($0.average) } ?? effectiveTintBaseColor
        let isDark = sample?.isDark ?? effectiveIsDark
        let text: Color
        if customBackground, customBackgrounds.image != nil {
            text = isDark
                ? Color(red: 0.93, green: 0.92, blue: 0.89)
                : Color(red: 0.16, green: 0.14, blue: 0.13)
        } else {
            text = effectiveText
        }
        let made = ReaderPalette.make(
            base: base,
            text: text,
            isDark: isDark,
            scrimOpacity: sample?.scrimOpacity ?? 0,
            custom: customTheme
        )
        return applyingCSS(to: made)
    }

    /// 四期 CSS 颜色覆盖 palette：正文 color/background、标题 color、
    /// 热评 background、本章说 background、气泡 color。只改颜色类，
    /// 几何类走 layoutKey；CSS 为空原样返回。
    private func applyingCSS(to palette: ReaderPalette) -> ReaderPalette {
        let css = cssResolved
        if css.isEmpty { return palette }
        let context = ReaderCSSContext(
            text: chapterTitle, dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            pageMode: turnMode)
        let content = css.content.resolve(part: nil, context: context, baseFontSize: fontSize)
        let title = titleCSSStyle
        let hot = css.hot.resolve(part: nil, context: context, baseFontSize: fontSize)
        let chapter = css.chapter.resolve(part: nil, context: context, baseFontSize: fontSize)
        let bubble = css.content.resolve(part: "bubble", context: context, baseFontSize: fontSize)
        return ReaderPalette(
            base: content.swiftUIColor("background-color") ?? palette.base,
            text: content.swiftUIColor("color") ?? palette.text,
            secondaryText: palette.secondaryText,
            accent: palette.accent,
            onAccent: palette.onAccent,
            glassTint: palette.glassTint,
            artFill: hot.swiftUIColor("background-color") ?? palette.artFill,
            sheetFill: palette.sheetFill,
            scrimOpacity: palette.scrimOpacity,
            isDark: palette.isDark,
            titleText: title.swiftUIColor("color") ?? palette.titleText,
            hotCardFill: hot.swiftUIColor("background-color") ?? palette.hotCardFill,
            bubbleFill: bubble.swiftUIColor("color") ?? palette.bubbleFill,
            bubbleTint: palette.bubbleTint,
            footerText: chapter.swiftUIColor("color") ?? palette.footerText)
    }

    private var readerBackgroundDim: Double {
        palette.scrimOpacity
    }

    private var readerBackgroundKey: String {
        if customBackground, customBackgrounds.image != nil {
            return customBackgrounds.stableKey
        }
        // 1.9.100：自定义主题的 key 不能再用来源成品主题的 "color-<rawValue>"，
        // 否则与成品主题共用同一份取样缓存；按自定义主题 id 区分。
        if let custom = customTheme { return "color-custom-\(custom.id)" }
        if let name = effectiveBackgroundImageName { return "theme-\(name)" }
        return "color-\(theme.rawValue)"
    }

    private var glassTint: Color {
        palette.glassTint
    }

    /// 段号换算成纯正文 plain 系偏移（UTF-16 坐标，与 CurlPaginator.makeAttributed
    /// 的 plainMap 同系）：每段按 (NSString).length 计长（不用 String.count，
    /// 字素簇会把 emoji 这类代理对算成 1，plain 系是 UTF-16）；段间 "\n" 只在
    /// 两段之间出现。只做恢复/保存的换算，不参与排版。
    /// 段号换算成 body 系偏移（UTF-16 坐标，与 buildChapterLayoutBody 拼出
    /// 的排版文本同系）：直接查 body 的 paragraphMap——首个值为 p 的下标
    /// 就是段 p 在 body 里的起始偏移（段前 CARD 标记都已计入），
    /// 与实际排版同一份来源，不再另写一套卡片判定逻辑。
    /// 标题段（-1）不在段落流里，映射到第 0 段段首；越界段号钳到全文末尾。
    /// 注意：这不是纯正文偏移——plainOffset 与 page.start、curlTargetOffset、
    /// curlPageStartOffset 同为 body 坐标；纯正文（进度）换算另走
    /// paragraphIndex(for:) / cachedTotalChars。
    private func plainOffset(ofParagraph paragraph: Int) -> Int {
        let p = max(0, min(paragraph, paragraphs.count))
        guard !paragraphs.isEmpty else { return 0 }
        let config = curlLayoutConfig(title: chapterTitle)
        let size = curlLayoutSize(config: config)
        // 只读已拼 body（阶段2）：未命中给纯正文近似偏移，
        // 不触发拼全文/渲卡；后台备齐后下一次换算即精确。
        guard let body = cachedCurlLayoutBody(size: size) else {
            var offset = 0
            for (i, text) in paragraphs.enumerated() {
                if i == p { return offset }
                offset += (text as NSString).length + 1
            }
            return offset
        }
        let bodyLength = (body.text as NSString).length
        // p == 段数：全文末尾（Top-3 CARD 标记也在末尾，不用单独算）。
        if p >= paragraphs.count { return bodyLength }
        if let first = body.paragraphMap.firstIndex(of: p) {
            return first
        }
        return bodyLength
    }

    /// 旋转/分屏导致阅读区尺寸变化：滚动模式按顶段恢复（分页模式走分页器的
    /// onSizeChange 回调，这里不重复处理，避免两次重定位）。
    private func onReaderSizeChange(from oldSize: CGSize, to newSize: CGSize) {
        // 1.9.106：先记视口尺寸（两种模式都要，分屏/旋转后点按分区与
        // 翻页快照动画靠它）；再走滚动模式的旋转恢复。
        if newSize.width > 1, newSize.height > 1 { readerViewportSize = newSize }
        guard turnMode == "scroll",
              oldSize != .zero, newSize != .zero,
              abs(newSize.width - oldSize.width) > 1 || abs(newSize.height - oldSize.height) > 1 else { return }
        // PF-37：旋转前先记段内偏移——顶段在视口内的已滚过点数占段高的比例，
        // 换算成段内 UTF-16 偏移存起来；只存段号会丢段内位置（旧行为）。
        // 段高取下一段顶减本段顶（offsetsBox 里都是视口相对坐标，差值即段高）；
        // 下一段未布局时退回 0（按段首恢复，与旧行为一致）。
        // 待恢复目标在这里直接立起来：restoreTarget 可能与旧值相同而不触发
        // onChange，恢复不能只依赖 onChange。
        let anchor = topParagraph
        var utf16Offset = 0
        if let anchorTop = offsetsBox.values[anchor],
           let nextTop = offsetsBox.values.filter({ $0.key > anchor }).values.min(),
           nextTop > anchorTop,
           paragraphs.indices.contains(anchor) {
            let yInto = max(0, -anchorTop)
            let fraction = min(1, yInto / (nextTop - anchorTop))
            utf16Offset = Int(fraction * Double((paragraphs[anchor] as NSString).length))
        }
        rotationAnchorParagraph = anchor
        rotationAnchorUTF16Offset = utf16Offset
        rotationAnchorArmedAt = Date()
        pendingRestoreTarget = anchor
        pendingRestoreTargetArmedAt = Date()
        restoreTarget = anchor
        // 问题 2-5：旋转恢复期间暂缓标题切换（restoreTarget 与旧值相同时
        // onChange 不触发，这里直接暂缓）；待锚点定位落稳后再按最终 y 结算一次。
        suppressTitleSwitch()
        // 旋转/分屏后页码统计也要按新尺寸重算，否则底栏数字继续沿用旧尺寸。
        // 统计与重排都走后台，期间旧页数/旧 layout 占位。
        curlLayoutPrepareBox.attemptedKey = nil
        refreshPageStats()
        scheduleCurlLayoutPrepare()
    }

    /// 外观/字号变化后重新分页时，按当前页的真实页首重新定位，而不是沿用旧的页码数字。
    /// 锚点用 onPageChanged / syncCurlPage 记录的页首偏移：旧实现用「当前页首段的段首」，
    /// 页从段落中间开始时段首在上一页，重排恢复必然回翻一页。
    private func resetCurlAnchorForReflow() {
        guard turnMode != "scroll" else { return }
        lastCurlChapter = -1
        // 锚点可能来自上一章而过期：超过本章 body 总长时改用滚动顶段定位，
        // 避免跳到章尾或越界。
        let total = plainOffset(ofParagraph: paragraphs.count)
        curlTargetOffset = curlPageStartOffset <= total
            ? curlPageStartOffset
            : plainOffset(ofParagraph: topParagraph)
    }

    /// 外观面板里所有会影响排版的值拼成的 key：打开面板时存快照，
    /// 关闭时比较，没变就说明这次开/关不该触发任何重排。
    private var appearanceLayoutKey: String {
        let numbers = [fontSize, lineHeight, paragraphSpacing, letterSpacing, firstLineIndent,
                       leftPadding, rightPadding, topPadding, bottomPadding, titleScale]
            .map { String(format: "%.3f", $0) }
            .joined(separator: ",")
        let strings = [textAlignment, themeRaw, turnMode, fontName, convertMode,
                       chapterHUDAlign, pageHUDAlign, percentHUDAlign]
            .joined(separator: "|")
        // 菜单落位：气泡/模板尺寸指纹是排版几何，进 layout key；
        // 颜色指纹单独走 appearanceColorSnapshot，只改色不重排。
        return "\(numbers)|\(strings)|\(showChapterHUD)|\(showPageHUD)|\(showPercentHUD)|\(commentSizeKey)|\(cssResolved.geometryFingerprint)"
    }

    /// 外观改动生效的唯一入口：面板内点「完成」先走 onApply、下滑关闭只走 onDismiss，
    /// 两处都调这里，靠快照 key 去重——onApply 处理过的同一组设置，onDismiss 比较时
    /// 显示无变化、直接跳过，不会重复重排；什么都没改时同样跳过，
    /// 分页器不重建、滚动视图不刷新统计，关面板后位置自然不动。
    /// TH-L1：背景（customBackground / 背景图）不影响排版几何，单独比对：
    /// 只有背景变了时只更新快照就返回，不重排——背景视图靠 .id（themeBackground、
    /// curl 分页器）自己换新；排版值变了才走下面的重排。
    private func applyAppearanceIfChanged() {
        let key = appearanceLayoutKey
        let backgroundKey = readerBackgroundKey
        let layoutChanged = key != appearanceKeySnapshot
        let colorChanged = commentColorKey != appearanceColorSnapshot
        guard layoutChanged || colorChanged
                || backgroundKey != appearanceBackgroundSnapshot else { return }
        appearanceKeySnapshot = key
        appearanceBackgroundSnapshot = backgroundKey
        appearanceColorSnapshot = commentColorKey
        guard layoutChanged else {
            // 只改色（气泡跟随主题/热度换色/模板颜色）：换分页器 identity
            // 让布局缓存命中后 recolor 原地换色，几何与页码不动；
            // 滚动模式靠 @AppStorage 重绘即可。
            if colorChanged, turnMode != "scroll" {
                styleRevision += 1
            }
            return
        }
        // 1.9.144 B：几何参数变→排版产物失效，全部缓存章按优先级
        // 后台追赶重排（当前章>相邻>窗口>其余），不全量立即重排。
        startPreLayoutQueue()
        if turnMode == "scroll" {
            refreshPageStats()
            // 滚动模式没有分页器可重建：按打开面板时的精确滚动偏移恢复（TH-M8）。
            // 段首贴顶会让只露一半的段被顶到顶部、位置偏移可达一段高度；精确偏移
            // 让同一行文字回到同一屏幕位置。scrollPosition 尚未有值（从未滚动过）
            // 时退回段锚点恢复。
            if let target = appearanceScrollPoint {
                // ScrollPosition.point 是只读属性：整体替换成带目标点的新值。
                scrollPosition = ScrollPosition(point: target)
                // 布局未稳定时设置可能被钳制：0.35 秒后核对一次，偏差仍大就再设一次（仅一次）。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    if let current = scrollPosition.point, abs(current.y - target.y) > 2 {
                        scrollPosition = ScrollPosition(point: target)
                    }
                }
            } else {
                restoreTarget = appearanceScrollAnchor
            }
        } else {
            // 改外观/字号重排走后台，期间旧 layout 占位（body peek）。
            styleRevision += 1
            curlLayoutPrepareBox.attemptedKey = nil
            refreshPageStats()
            scheduleCurlLayoutPrepare()
            resetCurlAnchorForReflow()
        }
    }

    private func paragraphIndex(for offset: Int) -> Int {
        guard offset > 0 else { return 0 }
        var accumulated = 0
        for (i, paragraph) in paragraphs.enumerated() {
            accumulated += paragraph.count
            // 严格大于：偏移量正好落在段首时归属本段，而不是上一段。
            if accumulated > offset { return i }
        }
        return max(0, paragraphs.count - 1)
    }

    /// PF-05：等进度回包最多 300ms；超时返回 nil，但进度任务继续在后台跑，
    /// 调用方随后用它的回包做静默纠偏。
    private func raceProgress(_ task: Task<Progress?, Never>) async -> Progress? {
        await withCheckedContinuation { continuation in
            let gate = ProgressRaceGate()
            Task {
                let value = await task.value
                if gate.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if gate.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    /// 打开时的本地基准进度：书架快照与手机本地快照取较新的那个
    /// （按 updatedAt 比）。手机快照是 saveProgress 双写的那份，服务端
    /// 保存失败/被拒时仍能回到上次那章；服务端更新时再以服务端为准。
    private func localBaseProgress() -> (index: Int, position: Int, updatedAt: Int) {
        let fallback = (
            index: min(max(0, book.durChapterIndex), max(0, chapters.count - 1)),
            position: book.durChapterPos,
            updatedAt: book.durChapterTime
        )
        guard let snap = ReaderCache.loadLocalProgress(bookUrl: book.bookUrl),
              snap.updatedAt >= book.durChapterTime else { return fallback }
        return (
            index: min(max(0, snap.index), max(0, chapters.count - 1)),
            position: snap.position,
            updatedAt: snap.updatedAt
        )
    }

    private func loadChapters() async {
        guard let provider else { return }
        loading = true
        loadingTarget = nil
        error = nil
        // 开章绝对上限：目录+进度+正文+评论组共用 5 秒预算，
        // 从进阅读器起算；缓存目录/正文命中零等待直接上屏，
        // 冷章超时正文先上、评论后台补。
        let openDeadline = Date().addingTimeInterval(5)
        var usedCachedTOC = false
        do {
            // 目录缓存优先（后端与本地书源同口径）：有缓存先开章，
            // 新目录后台复核（refreshServerTOCIfNeeded 前缀保护），
            // 不再每次打开先等目录网络、失败再退缓存叠加阻塞。
            if let cached = ReaderCache.loadTOC(bookUrl: book.bookUrl), !cached.isEmpty {
                chapters = cached
                usedCachedTOC = true
            } else {
                let remaining = max(0.05, openDeadline.timeIntervalSinceNow)
                guard let fresh = try await TrueRace.deadline(seconds: remaining, operation: {
                    try await provider.chapters()
                }) else {
                    self.error = "目录加载超时，请重试"
                    loading = false
                    return
                }
                chapters = fresh
                guard !chapters.isEmpty else {
                    self.error = "这本书的目录是空的，书源可能暂时不可用"
                    loading = false
                    return
                }
                ReaderCache.saveTOCAuthoritative(bookUrl: book.bookUrl, chapters: chapters)
            }
            var target = min(max(0, startChapter ?? book.durChapterIndex), max(0, chapters.count - 1))
            if startChapter != nil {
                await loadChapter(target, restorePosition: startPosition ?? 0, restoring: false, deadline: openDeadline)
            } else {
                // PF-05：进度与正文并行竞速——进度 300ms 内回包仍按远端进度定位；
                // 超时则先按本地进度开章，远端进度随后在后台静默纠偏。
                // 本地进度是书架快照与手机本地快照里较新的那个。
                let base = localBaseProgress()
                let localTarget = base.index
                let localPosition = base.position
                // 本地快照的时间也进水位：比它旧的服务端进度不再把人拉回去。
                lastLocalSaveAtMs = max(lastLocalSaveAtMs, base.updatedAt)
                let localBookUrl = book.bookUrl
                let progressTask = Task { await provider.progress() }
                let latest = await raceProgress(progressTask)
                if let latest, latest.index != localTarget || latest.position != localPosition {
                    // 打开时先以最新进度为准（另一台设备可能刚读过）
                    lastAcceptedAtMs = latest.updatedAt
                    target = lowestPaced(latest.index, chapters.count)
                    await loadChapter(target, restorePosition: latest.position, restoring: true, deadline: openDeadline)
                    if latest.index != book.durChapterIndex {
                        showSyncBanner("已跟随最新进度：第 \(target + 1) 章")
                    }
                } else {
                    await loadChapter(localTarget, restorePosition: localPosition, restoring: true, deadline: openDeadline)
                    // 进度随后回包：只在位置确实不同、且用户停手 3 秒以上时才静默纠偏。
                    // 跨章用 loadChapter 跳变，同章只改 restoreTarget、不重载正文；
                    // 还要过远程进度水位，避免一份比本地还旧的进度把人拉回去。
                    openProgressTask?.cancel()
                    openProgressTask = Task {
                        guard let latest = await progressTask.value else { return }
                        guard !Task.isCancelled else { return }
                        guard book.bookUrl == localBookUrl, !chapters.isEmpty else { return }
                        // 用户已翻到别的章：不再纠偏，跨设备同步交给轮询/SSE。
                        guard index == localTarget else { return }
                        guard latest.index != localTarget || latest.position != localPosition else { return }
                        guard latest.updatedAt > remoteProgressWatermarkMs else { return }
                        guard Date().timeIntervalSince(lastScrollAt) > 3 else { return }
                        lastAcceptedAtMs = latest.updatedAt
                        if latest.index != index {
                            let newTarget = lowestPaced(latest.index, chapters.count)
                            showSyncBanner("已跟随最新进度：第 \(newTarget + 1) 章")
                            await loadChapter(newTarget, restorePosition: latest.position, restoring: true)
                        } else {
                            let paragraph = paragraphIndex(for: latest.position)
                            guard paragraph != topParagraph else { return }
                            showSyncBanner("已同步最新阅读位置")
                            restoreTarget = paragraph
                        }
                    }
                }
            }
            startPolling()
            if usedCachedTOC {
                Task { await refreshServerTOCIfNeeded() }
            }
        } catch {
            if let cached = ReaderCache.loadTOC(bookUrl: book.bookUrl), !cached.isEmpty {
                chapters = cached
                showingCache = true
                notice = "网络不可用，已使用本地缓存的目录"
                let base = localBaseProgress()
                await loadChapter(base.index, restorePosition: base.position, restoring: true, deadline: openDeadline)
                startPolling()
                Task { await refreshServerTOCIfNeeded() }
            } else {
                self.error = error.localizedDescription
                loading = false
            }
        }
    }

    /// 后端目录缓存先显示，再后台对一次；只接受“前缀完全一致、末尾新增”的更新，
    /// 避免目录重排时把当前阅读位置挪到别的章。
    /// 前缀不符时不再直接丢弃：目录超过 7 天没刷新、或差异只在小范围（≤5 处）时，
    /// 以下载的新目录为准，按标题重定位当前章，并使标题/地址变化的章节正文缓存失效；
    /// 差异大且目录未过期时仍沿用旧目录，避免一次异常目录把正在读的位置打乱。
    /// CT-B05：后台复核目录时用 refreshChapters() 绕过后端缓存，否则书源端目录
    /// 改名/增删章节后，后端永远返回旧缓存，复核等于白做。手动下拉刷新时
    /// announceIfUnchanged 为真，目录无变化也给一句“已是最新”，避免用户以为没反应。
    private func refreshServerTOCIfNeeded(announceIfUnchanged: Bool = false) async {
        // 后端与本地书源共用后台目录复核：refreshChapters 本地
        // 默认走 chapters()，采纳规则（前缀保护/小差异重定位）一致。
        guard let provider else { return }
        let bookUrl = book.bookUrl
        let cached = chapters
        guard !cached.isEmpty else { return }
        // 目录种子已上屏定位；tocFreshness 新鲜（1 天内）不发
        // 后台复核，过期才后台对新目录，永不前台等网络。
        // 手动下拉刷新（announce）绕过新鲜门现拉。
        if !announceIfUnchanged,
           ReaderCache.tocFreshness(bookUrl: bookUrl).isFresh {
            return
        }
        guard let fresh = try? await provider.refreshChapters(), !fresh.isEmpty else { return }
        guard book.bookUrl == bookUrl, provider.book.bookUrl == bookUrl else { return }
        let common = min(cached.count, fresh.count)
        let prefixMatches = (0..<common).allSatisfy {
            cached[$0].title == fresh[$0].title && cached[$0].url == fresh[$0].url
        }
        guard prefixMatches, fresh.count > cached.count else {
            // 内容完全一致：什么都不做；手动刷新时告诉用户已是最新。
            if prefixMatches, fresh.count == cached.count {
                if announceIfUnchanged { notice = "目录已是最新，共 \(fresh.count) 章" }
                return
            }
            // 不是“前缀一致 + 末尾新增”：只有目录过期（tocTTL）
            // 或差异很小时才采纳新目录。
            let tocExpired = !ReaderCache.tocFreshness(bookUrl: bookUrl).isFresh
            let differing = (0..<common).filter {
                cached[$0].title != fresh[$0].title || cached[$0].url != fresh[$0].url
            }
            guard tocExpired || differing.count <= 5 else { return }
            // 当前章必须在新目录里按标题找得到，否则不擅自换目录。
            let currentTitle = chapters.indices.contains(index) ? chapters[index].title : ""
            guard !currentTitle.isEmpty,
                  let newIndex = fresh.firstIndex(where: { $0.title == currentTitle }) else { return }
            // 标题/地址变化的章节正文缓存失效：旧正文可能是换源/纠错前的版本。
            for i in differing {
                ReaderCache.clearChapter(bookUrl: bookUrl, index: i, identity: provider.commentCacheIdentity)
            }
            chapters = fresh
            ReaderCache.saveTOCAuthoritative(bookUrl: bookUrl, chapters: fresh)
            if newIndex != index {
                let position = paragraphs.prefix(topParagraph).reduce(0) { $0 + $1.count }
                notice = "目录已更新，当前章节已按标题重定位"
                await loadChapter(newIndex, restorePosition: position, restoring: true)
            } else {
                notice = "目录已更新"
            }
            return
        }
        chapters = fresh
        ReaderCache.saveTOCAuthoritative(bookUrl: bookUrl, chapters: fresh)
        notice = "目录已更新，新增 \(fresh.count - cached.count) 章"
    }

    /// CT-B05：目录页下拉刷新的入口。后端模式走 refreshServerTOCIfNeeded（带 refresh），
    /// 本地模式本来每次都现拉目录，直接重拉一次即可。
    private func refreshTOCUserInitiated() async {
        guard let provider else { return }
        if provider.kind == .server {
            await refreshServerTOCIfNeeded(announceIfUnchanged: true)
            return
        }
        guard let fresh = try? await provider.chapters(), !fresh.isEmpty else {
            notice = "重新拉取目录失败"
            return
        }
        chapters = fresh
        ReaderCache.saveTOCAuthoritative(bookUrl: book.bookUrl, chapters: fresh)
        notice = "目录已刷新，共 \(fresh.count) 章"
    }

    private func lowestPaced(_ value: Int, _ count: Int) -> Int {
        min(max(0, value), max(0, count - 1))
    }

    /// 网络正文拿不到时的缓存兜底：有缓存就上屏+提示，返回 true；没有缓存
    /// 返回 false，调用方再报错。密钥占位缓存会清掉并返回 false。
    private func presentCacheFallback(
        next: Int,
        generation: Int,
        expectedTitle: String,
        targetBookUrl: String,
        targetProviderBookUrl: String,
        startAtEnd: Bool,
        restorePosition: Int?,
        restoring: Bool,
        provider: any ReaderDataProvider,
        noticeMessage: String,
        deadline: Date
    ) async -> Bool {
        guard localFileBook == nil,
              let cached = ReaderCache.loadChapter(bookUrl: book.bookUrl, index: next, convert: convertMode),
              cached.title.isEmpty || cached.title == expectedTitle else { return false }
        guard generation == loadGeneration, targetBookUrl == book.bookUrl else {
            loading = false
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
            textFromCache: true, deadline: deadline
        )
        if presented { loadDpCardImages() }
        return true
    }

    /// 正文先上屏的那一半：状态一次写完、只排一次版。
    /// 1.9.90 首屏只出正文（卷页与滚动两模式共用）；评论随后由回填与静默刷新
    /// 接进来并动画展开，不在这里写。
    private func presentChapterWithExtras(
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
        deadline: Date
    ) async -> Bool {
        guard let provider else { return false }
        guard generation == loadGeneration,
              targetBookUrl == book.bookUrl,
              provider.book.bookUrl == targetProviderBookUrl else {
            loading = false
            return false
        }
        // 交付口径：正文缓存命中零等待同帧上屏，不等评论组/目录
        // 网络，缺的组后台补齐合并；只有冷章（正文现拉）才走严格
        // 等待，且从 loadChapter 开章起算绝对 5 秒总上限（含目录/
        // 正文已耗时间），超时正文先上。种子只同步读盘拼装，
        // 不再 await 异步读盘拖住上屏帧。
        let identity = provider.commentCacheIdentity
        let cachedDP = ReaderCache.loadDP(
            bookUrl: book.bookUrl, index: next, identity: identity)
        let cachedDiscussions = ReaderCache.loadDiscussions(
            bookUrl: book.bookUrl, index: next, identity: identity)
        let resident = sections.first {
            $0.chapterIndex == next && $0.state == .ready
        }
        // 完整缓存判定按组门控：关掉的组不算未齐，作者说空
        // 永不算未齐（无接口恒空不占等待）。markers 为空只有
        // 已 settled 真空才算齐，没拉到的未知空不算齐。
        // 完整判定按组门控且不要求非空：markers 真空 settled、
        // discussions 覆盖全部 markers 段（含真空）即齐；未知空
        // 不算齐。关掉的组、作者说空永不算未齐。
        let seedMarkersForJudge = DpMarker.normalized(
            (cachedDP?.markers ?? []) + (resident?.markers ?? []))
        let seedDiscussionsForJudge = ParagraphDiscussion.normalized(
            (cachedDiscussions?.discussions ?? []) + (resident?.discussions ?? []))
        let cacheComplete = localFileBook != nil
            || discussionsGroupComplete(
                chapter: next, markers: seedMarkersForJudge,
                discussions: seedDiscussionsForJudge,
                completeFlag: (cachedDiscussions?.complete ?? false)
                    || (resident?.discussionsComplete ?? false))
        var groupsSettled = cacheComplete
        var waitedGroups = false
        // 严格等待只冷章：缓存正文命中直接上屏；冷章也只等到
        // 绝对上限剩余时间，上限已过不等、正文先上。
        if commentsWaitAll, !textFromCache, !cacheComplete, needsMarkers,
           deadline.timeIntervalSinceNow > 0 {
            waitedGroups = true
            // 本地书源 markers 依赖正文 raw 解析：正文到手后热评组
            // 才有入参，此时重发一组（后端组已在并行跑，不重发）。
            if provider.kind == .local {
                startChapterInteractionPrefetch(for: next)
            }
            groupsSettled = await waitForChapterInteractionGroups(
                chapter: next, generation: generation, deadline: deadline)
            guard generation == loadGeneration,
                  targetBookUrl == book.bookUrl,
                  provider.book.bookUrl == targetProviderBookUrl else {
                loading = false
                return false
            }
        }
        // 上屏前拼整章 bundle 种子：四组材料一次交给 applyContent，
        // 快照+live 同帧就位，分页只算一次，不再正文先上屏后回填重排。
        var seed = ChapterCommentBundle(chapter: next)
        if let cachedDP, !cachedDP.markers.isEmpty {
            seed.markers = DpMarker.normalized(cachedDP.markers)
            // 关气泡：cards 不进种子/排版/下载，markers 只作
            // 热评/本章说最小入参（见 markersOnlyForHotOrChapter）。
            seed.cards = interactionMarkers && provider.kind == .server
                ? DpCard.normalized(cachedDP.cards) : []
        }
        if seed.markers.isEmpty, waitedGroups,
           deadline.timeIntervalSinceNow > 0,
           let task = dpFetchTask, dpFetchChapter == next,
           let result = (try? await TrueRace.deadline(
               seconds: min(1, max(0.05, deadline.timeIntervalSinceNow))) {
               try await task.value
           }) ?? nil {
            noteMarkersResult(chapter: next, markers: result.markers)
            seed.markers = DpMarker.normalized(result.markers)
            seed.cards = provider.kind == .server
                ? DpCard.normalized(result.cards) : []
        }
        if needsMarkers, seed.markers.isEmpty, !textFromCache,
           provider.kind == .local, localFileBook == nil,
           deadline.timeIntervalSinceNow > 0,
           let result = (try? await TrueRace.deadline(
               seconds: min(2, max(0.05, deadline.timeIntervalSinceNow))) {
               try await provider.paragraphComments(index: next, priority: .current)
           }) ?? nil {
            noteMarkersResult(chapter: next, markers: result.markers)
            seed.markers = DpMarker.normalized(result.markers)
        }
        if let resident {
            // 种子与驻留材料并集，只增不减，不互相覆盖丢段。
            seed.markers = DpMarker.normalized(seed.markers + resident.markers)
            seed.cards = DpCard.normalized(seed.cards + resident.cards)
            seed.discussions = ParagraphDiscussion.normalized(
                seed.discussions + resident.discussions)
            seed.discussionsComplete = seed.discussionsComplete
                || resident.discussionsComplete
            if seed.failedParagraphs.isEmpty {
                seed.failedParagraphs = resident.failedParagraphs
            }
        }
        let freshDiscussions = ReaderCache.loadDiscussions(
            bookUrl: book.bookUrl, index: next, identity: identity)
        if let freshDiscussions, !freshDiscussions.discussions.isEmpty {
            let fresh = Set(freshDiscussions.discussions.map { $0.marker.paragraph })
            let kept = seed.discussions.filter { !fresh.contains($0.marker.paragraph) }
            seed.discussions = ParagraphDiscussion.normalized(
                kept + freshDiscussions.discussions)
            seed.discussionsComplete = seed.discussionsComplete
                || freshDiscussions.complete
            if seed.failedParagraphs.isEmpty {
                seed.failedParagraphs = freshDiscussions.failedParagraphs
            }
        }
        // 作者说种子进 bundle：邻章/预加载暂存优先，其次本章
        // 并行组结果；关 author 不种子。空不算未齐。
        if interactionAuthor {
            let authorResult = authorNoteByChapter[next]
                ?? (chapterInteractionChapter == next ? chapterInteractionResult : nil)
            seed.authorNote = authorResult?.authorNote
            seed.authorNoteComments = authorResult?.authorNoteComments?.comments ?? []
        }
        pendingBundleSeed = seed
        // 整包定稿判定：组已齐且（真无段评或热评完整）才冻结快照；
        // 超时/部分失败允许后台补齐后只重排一次。关掉的组与
        // 作者说空都不算未齐。
        // 1.9.171：热评只覆盖部分段不许整包定稿冻结，后段必须补齐。
        // 整包定稿纳入本章说组：神评/本章说任一组开，discussions
        // 未覆盖全部段就不定稿冻结，后台补齐后重排一次落末页。
        // 缓存章零等待上屏时 groupsSettled 只认实际齐判定，
        // 未齐不定稿、后台补；真空 settled 齐了才定稿。
        let seedHotComplete = discussionsGroupComplete(
            chapter: next, markers: seed.markers,
            discussions: seed.discussions,
            completeFlag: seed.discussionsComplete)
        wholeDeliveredChapter = (localFileBook != nil
            || (groupsSettled && seedHotComplete)) ? next : -1
        let bundleCompleteness = seed.completeness(
            bubbleOn: interactionMarkers, hotOn: interactionHot,
            chapterOn: interactionChapter, authorOn: interactionAuthor,
            markersSettled: markersSettledChapters.contains(next))
        Diagnostics.shared.record("LOAD",
            "第\(next + 1)章交付 来源=\(textFromCache ? "缓存零等待" : "冷章等齐") settled=\(groupsSettled) 气泡=\(seed.markers.count)/\(bundleCompleteness.bubble) 热评=\(seed.discussions.count)/\(bundleCompleteness.hot) 本章说Top3=\(seed.top3Items.count)/\(bundleCompleteness.chapter) 作者说=\(seed.authorNoteComments.count)/\(bundleCompleteness.author) 完整=\(seedHotComplete) markers最小化=\(markersOnlyForHotOrChapter)")
        index = next
        if boundaryLoadTarget == nil { displayedChapterTitle = chapterTitle }
        wantsLastPage = startAtEnd && turnMode != "scroll"
        showingCache = cacheFallback
        titleScrolledOut = false
        // 1.9.129：换章复位大标题首帧门控——chapterPage 还是旧章页码，
        // 首帧不按它判断，等本章 syncCurlPage / onPageChanged 刷新后再定。
        titlePageSynced = false
        applyContent(text)
        // 1.9.90 首屏只出正文：这里不再写段评/热评/卡片图（也不标 discussions
        // 已定稿，否则回填会早退）；applyContent 已触发回填，评论随后接进来
        // 并动画展开（见 revealNewCommentsAnimated）。
        loadedBookUrl = book.bookUrl
        loadedIndex = next
        // 二期：无缝滚动以本章为中心重建驻留窗口（目录跳章/底栏换章
        // 都走这里）；关开关时清窗口回退旧换章行为。
        resetSeamlessSections()
        // 正文已上屏就关 loading，落点立刻结算；排版后台准备，
        // 不 await 分页拖住交付（缓存章空白三点的一段来源）。
        loading = false
        let offset = startAtEnd ? Int.max / 4 : (restorePosition ?? (restoring ? book.durChapterPos : 0))
        topParagraph = startAtEnd
            ? max(0, paragraphs.count - 1)
            : paragraphIndex(for: offset)
        if turnMode != "scroll" {
            // 分页比较的是 plain 系页首：offset 是字符偏移，要先换算成段号
            // 再取 plain 偏移，否则长章节会偏早整页；章尾仍用 Int.max/4 走 wantsLastPage。
            curlTargetOffset = startAtEnd ? offset : plainOffset(ofParagraph: paragraphIndex(for: offset))
            lastCurlChapter = -1
            // 落末页口径：startAtEnd 用 -1 哨兵（分页器认最后一页，
            // 本章说页），不再无条件写 0 被 rebuild 落到第一页并
            // 清掉章末意图；下一章/新章落第一页写 0。
            curlPageIndex = startAtEnd ? -1 : 0
            if startAtEnd { chapterPage = max(1, chapterPageCount) }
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
            // 先还原到上次位置；如果还在第一段，就保留大章节标题，
            // 否则开头只剩正文、章节名被滚出屏幕。
            let paragraph = paragraphIndex(for: offset)
            restoreTarget = paragraph > 0 ? paragraph : -1
        } else {
            // 新章节必须回到顶部（连章节标题一起），否则会停在上一章的滚动位置
            restoreTarget = -1
            if !cacheFallback { saveProgress(force: true) }
        }
        // target 结算后 bump reflow，分页器 task 必按新锚点重定位；
        // 排版后台准备，算完 bump reflow 换真页并按 wantsLastPage
        // 落本章说最后一页。
        curlReflowRevision += 1
        scheduleCurlLayoutPrepare()
        if let noticeMessage { notice = noticeMessage }
        // 1.9.133 14C：预加载暂缓到上屏 + zoom 动画（约 0.35 秒）结束后再跑，
        // 别和开场动画抢主线程；0.35 秒后已翻走即丢弃，不追着跑。
        let preloadedNext = next
        let presentedGeneration = generation
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, presentedGeneration == loadGeneration, index == preloadedNext else { return }
            startPreload(after: preloadedNext)
        }
        return true
    }

    /// 评论是否已展开到可见（气泡/卡片按段落逐个淡入的开关）。
    private func isCommentRevealed(_ paragraph: Int) -> Bool {
        // 1.9.167 阶段1：可见性由数据派生，不再由揭示名单决定。
        // 有气泡/热评/本章说数据就可见，动画只做增量淡入；名单清零
        // 或时序错位不再让已排版的卡片变透明消失。
        if paragraph == paragraphs.count {
            return interactionChapter && !discussions.isEmpty
        }
        let bubbleVisible = interactionMarkers
            && (dpMarkers.contains { $0.paragraph == paragraph }
                || layoutExtrasSnapshot.markers.contains { $0.paragraph == paragraph })
        let hotVisible = interactionHot
            && discussions.contains { $0.marker.paragraph == paragraph }
        if bubbleVisible || hotVisible { return true }
        return revealedCommentParagraphs.contains(paragraph)
            && (interactionMarkers || interactionHot)
    }

    /// 1.9.90 评论动画展开：新到的气泡/卡片按段落从上往下逐个淡入展开
    ///（间隔约 0.15 秒，总时长封顶约 1.2 秒）；1.9.98：卷页气泡是行内
    /// 附件，淡入由分页器 Coordinator 做（改附件透明度、不重排），滚动
    /// 模式仍是 SwiftUI 视图透明度/缩放动画。已展开过的不重播；
    /// 换章由 applyContent 清掉状态。
    private func revealNewCommentsAnimated() {
        let chapter = index
        let bookUrl = book.bookUrl
        commentRevealGeneration += 1
        let generation = commentRevealGeneration
        var pending: [Int] = []
        // 1.9.98：揭示名单 = live 标记 ∪ 快照标记。快照有槽位的段即使
        // live 标记还没回填（或网络回来的标记变了），也要揭示——槽位已
        // 在排版里占了位置，不揭示就留一个透明占位；显示的条数是快照数，
        // 下次开章再按新快照纠正。Top-3 键只认 live 态，不进快照。
        let snapshotParagraphs = Set(
            DpMarker.normalized(layoutExtrasSnapshot.markers)
                .filter { $0.count > 0 }
                .map(\.paragraph)
        )
        let liveParagraphs = Set(sortedMarkers.map(\.paragraph))
        if (markerByParagraph[-1] != nil || snapshotParagraphs.contains(-1)),
           !revealedCommentParagraphs.contains(-1) {
            pending.append(-1)
        }
        for paragraph in liveParagraphs.union(snapshotParagraphs).sorted()
        where paragraph >= 0 && !revealedCommentParagraphs.contains(paragraph) {
            pending.append(paragraph)
        }
        let top3Key = paragraphs.count
        if interactionChapter, !sortedMarkers.isEmpty, !discussions.isEmpty, !revealedCommentParagraphs.contains(top3Key) {
            pending.append(top3Key)
        }
        if !interactionMarkers {
            pending = pending.filter { $0 == top3Key }
        }
        guard !pending.isEmpty else { return }
        // 滚动模式：评论是段后内流视图，到达时会把下方内容顶下去。先记下
        // 当前顶段的屏内位置，布局更新后按位移量补偿 scrollPosition，
        // 正在看的那段不动、不顶走当前页（锚点在 updateTopParagraph 里消费）。
        // 卷页模式评论是行内附件，不改排版、不改页，这里不做任何事——
        // 旧的整页先隐再淡入已删除：它是 d_028（5.7 秒）整页变暗的来源。
        if turnMode == "scroll" {
            scrollCommentAnchorParagraph = topParagraph
            // offsetsBox.values 是最近一次滚动偏好上报的段落屏内位置（字典版
            // updateTopParagraph 每 100ms 刷新），直接读它。
            scrollCommentAnchorOffset = offsetsBox.values[topParagraph] ?? 0
            scrollCommentAnchorArmedAt = Date()
        }
        commentRevealTask?.cancel()
        let interval = min(0.15, 1.2 / Double(max(1, pending.count)))
        commentRevealTask = Task {
            for (i, paragraph) in pending.enumerated() {
                if i > 0 { try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) }
                guard !Task.isCancelled, generation == commentRevealGeneration, chapter == index, book.bookUrl == bookUrl else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    revealedCommentParagraphs.insert(paragraph)
                }
            }
        }
    }

    /// deadline：开章绝对上限（目录/正文/评论组共用 5 秒），
    /// loadChapters 传入含目录耗时；章间切换不传、从本次开章起算。
    private func loadChapter(_ target: Int, restorePosition: Int? = nil, restoring: Bool = false, startAtEnd: Bool = false, ignoringCache: Bool = false, deadline: Date? = nil) async {
        let deadline = deadline ?? Date().addingTimeInterval(
            ReaderDeliveryDefaults.coldChapterDeadlineSeconds)
        guard let provider, !chapters.isEmpty else { return }
        // 1.9.89 抢占：新请求不等旧请求跑完。旧请求代次作废，在下一个
        // 有界等待后遇到守卫即收尾，defer 接上最新请求；先清遮罩，不让
        // 旧章的半透明+转圈继续挂着（回翻无缓存章再切回来也卡住的根因）。
        guard !loadingChapter else {
            loadGeneration += 1
            pendingChapter = ChapterLoadRequest(
                target: target,
                restorePosition: restorePosition,
                restoring: restoring,
                startAtEnd: startAtEnd,
                ignoringCache: ignoringCache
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
        // 1.9.135：快照刷新防抖任务随切章取消，不写新章。
        layoutExtrasSnapshotRefreshTask?.cancel()
        layoutExtrasSnapshotRefreshTask = nil
        layoutExtrasSnapshotRefreshChapter = -1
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
                        ignoringCache: pending.ignoringCache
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
                loading = false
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
                    cacheFallback: false, textFromCache: true, deadline: deadline
                )
                if presented {
                    loadDpCardImages()
                    refreshChapterTextSilentlyIfStale(chapter: next, provider: provider, bookUrl: book.bookUrl)
                }
                return
            }
        }
        // 冷章正文拉取只用总上限剩余时间：到手后评论组也只等到
        // 上限，超时正文先上；正文超时/失败用缓存兜底，没有就
        // 报错+重试，任何路径都不许一直空白转圈。
        switch await fetchContentWithTimeout(
            index: next, convert: convertMode.isEmpty ? nil : convertMode,
            provider: provider,
            seconds: max(0.05, deadline.timeIntervalSinceNow)) {
        case .success(let text):
            guard generation == loadGeneration,
                  targetBookUrl == book.bookUrl,
                  provider.book.bookUrl == targetProviderBookUrl else {
                loading = false
                return
            }
            if ReaderKeyPrompt.isPrompt(text) {
                loading = false
                self.error = "这个书源需要密钥，请到书源管理填写后再阅读"
                notice = self.error
                return
            }
            let title = chapters.indices.contains(next) ? chapters[next].title : ""
            // PF-01：转换后文本按转换 key 单独缓存，简体与繁体互不串味。
            ReaderCache.saveChapter(bookUrl: book.bookUrl, index: next, title: title, text: text, convert: convertMode)
            let presented = await presentChapterWithExtras(
                text: text, next: next, generation: generation,
                targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
                startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
                cacheFallback: false, textFromCache: false, deadline: deadline
            )
            if presented { loadDpCardImages() }
            return
        case .failure(let error):
            if await presentCacheFallback(
                next: next, generation: generation, expectedTitle: expectedTitle,
                targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
                startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
                provider: provider, noticeMessage: "网络不可用，已显示本地缓存的本章",
                deadline: deadline
            ) { return }
            if paragraphs.isEmpty {
                self.error = error.localizedDescription
            } else {
                notice = "本章加载失败：\(error.localizedDescription)"
            }
            loading = false
        case nil:
            if await presentCacheFallback(
                next: next, generation: generation, expectedTitle: expectedTitle,
                targetBookUrl: targetBookUrl, targetProviderBookUrl: targetProviderBookUrl,
                startAtEnd: startAtEnd, restorePosition: restorePosition, restoring: restoring,
                provider: provider, noticeMessage: "网络较慢，已显示本地缓存的本章",
                deadline: deadline
            ) { return }
            if paragraphs.isEmpty {
                self.error = "本章加载超时，请重试"
            } else {
                notice = "本章加载超时，请重试"
            }
            loading = false
        }
    }

    private func applyContent(_ text: String) {
        paragraphs = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // PF-37：换章后旧章的待恢复目标与旋转锚点失效，不能带到新章。
        pendingRestoreTarget = nil
        rotationAnchorParagraph = nil
        rotationAppliedParagraph = nil
        // PF-06：正文内容哈希与总字数只在这里算一次（正文只在这里变），
        // 供分页正文缓存指纹与进度条复用；不放在每次 body 求值里重算。
        layoutBodyParagraphsHash = CurlLayoutDiskCache.sha256Hex(text)
        cachedTotalChars = paragraphs.reduce(0) { $0 + ($1 as NSString).length }
        discussionsTask?.cancel()
        discussionsGeneration += 1
        paragraphCommentsTask?.cancel()
        paragraphCommentsGeneration += 1
        // 1.9.143 C：live 态先用盘上快照种子（下方 takeLayoutExtrasSnapshot
        // 后回填），不再清零等回填——已缓存章气泡/卡/Top-3 与正文同帧出现。
        dpMarkers = []
        dpCards = []
        discussions = []
        discussionsFetchedChapter = -1
        discussionsFetchingChapter = -1
        discussionsFetchFailedChapter = -1
        discussionsCompleteChapter = -1
        discussionsFailedParagraphs = []
        discussionsMarkerFingerprint = ""
        discussionsLoadedChapter = -1
        // 1.9.90 评论动画展开状态随换章清掉：新章正文先出，气泡/卡片再逐个淡入。
        // 1.9.91：卷页整页淡入已删除（curlPagesVisible/curlFadeTask 不复存在）；
        // 延迟重试标记随换章重置，新章的空段评 30 秒后可再试一次。
        revealedCommentParagraphs = []
        commentRevealTask?.cancel()
        commentRevealGeneration += 1
        // 1.9.135：快照刷新防抖任务随换章取消，不写新章。
        layoutExtrasSnapshotRefreshTask?.cancel()
        layoutExtrasSnapshotRefreshTask = nil
        layoutExtrasSnapshotRefreshChapter = -1
        // 热评快速重试档位随换章清零重跑。
        resetHotRetry()
        scrollCommentAnchorParagraph = nil
        // 1.9.133 13b：回翻落章末的补滚标记随换章失效。
        endArrivalAt = nil
        // 1.9.96：开章先拼排版快照（同步读盘上缓存），再算页码统计——
        // refreshPageStats / curlLayoutBody 用的评论材料只来自这份快照，
        // live 态已清掉，排版不读 live 态。快照只在开章时刷新一次。
        layoutExtrasSnapshot = takeLayoutExtrasSnapshot(chapter: index)
        // 阶段1：驻留 section 材料与盘上快照合并为同一种子（只增不减），
        // 来回切章不因读盘时序/identity 把已显示的卡清掉。
        if let section = sections.first(where: { $0.chapterIndex == index && $0.state == .ready }) {
            if interactionMarkers, layoutExtrasSnapshot.markers.isEmpty { layoutExtrasSnapshot.markers = section.markers }
            if interactionMarkers, layoutExtrasSnapshot.cards.isEmpty { layoutExtrasSnapshot.cards = section.cards }
            if interactionChapter, layoutExtrasSnapshot.top3Markers.isEmpty {
                layoutExtrasSnapshot.top3Markers = section.markers
            }
            let seedParagraphs = Set(layoutExtrasSnapshot.discussions.map { $0.marker.paragraph })
            let extra = section.discussions.filter { !seedParagraphs.contains($0.marker.paragraph) }
            if interactionHot, !extra.isEmpty {
                layoutExtrasSnapshot.discussions = ParagraphDiscussion.normalized(
                    layoutExtrasSnapshot.discussions + extra)
            }
            if interactionChapter {
                let top3Paragraphs = Set(layoutExtrasSnapshot.top3Discussions.map { $0.marker.paragraph })
                let top3Extra = section.discussions.filter { !top3Paragraphs.contains($0.marker.paragraph) }
                if !top3Extra.isEmpty {
                    layoutExtrasSnapshot.top3Discussions = ParagraphDiscussion.normalized(
                        layoutExtrasSnapshot.top3Discussions + top3Extra)
                }
            }
        }
        // 1.9.168 整章 bundle 种子并入快照（只增不减）：冷章四组
        // 材料还没落盘时也同帧进排版，不等回填写回快照重排。
        if let seed = pendingBundleSeed, seed.chapter == index {
            pendingBundleSeed = nil
            if interactionMarkers, layoutExtrasSnapshot.markers.isEmpty {
                layoutExtrasSnapshot.markers = seed.markers
            }
            if interactionMarkers, layoutExtrasSnapshot.cards.isEmpty {
                layoutExtrasSnapshot.cards = seed.cards
            }
            if interactionChapter, layoutExtrasSnapshot.top3Markers.isEmpty {
                layoutExtrasSnapshot.top3Markers = seed.markers
            }
            let seedParagraphs = Set(
                layoutExtrasSnapshot.discussions.map { $0.marker.paragraph })
            let extra = seed.discussions.filter {
                !seedParagraphs.contains($0.marker.paragraph)
            }
            if interactionHot, !extra.isEmpty {
                layoutExtrasSnapshot.discussions = ParagraphDiscussion.normalized(
                    layoutExtrasSnapshot.discussions + extra)
            }
            if interactionChapter {
                let top3Paragraphs = Set(
                    layoutExtrasSnapshot.top3Discussions.map { $0.marker.paragraph })
                let top3Extra = seed.discussions.filter {
                    !top3Paragraphs.contains($0.marker.paragraph)
                }
                if !top3Extra.isEmpty {
                    layoutExtrasSnapshot.top3Discussions = ParagraphDiscussion.normalized(
                        layoutExtrasSnapshot.top3Discussions + top3Extra)
                }
            }
            if layoutExtrasSnapshot.discussions.isEmpty
                && layoutExtrasSnapshot.top3Discussions.isEmpty
                || seed.discussionsComplete {
                layoutExtrasSnapshot.top3State = Top3DiscussionState(
                    complete: seed.discussionsComplete
                        && markersKnown(chapter: index, markers: seed.markers)
                        && hotCoverageComplete(
                            markers: seed.markers,
                            discussions: layoutExtrasSnapshot.discussions
                                + layoutExtrasSnapshot.top3Discussions),
                    failedParagraphs: seed.failedParagraphs)
            }
            // 作者说种子 live：滚动显示与 sheet 直接读 live 态。
            if interactionAuthor, seed.authorNote != nil
                || !seed.authorNoteComments.isEmpty {
                layoutExtrasSnapshot.authorNote = seed.authorNote
                layoutExtrasSnapshot.authorNoteComments = seed.authorNoteComments
                let existingChapterPage = chapterInteractionChapter == index
                    ? chapterInteractionResult.chapterPage : nil
                chapterInteractionChapter = index
                chapterInteractionResult = ChapterInteractionResult(
                    chapterPage: existingChapterPage,
                    authorNote: seed.authorNote,
                    authorNoteComments: seed.authorNoteComments.isEmpty
                        ? nil
                        : ChapterCommentsPage(comments: seed.authorNoteComments))
                authorNoteByChapter[index] = chapterInteractionResult
            }
        }
        if !layoutExtrasSnapshot.markers.isEmpty {
            dpMarkers = layoutExtrasSnapshot.markers
        } else if needsMarkers, !layoutExtrasSnapshot.top3Markers.isEmpty {
            // 气泡组关、本章说/神评开：markers 数据仍进 live 供
            // Top-3/热评入参，气泡显示仍认 markers 组门控。
            dpMarkers = layoutExtrasSnapshot.top3Markers
        }
        if !layoutExtrasSnapshot.cards.isEmpty { dpCards = layoutExtrasSnapshot.cards }
        let snapshotDiscussions = ParagraphDiscussion.normalized(
            layoutExtrasSnapshot.discussions + layoutExtrasSnapshot.top3Discussions)
        if !snapshotDiscussions.isEmpty {
            discussions = snapshotDiscussions
            discussionsMarkerFingerprint = ReaderCache.markerFingerprint(
                layoutExtrasSnapshot.markers.isEmpty
                    ? layoutExtrasSnapshot.top3Markers
                    : layoutExtrasSnapshot.markers)
            discussionsLoadedChapter = index
            discussionsFailedParagraphs = layoutExtrasSnapshot.top3State.failedParagraphs
            let snapshotMarkers = !layoutExtrasSnapshot.markers.isEmpty
                ? layoutExtrasSnapshot.markers : layoutExtrasSnapshot.top3Markers
            if layoutExtrasSnapshot.top3State.complete,
               markersKnown(chapter: index, markers: snapshotMarkers),
               hotCoverageComplete(markers: snapshotMarkers,
                                   discussions: snapshotDiscussions) {
                discussionsCompleteChapter = index
            }
            // 卡图按 src 合并保留，回切邻章不重下、不闪没。
            dpCardImages.merge(layoutExtrasSnapshot.cardImages) { _, new in new }
        }
        // 1.9.152 孤岛口径：快照种子里的气泡/热评/本章说与正文同帧
        // 揭示，不等回填再动画展开（回填只补缺、不负责首帧可见）。
        if interactionMarkers, !dpMarkers.isEmpty {
            revealedCommentParagraphs = Set(dpMarkers.map(\.paragraph))
        }
        if interactionChapter, !discussions.isEmpty {
            revealedCommentParagraphs.insert(paragraphs.count)
        }
        // 1.9.91：统计用的正文是纯正文，不含气泡/卡片——先清旧章段评再算
        // 页码统计，仍是必要的（页码按纯正文定死，旧章段评不参与）。
        refreshPageStats()
        // 整包交付章零回填：后台静默刷新由预取/预加载落盘，
        // 不再进章现拉一遍触发重排。关 markers 不回填段评；
        // hot 开且有种子 markers 时只补热评差集。
        // 1.9.171：整包章也要核对热评覆盖——有气泡段缺热评卡
        // 就补拉差集，不许零回填把后段热评挡住。
        let hotMarkers = !dpMarkers.isEmpty ? dpMarkers : layoutExtrasSnapshot.top3Markers
        let hotCovered = Set(discussions.map { $0.marker.paragraph })
        // 神评/本章说任一组开，缺段都算未齐要补拉。
        let hotMissing = needsDiscussions && hotMarkers.contains {
            !hotCovered.contains($0.paragraph)
        }
        // markers 未知空不算整包齐：必须回填段评，不能零回填定稿。
        let markersUnknown = needsMarkers && hotMarkers.isEmpty
            && !markersSettledChapters.contains(index)
            && localFileBook == nil
        if wholeDeliveredChapter != index || hotMissing || markersUnknown {
            if markersUnknown || (needsMarkers && hotMarkers.isEmpty) {
                refreshParagraphComments()
            } else if needsDiscussions, !hotMarkers.isEmpty {
                fetchChapterComments(hotMarkers)
            } else if needsMarkers {
                refreshParagraphComments()
            }
        } else {
            discussionsFetchedChapter = index
        }
        if paragraphs.isEmpty {
            notice = "本章内容为空，可能是书源没有返回正文"
        }
    }

    private func openDpPanel(_ marker: DpMarker) {
        lastDPTap = Date()
        if marker.paragraph < 0 {
            dpPanelQuote = chapterTitle
        } else if paragraphs.indices.contains(marker.paragraph) {
            dpPanelQuote = paragraphs[marker.paragraph]
        } else {
            dpPanelQuote = ""
        }
        dpPanelTarget = marker
    }

    /// 需求 1：后端书照旧；本地书源书的段评来自面板 HTML 解析，也进讨论链路；
    /// 本地文件书没有段评数据（localFileBook != nil），保持空态。
    private func supportsChapterDiscussions(_ provider: any ReaderDataProvider) -> Bool {
        provider.hasNativeComments || (provider.kind == .local && localFileBook == nil)
    }

    /// 需求 3 精确版 Top-3 的取数：对全部有评论的段各拉一次 sort:"hot" 的
    /// 首屏（limit 条，一般为 1），各段第 1 名再由调用方全局取 agree 前三。
    /// 缓存结构不变（仍是整章一个 [ParagraphDiscussion]，现在是 N 段 ×limit 条），
    /// 旧缓存 30 秒内仍是旧形状，接受过渡期，不强行清缓存。
    /// 并发上限 8 路分批拉取（CommentRequestLimiter，1.9.135 从 4 放到 8，
    /// 与每批 8 段对齐），避免 N 段同时打后端；单段失败跳过。
    /// 1.9.135：四组互动并行出——热评不再等整章拉完才交付，每批到一批
    /// 就经 onBatch 流式交给调用方，Top-3 随到随现；作者说胖虎没有该
    /// 功能，不适用，不新造。
    /// 本地书源书走面板 HTML 解析链路（需求 1），hot 是首屏内最热、
    /// 不是全段最热；绝不调后端接口。
    private struct HotFirstsResult {
        let discussions: [ParagraphDiscussion]
        let failedParagraphs: [Int]
        var complete: Bool { failedParagraphs.isEmpty }
    }

    /// 精确版 Top-3 取数：全部段（含标题段 -1）各拉 sort:"hot", limit:1，
    /// 传 marker.url 作 panelURLHint；纯图片/纯音频/空正文保留。
    /// 单段失败、html-only、不支持、过期缓存都记入 failedParagraphs，
    /// 与“真无评论”区分，部分结果不得冒充完整精确结果。
    private func fetchHotFirsts(
        markers rawMarkers: [DpMarker],
        chapter: Int,
        provider: any ReaderDataProvider,
        limit: Int,
        stopWhenChapterChanges: Bool,
        priority: CommentFetchPriority = .current,
        onBatch: (@MainActor ([ParagraphDiscussion], [Int]) -> Void)? = nil
    ) async -> HotFirstsResult {
        let markers = DpMarker.normalized(rawMarkers)
        var collected: [ParagraphDiscussion] = []
        var failed: [Int] = []
        var start = 0
        while start < markers.count {
            if Task.isCancelled {
                failed.append(contentsOf: markers[start...].map(\.paragraph))
                break
            }
            if stopWhenChapterChanges, chapter != index {
                failed.append(contentsOf: markers[start...].map(\.paragraph))
                break
            }
            let end = min(start + 64, markers.count) // 1.9.171：整章并行一波，限流器管并发，三五秒补齐
            let chunk = Array(markers[start..<end])
            start = end
            let part: [(ParagraphDiscussion?, Int?)] = await withTaskGroup(
                of: (ParagraphDiscussion?, Int?).self
            ) { group in
                for marker in chunk {
                    group.addTask {
                        if stopWhenChapterChanges {
                            let current = await MainActor.run { self.index }
                            guard chapter == current else { return (nil, marker.paragraph) }
                        }
                        guard !Task.isCancelled else { return (nil, marker.paragraph) }
                        // lease 式限流（抢占口径）：cancelActive(.preload)
                        // 打标记后检查点感知，预加载主动让路当前章。
                        guard let lease = await CommentRequestLimiter.shared.acquireLease(priority: priority) else {
                            return (nil, marker.paragraph)
                        }
                        if await lease.isCancelled {
                            await lease.release()
                            return (nil, marker.paragraph)
                        }
                        let panel: DpPanelResult
                        do {
                            // 1.9.95：在途合并——预加载 lane 与当前章 lane 可能同时拉
                            // 同一段的面板（热评首条），只发一次请求（见
                            // dedupedCommentRequest）。key 只含段号与身份：热评
                            // 路径固定 offset 0 / limit 1 / tab all / sort hot，
                            // 点气泡的面板（forceRefresh/其他参数）不走这里。
                            // 阶段0单段 5 秒 deadline：超时记失败段走退避，
                            // 不让一段三路兜底拖住整组神评/本章说。
                            // 逐段外层 deadline 6 秒，大于内层单段请求上限：
                            // 内层先收尾记失败段，外层只兜底不抢先截断。
                            guard let racedPanel = try await TrueRace.deadline(seconds: 6, operation: {
                                try await dedupedCommentRequest(
                                    key: "panel#\(provider.book.bookUrl)#\(chapter)#\(marker.paragraph)#\(provider.commentCacheIdentity)"
                                ) {
                                    try await provider.paragraphCommentPanel(
                                        index: chapter,
                                        paragraph: marker.paragraph,
                                        offset: 0,
                                        limit: limit,
                                        tab: "all",
                                        sort: "hot",
                                        panelURLHint: marker.url,
                                        forceRefresh: false,
                                        priority: priority
                                    )
                                }
                            }) else { throw CancellationError() }
                            panel = racedPanel
                        } catch {
                            await lease.release()
                            return (nil, marker.paragraph)
                        }
                        let leaseCancelled = await lease.isCancelled
                        await lease.release()
                        // 预加载被抢占：结果丢弃记失败段，不占当前章交付；
                        // 共享请求若还有当前章等待者，由去重引用计数保活。
                        if leaseCancelled, priority == .preload {
                            return (nil, marker.paragraph)
                        }
                        let comments = Array(DpComment.normalized(panel.comments).prefix(max(1, limit)))
                        let incomplete = panel.isStaleCache
                            || panel.unavailableReason == "htmlOnly"
                            || panel.unavailableReason == "unsupported"
                            || panel.unavailableReason == "staleCache"
                        if comments.isEmpty {
                            let legitEmpty = !incomplete
                                && panel.total == 0 && panel.counts.all == 0
                                && panel.panelURL.isEmpty && panel.html.isEmpty
                            return legitEmpty ? (nil, nil) : (nil, marker.paragraph)
                        }
                        let discussion = ParagraphDiscussion(marker: marker, comments: comments)
                        return (discussion, incomplete ? marker.paragraph : nil)
                    }
                }
                var out: [(ParagraphDiscussion?, Int?)] = []
                for await item in group { out.append(item) }
                return out
            }
            for (discussion, failedParagraph) in part {
                if let discussion { collected.append(discussion) }
                if let failedParagraph { failed.append(failedParagraph) }
            }
            // 1.9.135：每批 8 段到一批就流式交一批，不等整章拉完才出 Top-3；
            // 调用方（fetchChapterComments）把累计结果写进 live 态，神评卡
            // 随到随现。静默刷新（fetchHotData）不传 onBatch，仍整章一次写回。
            onBatch?(ParagraphDiscussion.normalized(collected), Array(Set(failed)).sorted())
            // 1.9.171：不熔断停住——单段/整批失败不中断后续段，
            // 持续推进到整章，失败段走快速重试补齐。
        }
        return HotFirstsResult(
            discussions: ParagraphDiscussion.normalized(collected),
            failedParagraphs: Array(Set(failed)).sorted()
        )
    }

    /// 开章排版快照（见 layoutExtrasSnapshot）：只在 applyContent 开章时
    /// 从盘上缓存同步拼出，本章内只读不写。buildChapterLayoutBody 与
    /// plainOffset 只用这一份，不用 live 态——评论到达不改排版。
    /// 整章交付 bundle 种子即 ChapterCommentBundle（单一真相，
    /// 见 ReaderSectionStore）；作者说空不算未齐、卷页无作者说
    /// 卡位，只进种子/live + 滚动显示。
    /// 排版快照（快照拼装处按四组开关过滤）：markers/cards 认
    /// 气泡组，discussions 认神评组，top3* 认本章说组，
    /// authorNote* 认作者说组，各组互不连带。
    private struct LayoutExtrasSnapshot {
        var markers: [DpMarker] = []
        var cards: [DpCard] = []
        var discussions: [ParagraphDiscussion] = []
        var top3Markers: [DpMarker] = []
        var top3Discussions: [ParagraphDiscussion] = []
        var top3State = Top3DiscussionState()
        var cardImages: [String: UIImage] = [:]
        var authorNote: AuthorNote?
        var authorNoteComments: [DpComment] = []
    }

    /// 开章时同步读盘上缓存拼排版快照（1.9.96，第 4 条的落地点）：
    /// 段评标记/卡片走 DP 缓存，热评走讨论缓存（指纹对不上就按空算，
    /// 不拿旧章的 Top-3 冒充），卡片原图只取已清洗的在盘图（没到的
    /// 不等——卡片位图缺了本章就不进流，下次开章再拼）。
    /// 本地文件书没有段评/热评缓存，快照恒为空。
    private func takeLayoutExtrasSnapshot(chapter: Int) -> LayoutExtrasSnapshot {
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
                failedParagraphs: cached.failedParagraphs
            )
        }
        if interactionAuthor, let authorResult = authorNoteByChapter[chapter] {
            snapshot.authorNote = authorResult.authorNote
            snapshot.authorNoteComments = authorResult.authorNoteComments?.comments ?? []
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
    private func liveLayoutExtrasSnapshot(chapter: Int) -> LayoutExtrasSnapshot {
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
            let authorResult = chapterInteractionChapter == chapter
                ? chapterInteractionResult : authorNoteByChapter[chapter]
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
                : discussionsFailedParagraphs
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

    /// 1.9.135：评论到达后约 0.3 秒把 live 态合并回排版快照（防抖合并，
    /// markers/热评/卡片图分批到达只触发一次重排）。滚动模式不用（live 态
    /// 已直接展示）。换章/翻走后任务取消或守卫拦住，不写别的章。
    /// 交付口径：默认先上屏，评论组齐了只重排一次——首次到达起
    /// 3 秒上限计时（后续到达不重置），四组全结束（热评定稿/失败
    /// 且卡图到齐）提前一次写回；超时先到也一次写回。写回后清
    /// 计时，后续退避补拉是新一轮，再合并一次，不连环重排。
    private func scheduleLayoutExtrasSnapshotRefresh(chapter: Int) {
        guard turnMode != "scroll" else { return }
        // 整包冻结只冻排版不冻数据：已真齐才冻结快照不重排；
        // 未齐（缺段/markers 未知）解冻，补拉数据合并上屏。
        if wholeDeliveredChapter == chapter {
            guard chapter == index, currentChapterHotIncomplete() else { return }
            wholeDeliveredChapter = -1
        }
        let hotSettled = !needsDiscussions
            || discussionsCompleteChapter == chapter
            || discussionsFetchFailedChapter == chapter
            || (discussionsLoadedChapter == chapter
                && markersKnown(chapter: chapter, markers: currentHotMarkers)
                && currentHotMarkers.isEmpty)
        let cardsSettled = !interactionMarkers
            || dpCards.allSatisfy { dpCardImages[$0.src] != nil }
        if hotSettled && cardsSettled {
            layoutExtrasSnapshotRefreshTask?.cancel()
            layoutExtrasSnapshotRefreshTask = nil
            layoutExtrasSnapshotRefreshChapter = -1
            refreshLayoutExtrasSnapshotIfChanged(chapter: chapter)
            return
        }
        if layoutExtrasSnapshotRefreshTask != nil,
           layoutExtrasSnapshotRefreshChapter == chapter {
            return // 已在等齐/等超时，不重置上限
        }
        layoutExtrasSnapshotRefreshTask?.cancel()
        layoutExtrasSnapshotRefreshChapter = chapter
        layoutExtrasSnapshotRefreshTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            layoutExtrasSnapshotRefreshTask = nil
            layoutExtrasSnapshotRefreshChapter = -1
            refreshLayoutExtrasSnapshotIfChanged(chapter: chapter)
        }
    }

    /// 快照写回唯一入口：live 态拼出的快照指纹与当前快照一致就不碰；
    /// 变了才一次写回，并 bump curlReflowRevision 让分页器按当前页首
    /// 锚点重定位（.task 重跑 resetCurlAnchorForReflow + syncCurlPage），
    /// 正在读的那页不动、不顶走。
    private func refreshLayoutExtrasSnapshotIfChanged(chapter: Int) {
        guard turnMode != "scroll", localFileBook == nil,
              chapter == index, loadedIndex == chapter else { return }
        let next = liveLayoutExtrasSnapshot(chapter: chapter)
        guard snapshotFingerprint(of: next) != layoutExtrasSnapshotFingerprint else { return }
        layoutExtrasSnapshot = next
        curlLayoutPrepareBox.attemptedKey = nil
        curlReflowRevision += 1
        // 快照变了后台重排，期间旧 layout 占位，不在 body 现排。
        scheduleCurlLayoutPrepare()
    }

    // 1.9.143 A：buildChapterExtras/refreshChapterExtrasSilently 已删——进章只走
    // refreshParagraphComments 一条回填路，消除双路竞态互盖。

    /// 后台静默刷新正文：盘上正文种子过期（chapterTTL 7 天，
    /// chapterFreshness 统一判定）才拉一次，只写盘、不碰正在
    /// 读的正文，下次打开用新文；拉不到或密钥占位保留旧缓存。
    private func refreshChapterTextSilentlyIfStale(chapter: Int, provider: any ReaderDataProvider, bookUrl: String) {
        guard localFileBook == nil else { return }
        let freshness = ReaderCache.chapterFreshness(
            bookUrl: bookUrl, index: chapter, convert: convertMode)
        guard freshness.isUsableAsSeed, freshness.needsRefresh else { return }
        let generation = loadGeneration
        let convert = convertMode
        Task {
            guard case .success(let text) = await fetchContentWithTimeout(index: chapter, convert: convert.isEmpty ? nil : convert, provider: provider),
                  !ReaderKeyPrompt.isPrompt(text) else { return }
            guard generation == loadGeneration, book.bookUrl == bookUrl, index == chapter else { return }
            let title = chapters.indices.contains(chapter) ? chapters[chapter].title : ""
            ReaderCache.saveChapterAuthoritative(
                bookUrl: bookUrl, index: chapter, title: title,
                text: text, convert: convert)
        }
    }

    /// 段评标记/卡片：非空缓存是种子先用、后台复核并集，不直接
    /// return 定稿；无种子走网络（消费 loadChapter 并行预取）。
    /// 空结果三态：单次空不 settled，间隔确认两次才真空；
    /// 失败/超时/401 不 settled，当前章统一 scheduleHotRetry。
    /// skipEmptyRetry（预加载）：空不原地等 1.2 秒，记一次确认
    /// 后返回，下一路补拉再确认，不拖住预加载队列。
    private func fetchDPData(chapter: Int, provider: any ReaderDataProvider, bookUrl: String, skipEmptyRetry: Bool = false, priority: CommentFetchPriority = .current) async -> (markers: [DpMarker], cards: [DpCard]) {
        guard needsMarkers else { return ([], []) }
        let identity = provider.commentCacheIdentity
        let cached = await ReaderCache.loadDPAsync(bookUrl: bookUrl, index: chapter, identity: identity)
        if let cached, cached.isUsableAsSeed {
            let seedMarkers = DpMarker.normalized(cached.markers)
            let seedCards = provider.kind == .server ? DpCard.normalized(cached.cards) : []
            // 过期/不完整种子也同帧返回上屏，不前台等网络；
            // 后台权威刷新（saveDPAuthoritative 先、热评后）。
            revalidateMarkersInBackground(
                chapter: chapter, provider: provider, bookUrl: bookUrl,
                seedMarkers: seedMarkers, seedCards: seedCards, priority: priority)
            if !cached.isFresh(), chapter == index {
                scheduleHotRetry(chapter: chapter, markers: seedMarkers,
                                 forceMarkers: seedMarkers.isEmpty)
            }
            return (seedMarkers, seedCards)
        }
        var result: DpCommentsResult?
        if let task = dpFetchTask, dpFetchChapter == chapter {
            do {
                result = (try await TrueRace.deadline(seconds: 5) {
                    try await task.value
                }) ?? nil
            } catch { result = nil }
            dpFetchTask = nil
            dpFetchChapter = -1
        }
        if result == nil {
            result = await fetchParagraphCommentsDirect(index: chapter, provider: provider, priority: priority)
        }
        guard let result else {
            // 失败/超时/401：未知，不 settled；有种子用种子，
            // 当前章排统一重试。
            if chapter == index {
                scheduleHotRetry(chapter: chapter, markers: cached?.markers ?? [],
                                 forceMarkers: true)
            }
            if let cached {
                return (DpMarker.normalized(cached.markers),
                        provider.kind == .server ? DpCard.normalized(cached.cards) : [])
            }
            return ([], [])
        }
        noteMarkersResult(chapter: chapter, markers: result.markers)
        let markers = DpMarker.normalized((cached?.markers ?? []) + result.markers)
        let cards = provider.kind == .server
            ? DpCard.normalized((cached?.cards ?? []) + result.cards) : []
        if !markers.isEmpty || !cards.isEmpty {
            if result.cacheSavedAt == nil {
                // 整章直拉成功：权威写（先于热评权威写），
                // 只写本次结果、删除/变少如实反映，不并种子。
                ReaderCache.saveDPAuthoritative(
                    bookUrl: bookUrl, index: chapter,
                    markers: DpMarker.normalized(result.markers),
                    cards: provider.kind == .server
                        ? DpCard.normalized(result.cards) : [],
                    identity: identity)
            }
            return (markers, cards)
        }
        // 空成功：已有非空种子不覆盖（上面并集已保种子，此处
        // markers 空说明种子也空）。
        if skipEmptyRetry || Task.isCancelled {
            if chapter == index, !markersSettledChapters.contains(chapter) {
                scheduleHotRetry(chapter: chapter, markers: [])
            }
            return ([], [])
        }
        // 第二次确认：间隔 1.2 秒再拉，仍空成功才真空 settled；
        // 第二次失败不 settled、排统一重试。
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard !Task.isCancelled else { return ([], []) }
        guard let retry = await fetchParagraphCommentsDirect(index: chapter, provider: provider, priority: priority) else {
            if chapter == index {
                scheduleHotRetry(chapter: chapter, markers: [], forceMarkers: true)
            }
            return ([], [])
        }
        noteMarkersResult(chapter: chapter, markers: retry.markers)
        let retryMarkers = DpMarker.normalized(retry.markers)
        let retryCards = provider.kind == .server ? DpCard.normalized(retry.cards) : []
        if !retryMarkers.isEmpty || !retryCards.isEmpty {
            if retry.cacheSavedAt == nil {
                ReaderCache.saveDPAuthoritative(
                    bookUrl: bookUrl, index: chapter,
                    markers: retryMarkers, cards: retryCards,
                    identity: identity)
            }
            return (retryMarkers, retryCards)
        }
        if chapter == index, !markersSettledChapters.contains(chapter) {
            scheduleHotRetry(chapter: chapter, markers: [])
        }
        return ([], [])
    }

    /// 每段热评：新鲜缓存直接用，否则批量拉（后端模式一次请求整章，
    /// 老后端/本地书源回退逐段拉）；失败段只记失败，不拖垮整章。
    /// priority（1.9.113）：预加载传 .preload，不与当前章抢请求。
    private func fetchHotData(markers rawMarkers: [DpMarker], chapter: Int, provider: any ReaderDataProvider, bookUrl: String, priority: CommentFetchPriority = .current) async -> (discussions: [ParagraphDiscussion], complete: Bool, failedParagraphs: [Int]) {
        let markers = DpMarker.normalized(rawMarkers)
        guard supportsChapterDiscussions(provider) else { return ([], true, []) }
        // markers 空：真空 settled 才 complete，没拉到的未知空不算齐。
        guard !markers.isEmpty else {
            let known = markersKnown(chapter: chapter, markers: markers)
            if !known, chapter == index {
                scheduleHotRetry(chapter: chapter, markers: [])
            }
            return ([], known, [])
        }
        let identity = provider.commentCacheIdentity
        let fingerprint = ReaderCache.markerFingerprint(markers)
        let cached = await ReaderCache.loadDiscussionsAsync(bookUrl: bookUrl, index: chapter, identity: identity)
        // 过期/部分种子也同帧返回上屏，不前台等网络补后段；
        // 后台整章权威刷新补齐（saveDiscussionsAuthoritative，
        // 在段评权威写之后），未齐当前章排统一重试。
        if let cached, cached.isUsableAsSeed, needsDiscussions {
            let seedComplete = cached.complete
                && hotCoverageComplete(
                    markers: markers, discussions: cached.discussions)
            revalidateDiscussionsInBackground(
                chapter: chapter, markers: markers, provider: provider,
                bookUrl: bookUrl, seed: cached.discussions, priority: priority)
            if (!seedComplete || !cached.isFresh()), chapter == index {
                scheduleHotRetry(chapter: chapter, markers: markers)
            }
            return (cached.discussions, seedComplete, cached.failedParagraphs)
        }
        // 神评/本章说都关不拉：只回缓存种子，不发网络。
        guard needsDiscussions else {
            if let cached, !cached.discussions.isEmpty {
                return (cached.discussions,
                        cached.complete && hotCoverageComplete(
                            markers: markers, discussions: cached.discussions),
                        cached.failedParagraphs)
            }
            return ([], true, [])
        }
        let cacheValid = !(cached?.discussions.isEmpty ?? true)
        let retryParagraphs = cacheValid ? (cached?.failedParagraphs ?? []) : []
        // 1.9.171 差集 = 失败段 ∪ 从未拉到的段（后段不漏）。
        let cachedParagraphs = Set((cached?.discussions ?? []).map { $0.marker.paragraph })
        let targets = markers.filter {
            retryParagraphs.contains($0.paragraph)
                || !cachedParagraphs.contains($0.paragraph)
        }
        if targets.isEmpty, let cached, !cached.discussions.isEmpty {
            // complete 认实际覆盖，不只认缓存旧标记；未齐排重试。
            let complete = hotCoverageComplete(markers: markers,
                                               discussions: cached.discussions)
            if !complete, chapter == index {
                scheduleHotRetry(chapter: chapter, markers: markers)
            }
            return (cached.discussions, complete, cached.failedParagraphs)
        }
        let result = await fetchHotFirstsBatch(markers: targets, chapter: chapter, provider: provider, priority: priority)
        // 1.9.143 A：合并只增不减——指纹变了（有人新发段评）也不整章作废，
        // 旧讨论按段保留、新结果同段优先；空结果永不覆盖非空缓存。
        let freshParagraphs = Set(result.discussions.map { $0.marker.paragraph })
        let kept = (cached?.discussions ?? []).filter {
            !freshParagraphs.contains($0.marker.paragraph)
        }
        let merged = ParagraphDiscussion.normalized(kept + result.discussions)
        if merged.isEmpty, let cached, !cached.discussions.isEmpty {
            if chapter == index {
                scheduleHotRetry(chapter: chapter, markers: markers)
            }
            return (cached.discussions, false, markers.map(\.paragraph))
        }
        // 1.9.171：空/部分永不 complete；缺段全记失败段待重试。
        let covered = Set(merged.map { $0.marker.paragraph })
        let missing = markers.map(\.paragraph).filter { !covered.contains($0) }
        let failedAll = Array(Set(result.failedParagraphs + missing)).sorted()
        let complete = missing.isEmpty && !merged.isEmpty
        Diagnostics.shared.record("HOT",
            "第\(chapter + 1)章热评 \(merged.count)/\(markers.count) 完整=\(complete)")
        // 顺序门 + 权威写：段评先落盘；complete 且无失败段
        // 才整份替换，部分结果缓存层自动降级种子合并。
        await waitForMarkersAuthoritativeWrite(
            bookUrl: bookUrl, chapter: chapter, identity: identity)
        ReaderCache.saveDiscussionsAuthoritative(
            bookUrl: bookUrl, index: chapter, discussions: merged,
            identity: identity, markerFingerprint: fingerprint,
            complete: complete, failedParagraphs: failedAll
        )
        // 预取/预加载拉的是当前章且未齐：共用快速重试排程补差集。
        if !complete, chapter == index {
            scheduleHotRetry(chapter: chapter, markers: markers)
        }
        return (merged, complete, failedAll)
    }

    /// 批量优先：后端模式一次请求带回整章各段热评首条；批量接口不存在
    /// （老后端）或本地书源时回退到逐段拉取。段号 -1（标题段）批量
    /// 接口不收，单独走逐段拉。
    private func fetchHotFirstsBatch(markers rawMarkers: [DpMarker], chapter: Int, provider: any ReaderDataProvider, priority: CommentFetchPriority = .current, onBatch: (@MainActor ([ParagraphDiscussion], [Int]) -> Void)? = nil) async -> HotFirstsResult {
        let markers = DpMarker.normalized(rawMarkers)
        // 1.9.167 阶段0：恢复后端整章批量为第一路（删逐段直拉短路，
        // 批量代码不再是死代码）。本地书源 provider 批量抛 unsupported，
        // 自动落到下方逐段回退；逐段回退经 onBatch 流式交付。
        let batchable = markers.filter { $0.paragraph >= 0 }
        let others = markers.filter { $0.paragraph < 0 }
        var collected: [ParagraphDiscussion] = []
        var failed: [Int] = []
        // 1.9.168 标题段（-1）与整章批量并行，不再批量跑完才串行尾巴。
        let othersTask = Task {
            await fetchHotFirsts(
                markers: others, chapter: chapter, provider: provider, limit: 1,
                stopWhenChapterChanges: false, priority: priority, onBatch: onBatch)
        }
        // 标题段尾巴任务随本函数收尾取消，不留孤儿请求抢名额；
        // 正常路径已 await 其结果，defer cancel 是空操作。
        defer { othersTask.cancel() }
        if !batchable.isEmpty {
            do {
                // 1.9.95：在途合并——预加载 lane 与当前章 lane 可能同时拉
                // 同一章的批量热评，只发一次请求（见 dedupedCommentRequest）。
                let paragraphKey = batchable.map(\.paragraph).sorted().map(String.init).joined(separator: ",")
                let batch = try await dedupedCommentRequest(
                    key: "hot#\(provider.book.bookUrl)#\(chapter)#\(paragraphKey)#\(provider.commentCacheIdentity)"
                ) {
                    try await provider.chapterHotComments(
                        index: chapter, paragraphs: batchable.map(\.paragraph),
                        limit: 1, priority: priority
                    )
                }
                collected.append(contentsOf: batch.discussions)
                failed.append(contentsOf: batch.failedParagraphs)
                onBatch?(ParagraphDiscussion.normalized(collected), Array(Set(failed)).sorted())
                // 1.9.171：批量只回部分段时，缺段立刻逐段并行兜底，
                // 不等退避、不停在前面几页。
                let batchCovered = Set(collected.map { $0.marker.paragraph })
                let batchMissing = batchable.filter { !batchCovered.contains($0.paragraph) }
                if !batchMissing.isEmpty, !Task.isCancelled {
                    let fill = await fetchHotFirsts(
                        markers: batchMissing, chapter: chapter, provider: provider, limit: 1,
                        stopWhenChapterChanges: false, priority: priority, onBatch: onBatch)
                    collected.append(contentsOf: fill.discussions)
                    let fillCovered = Set(collected.map { $0.marker.paragraph })
                    failed = failed.filter { !fillCovered.contains($0) }
                    failed.append(contentsOf: fill.failedParagraphs.filter {
                        !fillCovered.contains($0)
                    })
                }
            } catch {
                // 1.9.89：取消（组装超时/换章）时绝不再回退逐段拉——逐段是
                // 分钟级，取消的本意就是立刻收尾。未完成段记失败，交给后台回填。
                if Task.isCancelled {
                    failed.append(contentsOf: batchable.map(\.paragraph))
                    let rest = await othersTask.value
                    failed.append(contentsOf: rest.failedParagraphs)
                    collected.append(contentsOf: rest.discussions)
                    return HotFirstsResult(
                        discussions: ParagraphDiscussion.normalized(collected),
                        failedParagraphs: Array(Set(failed)).sorted()
                    )
                }
                let fallback = await fetchHotFirsts(
                    markers: batchable, chapter: chapter, provider: provider, limit: 1,
                    stopWhenChapterChanges: false, priority: priority, onBatch: onBatch
                )
                collected.append(contentsOf: fallback.discussions)
                failed.append(contentsOf: fallback.failedParagraphs)
            }
        }
        if !others.isEmpty {
            let rest = await othersTask.value
            collected.append(contentsOf: rest.discussions)
            failed.append(contentsOf: rest.failedParagraphs)
            onBatch?(ParagraphDiscussion.normalized(collected),
                     Array(Set(failed)).sorted())
        }
        return HotFirstsResult(
            discussions: ParagraphDiscussion.normalized(collected),
            failedParagraphs: Array(Set(failed)).sorted()
        )
    }

    /// 卡片图：先取已清洗的缓存图，缺的并行下载。图到齐才开读，
    /// 否则图卡段会先无卡、后有卡，分页再跳一次。
    private func fetchCardImages(cards: [DpCard], provider: any ReaderDataProvider) async -> (images: [String: UIImage], failed: Set<String>) {
        let normalized = DpCard.normalized(cards)
        guard !normalized.isEmpty else { return ([:], []) }
        let stored = await fetchCardImagesFromStoreOnly(cards: normalized, provider: provider)
        var images = stored.images
        var failed = stored.failed
        let pending = normalized.filter { images[$0.src] == nil }
        guard !pending.isEmpty else { return (images, failed) }
        let results = await withTaskGroup(of: (DpCard, UIImage?).self) { group in
            for card in pending {
                group.addTask { (card, await self.loadDpCardImage(card)) }
            }
            var collected: [(DpCard, UIImage?)] = []
            for await item in group { collected.append(item) }
            return collected
        }
        for (card, image) in results {
            let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
            if let image {
                images[card.src] = image
                failed.remove(namespace)
            } else {
                failed.insert(namespace)
            }
        }
        return (images, failed)
    }

    /// 只读已清洗的缓存图（不下载）：超时兜底和预热共用。
    private func fetchCardImagesFromStoreOnly(cards: [DpCard], provider: any ReaderDataProvider) async -> (images: [String: UIImage], failed: Set<String>) {
        let normalized = DpCard.normalized(cards)
        var images: [String: UIImage] = [:]
        let failed: Set<String> = []
        let reference = UIColor(palette.hotCardFill)
        for card in normalized {
            let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
            if let cached = DpCardImageStore.shared.cleanedImage(
                namespace: namespace, reference: reference,
                accent: UIColor(palette.accent)
            ) {
                images[card.src] = cached
            }
        }
        return (images, failed)
    }

    /// 当前章 Top-3/热评拉取：缓存身份与 marker 指纹校验、部分失败只重试
    /// 失败段、任务取消与代次守卫，旧任务不覆盖新章、不清新标记。
    /// 1.9.133 13b：回翻落章末后评论后到，若用户仍停在章末（自落章末起
    /// 未再滚动），补滚到本章说锚点；只补一次（endArrivalAt 随即清掉）。
    /// 门控：落章末后的程序化复位滚动会刷 lastScrollAt，容忍 1 秒内的
    /// 这一次；之后用户再滚，lastScrollAt 就会晚于它，补滚不再触发。
    private func scrollToChapterEndIfArrived() {
        guard turnMode == "scroll", let arrivedAt = endArrivalAt,
              !discussions.isEmpty, !paragraphs.isEmpty else { return }
        endArrivalAt = nil
        guard lastScrollAt <= arrivedAt.addingTimeInterval(1) else { return }
        restoreTarget = paragraphs.count // 哨兵：onChange 见 >= count 即 scrollTo("chapter-end")
    }

    /// markers 结果三态登记：非空清真空计数；空成功间隔 1 秒
    /// 以上两次才记 settled 真空（并行同请求多路消费只算一次）；
    /// 失败/超时/401 调用方不调这里，永不 settled。
    private func noteMarkersResult(chapter: Int, markers: [DpMarker]) {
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
        if streak >= 2 {
            markersSettledChapters.insert(chapter)
        }
    }

    /// 整包/整组齐判定统一口径：气泡/神评/本章说任一组开，
    /// markers 未知空不算齐；神评/本章说任一组开，discussions
    /// 须 complete 且覆盖全部 markers 段；真空 settled 算齐，
    /// 不要求段评/热评非空。关掉的组不算未齐。
    private func discussionsGroupComplete(
        chapter: Int, markers: [DpMarker],
        discussions: [ParagraphDiscussion], completeFlag: Bool
    ) -> Bool {
        // 完整性一处表达：委托 bundle 四组判定，关组恒齐、
        // markers 未知空不算齐、作者说空不占等待。
        ChapterCommentBundle(
            chapter: chapter, markers: markers,
            discussions: discussions,
            discussionsComplete: completeFlag
        ).completeness(
            bubbleOn: interactionMarkers, hotOn: interactionHot,
            chapterOn: interactionChapter, authorOn: interactionAuthor,
            markersSettled: markersSettledChapters.contains(chapter)
        ).all
    }

    /// 预取/复核/邻章材料完成时进当前章 live 态并上屏：
    /// 默认并集只增不减、空不覆盖非空；authoritative* 为真时
    /// 整份替换（后台权威刷新结果，删除/变少如实上屏）。
    /// 齐了定稿，未齐清定稿留差集补拉。
    private func mergeCommentMaterialIntoCurrent(
        chapter: Int, markers: [DpMarker], cards: [DpCard],
        discussions newDiscussions: [ParagraphDiscussion],
        discussionsComplete: Bool, failedParagraphs: [Int],
        authoritativeMarkers: Bool = false,
        authoritativeDiscussions: Bool = false
    ) {
        guard chapter == index else { return }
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
                || discussionsCompleteChapter == chapter) {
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
        revealNewCommentsAnimated()
        scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
        scrollToChapterEndIfArrived()
    }

    /// 热评权威写前等段评权威写落盘（顺序门）：段评复核在途
    /// 时最多等 25 秒，超时/取消照常写热评不死等。
    private func waitForMarkersAuthoritativeWrite(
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
    private func revalidateMarkersInBackground(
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
                  provider.commentCacheIdentity == identity else { return }
            guard let result else {
                markersRevalidatedKeys.remove(key)
                if chapter == index {
                    scheduleHotRetry(chapter: chapter, markers: seedMarkers,
                                     forceMarkers: true)
                }
                return
            }
            noteMarkersResult(chapter: chapter, markers: result.markers)
            let freshMarkers = DpMarker.normalized(result.markers)
            let freshCards = provider.kind == .server
                ? DpCard.normalized(result.cards) : seedCards
            // 权威口径：整章直拉成功且非空（或两次空确证真空）
            // 才整份替换；缓存回包/单次空不删种子。
            let authoritative = result.cacheSavedAt == nil
                && (!freshMarkers.isEmpty || !freshCards.isEmpty
                    || markersSettledChapters.contains(chapter))
            let mergedMarkers = authoritative ? freshMarkers
                : DpMarker.normalized(seedMarkers + result.markers)
            let mergedCards = authoritative ? freshCards
                : (provider.kind == .server
                    ? DpCard.normalized(seedCards + result.cards) : seedCards)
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
    private func revalidateDiscussionsInBackground(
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
                  provider.commentCacheIdentity == identity else { return }
            let resultCovered = Set(result.discussions.map { $0.marker.paragraph })
            let resultComplete = !result.discussions.isEmpty
                && result.failedParagraphs.isEmpty
                && markers.allSatisfy { resultCovered.contains($0.paragraph) }
            let merged = resultComplete
                ? ParagraphDiscussion.normalized(result.discussions)
                : ParagraphDiscussion.normalized(seed + result.discussions)
            let covered = Set(merged.map { $0.marker.paragraph })
            let missing = markers.map(\.paragraph).filter {
                !covered.contains($0)
            }
            let complete = resultComplete
                || (missing.isEmpty && !merged.isEmpty
                    && result.failedParagraphs.isEmpty)
            let failed = resultComplete ? []
                : Array(Set(result.failedParagraphs + missing)).sorted()
            // 顺序门：段评权威写先落盘，热评权威写后。
            await waitForMarkersAuthoritativeWrite(
                bookUrl: bookUrl, chapter: chapter, identity: identity)
            guard book.bookUrl == bookUrl,
                  provider.commentCacheIdentity == identity else { return }
            ReaderCache.saveDiscussionsAuthoritative(
                bookUrl: bookUrl, index: chapter, discussions: merged,
                identity: identity, markerFingerprint: fingerprint,
                complete: resultComplete, failedParagraphs: failed)
            if !resultComplete {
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
    private func markersKnown(chapter: Int, markers: [DpMarker]) -> Bool {
        !needsMarkers || !markers.isEmpty
            || markersSettledChapters.contains(chapter)
    }

    /// 热评是否覆盖全部 markers 段（空 markers 真空时真空成立，
    /// 调用方须先用 markersKnown 排除未知空）。
    private func hotCoverageComplete(markers: [DpMarker],
                                     discussions: [ParagraphDiscussion]) -> Bool {
        let covered = Set(discussions.map { $0.marker.paragraph })
        return markers.allSatisfy { covered.contains($0.paragraph) }
    }

    /// 当前章热评入参 markers（live 优先，快照 Top-3 兜底）。
    private var currentHotMarkers: [DpMarker] {
        DpMarker.normalized(!dpMarkers.isEmpty ? dpMarkers
                            : layoutExtrasSnapshot.top3Markers)
    }

    /// 当前章是否未齐：markers 未知、或有段缺热评、或未定稿。
    private func currentChapterHotIncomplete() -> Bool {
        guard localFileBook == nil, provider != nil else { return false }
        let markers = currentHotMarkers
        if markers.isEmpty {
            return needsMarkers && !markersSettledChapters.contains(index)
        }
        guard needsDiscussions else { return false }
        return discussionsCompleteChapter != index
            || !hotCoverageComplete(markers: markers, discussions: discussions)
    }

    /// 快速重试档位清零（成功/换章/重登/手动重试共用）。
    private func resetHotRetry() {
        discussionsRetryTask?.cancel()
        discussionsRetryTask = nil
        discussionsRetryDoneKey = ""
        discussionsRetryAttempt = 0
    }

    /// 段评/热评/本章说重试统一排程：所有未齐出口都走这里，
    /// 1/2/3 秒三档真跑三次，attempt 管辖，不再有早退不排重试
    /// 的门控；markers 未知空也排（forceMarkers 强制复核段评）。
    /// 三档用完停快速重试，留回前台/翻页低频兜底。
    private func scheduleHotRetry(chapter: Int, markers: [DpMarker],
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
    private func retriggerCurrentChapterHotDiff(resetRetry: Bool = false,
                                                forceMarkers: Bool = false) {
        if resetRetry { resetHotRetry() }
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
    private func maybeHotFallback(minInterval: TimeInterval) {
        guard discussionsRetryTask == nil,
              discussionsFetchingChapter != index,
              paragraphCommentsTask == nil,
              currentChapterHotIncomplete(),
              Date().timeIntervalSince(hotFallbackLastAt) >= minInterval
        else { return }
        hotFallbackLastAt = Date()
        retriggerCurrentChapterHotDiff()
    }

    private func fetchChapterComments(_ rawMarkers: [DpMarker], force: Bool = false) {
        // 神评/本章说都关不拉 discussions；定稿标记置齐，
        // Top-3 不停在加载中空态。只开本章说照常拉齐。
        guard needsDiscussions else {
            discussionsLoadedChapter = index
            discussionsCompleteChapter = index
            scrollToChapterEndIfArrived()
            return
        }
        guard let provider else {
            discussionsLoadedChapter = index
            scheduleHotRetry(chapter: index, markers: DpMarker.normalized(rawMarkers),
                             forceMarkers: true)
            return
        }
        let chapter = index
        let currentBook = book
        let identity = provider.commentCacheIdentity
        let markers = DpMarker.normalized(rawMarkers)
        let fingerprint = ReaderCache.markerFingerprint(markers)
        // 手动重试（点 Top-3/重试入口）快速档位清零重跑。
        if force { resetHotRetry() }
        guard supportsChapterDiscussions(provider) else {
            if discussionsLoadedChapter != chapter { discussions = [] }
            discussionsLoadedChapter = chapter
            discussionsCompleteChapter = chapter
            discussionsFailedParagraphs = []
            discussionsMarkerFingerprint = fingerprint
            scrollToChapterEndIfArrived()
            return
        }
        guard !markers.isEmpty else {
            if markersKnown(chapter: chapter, markers: markers) {
                // 真无段评（请求已完成且空）或 markers 组关：定稿，
                // 不无限等待。瞬时为空不清已有种子讨论。
                if discussionsLoadedChapter != chapter { discussions = [] }
                discussionsLoadedChapter = chapter
                discussionsCompleteChapter = chapter
                discussionsFailedParagraphs = []
                resetHotRetry()
            } else {
                // markers 没拉到是未知，不算齐、不定稿：回填段评，
                // markers 到达后由回填链路差集补拉热评。
                discussionsCompleteChapter = -1
                if paragraphCommentsTask == nil {
                    refreshParagraphComments()
                }
                scheduleHotRetry(chapter: chapter, markers: [])
            }
            discussionsMarkerFingerprint = fingerprint
            return
        }
        if !force, discussionsFetchingChapter == chapter,
           discussionsMarkerFingerprint == fingerprint {
            // 在途不重复发，但排统一重试兜底在途取消/失败。
            scheduleHotRetry(chapter: chapter, markers: markers)
            return
        }
        if !force, !discussions.isEmpty, discussionsFetchedChapter == chapter,
           discussionsMarkerFingerprint == fingerprint,
           discussionsCompleteChapter == chapter,
           hotCoverageComplete(markers: markers, discussions: discussions) {
            // 已齐种子后台复核并集，不直接定稿停拉。
            revalidateDiscussionsInBackground(
                chapter: chapter, markers: markers, provider: provider,
                bookUrl: currentBook.bookUrl, seed: discussions,
                priority: .current)
            scrollToChapterEndIfArrived()
            return
        }
        let isPartialRetry = discussionsFetchFailedChapter == chapter
            && discussionsMarkerFingerprint == fingerprint
            && !discussionsFailedParagraphs.isEmpty
        // 不再有一次性重试门控：失败后 1/2/3 秒三档由 attempt
        // 统一管辖真跑三次（scheduleHotRetry），这里不挡第 2、3 次。
        discussionsTask?.cancel()
        discussionsGeneration += 1
        let generation = discussionsGeneration
        discussionsFetchingChapter = chapter
        discussionsMarkerFingerprint = fingerprint
        let existing = discussions
        let failedBefore = isPartialRetry ? discussionsFailedParagraphs : []
        discussionsTask = Task {
            defer {
                if discussionsGeneration == generation {
                    discussionsFetchingChapter = -1
                    discussionsTask = nil
                }
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled
                    && discussionsGeneration == generation
                    && chapter == index
                    && currentBook.bookUrl == book.bookUrl
                    && provider.commentCacheIdentity == identity
            }
            var base = existing
            var retryParagraphs = failedBefore
            if !force, base.isEmpty || retryParagraphs.isEmpty,
               let cached = await ReaderCache.loadDiscussionsAsync(
                   bookUrl: currentBook.bookUrl, index: chapter, identity: identity
               ), !cached.discussions.isEmpty {
                guard isCurrent() else { return }
                if base.isEmpty {
                    base = cached.discussions
                    if discussions != base { discussions = base }
                    discussionsLoadedChapter = chapter
                    discussionsFailedParagraphs = cached.failedParagraphs
                    if cached.complete,
                       hotCoverageComplete(markers: markers,
                                           discussions: cached.discussions) {
                        discussionsCompleteChapter = chapter
                    }
                }
                if cached.isUsableAsSeed {
                    // 过期/部分种子已上屏，不前台等网络补差集；
                    // 后台整章权威刷新，未齐排统一重试再复核。
                    let seedComplete = cached.complete
                        && hotCoverageComplete(
                            markers: markers, discussions: cached.discussions)
                    revealNewCommentsAnimated()
                    if seedComplete {
                        discussionsFetchedChapter = chapter
                        if cached.isFresh() { resetHotRetry() }
                    }
                    revalidateDiscussionsInBackground(
                        chapter: chapter, markers: markers, provider: provider,
                        bookUrl: currentBook.bookUrl, seed: discussions,
                        priority: .current)
                    if !seedComplete || !cached.isFresh() {
                        scheduleHotRetry(chapter: chapter, markers: markers)
                    }
                    scrollToChapterEndIfArrived()
                    return
                }
                if retryParagraphs.isEmpty, !cached.failedParagraphs.isEmpty {
                    retryParagraphs = cached.failedParagraphs
                }
            }
            // 四组并行里热评组可能已在跑（loadChapter 同发）：先等它
            // 定稿落盘，避免当前章再发一份批量；它失败/为空再走下面补差集。
            if !force, hotPrefetchChapter == chapter, let hotTask = hotPrefetchTask {
                // 1.9.171 真 deadline：热评预取慢不挡补差集排程。
                _ = try? await TrueRace.deadline(seconds: 5) { await hotTask.value }
                guard isCurrent() else { return }
                if let cached = await ReaderCache.loadDiscussionsAsync(
                    bookUrl: currentBook.bookUrl, index: chapter, identity: identity
                ), cached.isUsableAsSeed {
                    // 种子同帧上屏，后台权威刷新；未齐排重试。
                    if discussions != cached.discussions { discussions = cached.discussions }
                    discussionsLoadedChapter = chapter
                    discussionsFailedParagraphs = cached.failedParagraphs
                    let seedComplete = cached.complete
                        && hotCoverageComplete(
                            markers: markers, discussions: cached.discussions)
                    if seedComplete {
                        discussionsCompleteChapter = chapter
                        discussionsFetchedChapter = chapter
                        if cached.isFresh() { resetHotRetry() }
                    }
                    revealNewCommentsAnimated()
                    scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
                    revalidateDiscussionsInBackground(
                        chapter: chapter, markers: markers, provider: provider,
                        bookUrl: currentBook.bookUrl, seed: discussions,
                        priority: .current)
                    if !seedComplete || !cached.isFresh() {
                        scheduleHotRetry(chapter: chapter, markers: markers)
                    }
                    scrollToChapterEndIfArrived()
                    return
                }
                if base.isEmpty,
                   let cached = await ReaderCache.loadDiscussionsAsync(
                       bookUrl: currentBook.bookUrl, index: chapter, identity: identity
                   ), !cached.discussions.isEmpty {
                    base = cached.discussions
                    if retryParagraphs.isEmpty { retryParagraphs = cached.failedParagraphs }
                }
            }
            guard isCurrent() else { return }
            // 只补差集：已有讨论的段不重拉（markers 后到新增段+失败段才拉）。
            let baseParagraphs = Set(base.map { $0.marker.paragraph })
            // 1.9.171 差集含从未拉到的后段，不只失败段。
            let targets: [DpMarker] = force && retryParagraphs.isEmpty
                ? markers
                : markers.filter {
                    retryParagraphs.contains($0.paragraph)
                        || !baseParagraphs.contains($0.paragraph)
                }
            if targets.isEmpty {
                discussionsLoadedChapter = chapter
                if discussionsFailedParagraphs.isEmpty,
                   hotCoverageComplete(markers: markers, discussions: base) {
                    discussionsCompleteChapter = chapter
                    discussionsFetchedChapter = chapter
                    resetHotRetry()
                } else {
                    discussionsCompleteChapter = -1
                    discussionsFetchFailedChapter = chapter
                    scheduleHotRetry(chapter: chapter, markers: markers)
                }
                revealNewCommentsAnimated()
                scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
                scrollToChapterEndIfArrived()
                return
            }
            // 阶段0流式交付：每批到就只增不减合并进 live 态并揭示，
            // 神评/本章说随到随现，不等最慢一段整组到齐。
            let result = await fetchHotFirstsBatch(
                markers: targets,
                chapter: chapter,
                provider: provider,
                priority: .current,
                onBatch: { batchDiscussions, _ in
                    guard isCurrent(), !batchDiscussions.isEmpty else { return }
                    let fresh = Set(batchDiscussions.map { $0.marker.paragraph })
                    let kept = base.filter { !fresh.contains($0.marker.paragraph) }
                    let mergedBatch = ParagraphDiscussion.normalized(kept + batchDiscussions)
                    if discussions != mergedBatch { discussions = mergedBatch }
                    discussionsLoadedChapter = chapter
                    revealNewCommentsAnimated()
                    scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
                }
            )
            guard isCurrent() else { return }
            // 合并只增不减：空/部分结果永不覆盖已有讨论；
            // force 且完整时以新结果为准（上游删评能反映）。
            let merged: [ParagraphDiscussion]
            if force, result.complete, retryParagraphs.isEmpty, targets.count == markers.count {
                merged = result.discussions
            } else {
                let freshParagraphs = Set(result.discussions.map { $0.marker.paragraph })
                let markerParagraphs = Set(markers.map(\.paragraph))
                let kept = base.filter {
                    markerParagraphs.contains($0.marker.paragraph)
                        && !freshParagraphs.contains($0.marker.paragraph)
                }
                merged = ParagraphDiscussion.normalized(kept + result.discussions)
            }
            if discussions != merged { discussions = merged }
            discussionsLoadedChapter = chapter
            // 1.9.171：缺段即不完整，空/部分不许定稿。
            let mergedCovered = Set(merged.map { $0.marker.paragraph })
            let mergedMissing = markers.map(\.paragraph).filter {
                !mergedCovered.contains($0)
            }
            let hotComplete = mergedMissing.isEmpty && !merged.isEmpty
            let hotFailed = Array(Set(result.failedParagraphs + mergedMissing)).sorted()
            discussionsFailedParagraphs = hotFailed
            if hotComplete {
                discussionsCompleteChapter = chapter
                discussionsFetchedChapter = chapter
                discussionsFetchFailedChapter = -1
                resetHotRetry()
            } else {
                discussionsCompleteChapter = -1
                discussionsFetchFailedChapter = chapter
            }
            revealNewCommentsAnimated()
            scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
            scrollToChapterEndIfArrived()
            // 顺序门 + 权威写：段评先落盘；complete 才整份
            // 替换，部分结果缓存层自动降级种子合并。
            await waitForMarkersAuthoritativeWrite(
                bookUrl: currentBook.bookUrl, chapter: chapter,
                identity: identity)
            guard isCurrent() else { return }
            ReaderCache.saveDiscussionsAuthoritative(
                bookUrl: currentBook.bookUrl, index: chapter, discussions: merged,
                identity: identity, markerFingerprint: fingerprint,
                complete: hotComplete, failedParagraphs: hotFailed
            )
            // 未齐走统一快速重试排程（1/2/3 秒三档真跑三次，
            // 只补差集）；三档用完留回前台/翻页低频兜底。
            if !hotComplete {
                scheduleHotRetry(chapter: chapter, markers: markers)
            }
        }
    }

    /// 向下滚动累积到一定距离就收起控制条，往上滑再出现；点屏幕中间也能手动切换。
    private func handleScroll(_ y: CGFloat) {
        defer { lastScrollY = y }
        lastScrollAt = Date()
        // 滚过标题占位高度（与流内占位、分页预留共用 bigTitleReserve）就算标题滚出：
        // 浮层大标题隐藏，切回同位置的小章节名 HUD。默认字号下约 40pt。
        if Date() < titleSwitchSuppressUntil {
            // 问题 2-5：恢复/旋转复位期间暂缓切换，只记最新位置，落稳后结算一次。
            titleSettlePendingY = y
        } else {
            applyTitleScrollHysteresis(y: y)
        }
        guard lastScrollY != 0 else { return }
        let delta = y - lastScrollY
        if delta < -6 {
            scrollDownAccum += -delta
            scrollUpAccum = 0
            if scrollDownAccum > 56, showChrome {
                scrollDownAccum = 0
                DispatchQueue.main.async {
                    withAnimation(.easeInOut(duration: 0.2)) { showChrome = false }
                }
            }
        } else if delta > 6 {
            scrollUpAccum += delta
            scrollDownAccum = 0
            if scrollUpAccum > 26, !showChrome {
                scrollUpAccum = 0
                DispatchQueue.main.async {
                    withAnimation(.easeInOut(duration: 0.2)) { showChrome = true }
                }
            }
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
    /// 在途共享请求登记：任务 + 等待者引用计数。等待者取消只摘
    /// 自己，最后一个等待者取消才 cancel 共享任务（抢占口径）；
    /// 还有别的 lane 在等时请求保活，不误杀当前章。
    private final class InflightCommentRequest {
        var task: Task<Any, Error>!
        var waiters = 0
    }
    private static var inflightCommentRequests: [String: InflightCommentRequest] = [:]

    /// 在途合并：key 已有在途任务时等它，不重复发请求；没有时建一个。
    /// 只接非 Optional 的结果类型（段评/批量热评/单段面板三者都是），
    /// 避免 Any 与 Optional 互转的歧义。整个 ReaderView 在
    /// @MainActor 上串行，登记表的查、建、计数、清都是原子的；
    /// 等待者取消经 OnceContinuationBox 立刻收尾并递减计数。
    private func dedupedCommentRequest<T>(key: String, work: @escaping () async throws -> T) async throws -> T {
        let entry: InflightCommentRequest
        if let existing = Self.inflightCommentRequests[key] {
            entry = existing
        } else {
            let created = InflightCommentRequest()
            created.task = Task<Any, Error> {
                defer {
                    if Self.inflightCommentRequests[key] === created {
                        Self.inflightCommentRequests[key] = nil
                    }
                }
                return try await work() as Any
            }
            Self.inflightCommentRequests[key] = created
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
               Self.inflightCommentRequests[key] === entry {
                Self.inflightCommentRequests[key] = nil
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
                if Self.inflightCommentRequests[key] === entry {
                    Self.inflightCommentRequests[key] = nil
                }
            }
            throw error
        }
    }

    /// 四组并行之热评组+本章说/作者说预留组：loadChapter 开头与
    /// 正文、段评数同发。热评入参先用盘上 markers；没有则等段评数
    /// 组到达后立刻批量（markers 后到只补差集由 fetchChapterComments
    /// 负责）。单项失败留空，绝不阻塞正文（严格开关除外，见
    /// waitForChapterInteractionGroups 的 3 秒上限）。
    private func startChapterInteractionPrefetch(for chapter: Int) {
        hotPrefetchTask?.cancel()
        chapterInteractionTask?.cancel()
        hotPrefetchChapter = chapter
        chapterInteractionChapter = chapter
        chapterInteractionResult = .empty
        guard let provider, localFileBook == nil else {
            hotPrefetchTask = nil
            chapterInteractionTask = nil
            return
        }
        let bookUrl = book.bookUrl
        let identity = provider.commentCacheIdentity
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
                guard !Task.isCancelled, chapterInteractionChapter == chapter,
                      book.bookUrl == bookUrl,
                      provider.commentCacheIdentity == identity else { return }
                chapterInteractionResult = result
                authorNoteByChapter[chapter] = result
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
                // 1.9.171：热评组不等段评组跑满，真 deadline 3 秒，
                // 超时靠交付后回填补差集，不串行拖住整章。
                if let result = (try? await TrueRace.deadline(seconds: 3) {
                    try await dpTask.value
                }) ?? nil {
                    noteMarkersResult(chapter: chapter, markers: result.markers)
                    markers = DpMarker.normalized(result.markers)
                }
            }
            if markers.isEmpty,
               let cached = await ReaderCache.loadDPAsync(
                   bookUrl: bookUrl, index: chapter, identity: identity) {
                markers = DpMarker.normalized(cached.markers)
            }
            if markers.isEmpty, needsMarkers {
                // 本地书源 markers 来自正文 raw 解析、后端无缓存时
                // 来自段评数组：与段评组同 key 在途合并，只发一次。
                if let result = (try? await TrueRace.deadline(seconds: 3) {
                    try await dedupedCommentRequest(
                        key: "dp#\(bookUrl)#\(chapter)#\(identity)"
                    ) { try await provider.paragraphComments(index: chapter, priority: .current) }
                }) ?? nil {
                    noteMarkersResult(chapter: chapter, markers: result.markers)
                    markers = DpMarker.normalized(result.markers)
                }
            }
            guard !Task.isCancelled, book.bookUrl == bookUrl,
                  provider.commentCacheIdentity == identity else { return }
            if markers.isEmpty {
                // markers 未知空/真空未确认：当前章排统一重试补拉，
                // 不定稿、不停在无气泡无本章说。
                if chapter == index, !markersSettledChapters.contains(chapter) {
                    scheduleHotRetry(chapter: chapter, markers: [])
                }
                return
            }
            _ = await fetchHotData(
                markers: markers, chapter: chapter,
                provider: provider, bookUrl: bookUrl, priority: .current
            )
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

    /// 严格交付等待（只冷章调用）：等段评/神评/本章说组结束，
    /// 只等开章绝对上限的剩余时间；单项失败已在各组内留空，
    /// 这里不抛错、不无限等。作者说空组不占等待。
    /// 返回 true = 上限内组任务结束；false = 上限超时正文先上。
    private func waitForChapterInteractionGroups(chapter: Int, generation: Int, deadline: Date) async -> Bool {
        let dpTask = needsMarkers && dpFetchChapter == chapter ? dpFetchTask : nil
        let hotTask = needsDiscussions && hotPrefetchChapter == chapter ? hotPrefetchTask : nil
        guard dpTask != nil || hotTask != nil else { return true }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        let started = Date()
        let settled = (try? await TrueRace.deadline(seconds: remaining) {
            if let dpTask { _ = try? await dpTask.value }
            if let hotTask { await hotTask.value }
            return true
        }) != nil
        Diagnostics.shared.record("LOAD",
            "第\(chapter + 1)章互动组等待 \(Int(Date().timeIntervalSince(started) * 1000))ms settled=\(settled)")
        _ = generation
        return settled
    }

    private func startDpPrefetch(for chapter: Int) {
        dpFetchTask?.cancel()
        dpFetchChapter = -1
        // 气泡/神评/本章说任一组开都要 markers。
        guard needsMarkers, let provider, provider.hasNativeComments else { return }
        let bookUrl = book.bookUrl
        let identity = provider.commentCacheIdentity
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
                    seedCards: provider.kind == .server
                        ? DpCard.normalized(cached.cards) : [],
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
            guard let result, chapter == index, book.bookUrl == bookUrl,
                  provider.commentCacheIdentity == identity else {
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
                if !markersSettledChapters.contains(chapter) {
                    scheduleHotRetry(chapter: chapter, markers: [])
                }
                return
            }
            if result.cacheSavedAt == nil {
                ReaderCache.saveDPAuthoritative(
                    bookUrl: bookUrl, index: chapter,
                    markers: DpMarker.normalized(result.markers),
                    cards: provider.kind == .server
                        ? DpCard.normalized(result.cards) : [],
                    identity: identity)
            }
            mergeCommentMaterialIntoCurrent(
                chapter: chapter, markers: result.markers,
                cards: provider.kind == .server ? result.cards : [],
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
    private func fetchParagraphCommentsDirect(index: Int, provider: any ReaderDataProvider, priority: CommentFetchPriority = .current) async -> DpCommentsResult? {
        let key = "dp#\(provider.book.bookUrl)#\(index)#\(provider.commentCacheIdentity)"
        return try? await dedupedCommentRequest(key: key) {
            try await provider.paragraphComments(index: index, priority: priority)
        }
    }

    /// 正文拉取竞速：当前章传开章总上限剩余秒数，预加载/静默
    /// 刷新默认 8 秒。超时返回 nil，失败把错误带回调用方兜底。
    private func fetchContentWithTimeout(index: Int, convert: String?, provider: any ReaderDataProvider, priority: CommentFetchPriority = .current, seconds: Double = 8) async -> Result<String, Error>? {
        do {
            return try await TrueRace.deadline(seconds: max(0.05, seconds)) {
                try await provider.content(index: index, convert: convert, priority: priority)
            }.map { .success($0) }
        } catch {
            return .failure(error)
        }
    }
    private func refreshParagraphComments(forceRefresh: Bool = false) {
        // 气泡/神评/本章说任一组开都要 markers；全关不回填。
        guard needsMarkers else { return }
        guard let provider else {
            discussionsLoadedChapter = index
            scheduleHotRetry(chapter: index, markers: currentHotMarkers,
                             forceMarkers: true)
            return
        }
        let currentBook = book
        let chapter = index
        let identity = provider.commentCacheIdentity
        paragraphCommentsTask?.cancel()
        paragraphCommentsGeneration += 1
        let generation = paragraphCommentsGeneration
        dpRefreshTask?.cancel()
        paragraphCommentsTask = Task {
            defer {
                if paragraphCommentsGeneration == generation {
                    paragraphCommentsTask = nil
                }
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled
                    && paragraphCommentsGeneration == generation
                    && chapter == index
                    && currentBook.bookUrl == book.bookUrl
                    && provider.commentCacheIdentity == identity
            }
            let cached = await ReaderCache.loadDPAsync(
                bookUrl: currentBook.bookUrl, index: chapter, identity: identity
            )
            guard isCurrent() else { return }
            var seedMarkers: [DpMarker] = []
            var seedCards: [DpCard] = []
            if let cached {
                seedMarkers = DpMarker.normalized(cached.markers)
                seedCards = provider.kind == .server
                    ? DpCard.normalized(cached.cards) : []
                // 种子与 live 并集上屏，空永不覆盖非空。
                mergeCommentMaterialIntoCurrent(
                    chapter: chapter, markers: seedMarkers, cards: seedCards,
                    discussions: [], discussionsComplete: false,
                    failedParagraphs: discussionsFailedParagraphs)
                prefetchDpWebPages(for: currentHotMarkers, provider: provider)
                if needsDiscussions, !currentHotMarkers.isEmpty {
                    fetchChapterComments(currentHotMarkers)
                }
                if !forceRefresh, cached.isUsableAsSeed || cached.isFresh() {
                    if !seedMarkers.isEmpty || !seedCards.isEmpty {
                        // 过期种子已上屏，后台权威刷新，不前台等网。
                        revalidateMarkersInBackground(
                            chapter: chapter, provider: provider,
                            bookUrl: currentBook.bookUrl,
                            seedMarkers: seedMarkers, seedCards: seedCards,
                            priority: .current)
                        return
                    }
                    // 新鲜空缓存不是真空确证：排统一重试强制复核，
                    // 两次空成功确认后才 settled。
                    if !markersSettledChapters.contains(chapter) {
                        scheduleHotRetry(chapter: chapter, markers: [],
                                         forceMarkers: true)
                    } else {
                        discussionsLoadedChapter = chapter
                        discussionsCompleteChapter = chapter
                        resetHotRetry()
                        scrollToChapterEndIfArrived()
                    }
                    return
                }
            }
            var result: DpCommentsResult?
            if let task = dpFetchTask, dpFetchChapter == chapter {
                do {
                    result = (try await TrueRace.deadline(seconds: 5) {
                        try await task.value
                    }) ?? nil
                } catch { result = nil }
                if dpFetchChapter == chapter {
                    dpFetchTask = nil
                    dpFetchChapter = -1
                }
            }
            if result == nil {
                result = await fetchParagraphCommentsDirect(
                    index: chapter, provider: provider, priority: .current)
            }
            guard isCurrent() else { return }
            guard let result else {
                // 失败/超时/401：markers 未知，不 settled、不定稿，
                // 统一重试补拉；有种子保持种子上屏。
                discussionsCompleteChapter = -1
                scheduleHotRetry(chapter: chapter, markers: currentHotMarkers,
                                 forceMarkers: true)
                return
            }
            noteMarkersResult(chapter: chapter, markers: result.markers)
            let mergedMarkers = DpMarker.normalized(
                currentHotMarkers + seedMarkers + result.markers)
            let mergedCards = provider.kind == .server
                ? DpCard.normalized(dpCards + seedCards + result.cards)
                : dpCards
            let authoritative = result.cacheSavedAt == nil
                && (!result.markers.isEmpty || !result.cards.isEmpty
                    || markersSettledChapters.contains(chapter))
            if authoritative {
                // 段评权威写先于随后热评权威写。
                ReaderCache.saveDPAuthoritative(
                    bookUrl: currentBook.bookUrl, index: chapter,
                    markers: DpMarker.normalized(result.markers),
                    cards: provider.kind == .server
                        ? DpCard.normalized(result.cards) : [],
                    identity: identity)
            }
            mergeCommentMaterialIntoCurrent(
                chapter: chapter,
                markers: authoritative
                    ? DpMarker.normalized(result.markers) : mergedMarkers,
                cards: authoritative
                    ? (provider.kind == .server
                        ? DpCard.normalized(result.cards) : [])
                    : mergedCards,
                discussions: [], discussionsComplete: false,
                failedParagraphs: discussionsFailedParagraphs,
                authoritativeMarkers: authoritative)
            let effectiveMarkers = authoritative
                ? DpMarker.normalized(result.markers) : mergedMarkers
            prefetchDpWebPages(for: effectiveMarkers, provider: provider)
            if effectiveMarkers.isEmpty {
                discussionsLoadedChapter = chapter
                if markersSettledChapters.contains(chapter) {
                    discussionsCompleteChapter = chapter
                    resetHotRetry()
                    scrollToChapterEndIfArrived()
                } else {
                    // 单次空成功未确证真空：统一重试再确认一次。
                    discussionsCompleteChapter = -1
                    scheduleHotRetry(chapter: chapter, markers: [],
                                     forceMarkers: true)
                }
                return
            }
            if needsDiscussions {
                fetchChapterComments(effectiveMarkers)
            }
        }
        dpRefreshTask = paragraphCommentsTask
    }

    private func startPolling() {
        pollTask?.cancel()
        guard let provider, provider.supportsRemoteProgress else { return }
        pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
                if let latest = await provider.progress(),
                   latest.index != index,
                   latest.updatedAt > remoteProgressWatermarkMs,
                   Date().timeIntervalSince(lastScrollAt) > 3 {
                    lastAcceptedAtMs = latest.updatedAt
                    await loadChapter(latest.index, restorePosition: latest.position, restoring: true)
                }
                // SSE 断了就借轮询顺手重连，保证网页端进度仍能实时推过来
                if !stream.isRunning {
                    startProgressStream()
                }
            }
        }
    }

    /// 实时进度推送：网页端写入后立即跟到同一章。
    private func startProgressStream() {
        guard provider?.supportsRemoteProgress == true, let base = session.baseURL else { return }
        stream.start(baseURL: base, token: session.token) { progress in
            handleRemote(progress)
        }
    }

    private func handleRemote(_ progress: Progress) {
        guard progress.bookUrl == book.bookUrl else { return }
        guard progress.device != "app:ios" else { return }
        // 只跟随比本地水位新的进度：SSE 重连/轮询重发旧进度时不再把人拉走。
        guard progress.updatedAt > remoteProgressWatermarkMs else { return }
        let label = progress.device.hasPrefix("app") ? "手机端" : "网页端"
        Diagnostics.shared.record("SYNC", "收到\(label)进度 index=\(progress.index) pos=\(progress.position)")
        if progress.index != index {
            // 跨章跟随同样要等用户停手几秒，否则正在读的人会被突然拽走。
            guard Date().timeIntervalSince(lastScrollAt) > 3 else { return }
            lastAcceptedAtMs = progress.updatedAt
            showSyncBanner("已同步\(label)进度：第 \(progress.index + 1) 章")
            Task { await loadChapter(progress.index, restorePosition: progress.position, restoring: true) }
            return
        }
        // 同一章：只有用户已经停手几秒才跟随，避免打断正在读的人
        guard Date().timeIntervalSince(lastScrollAt) > 3 else { return }
        let target = paragraphIndex(for: progress.position)
        guard target != topParagraph else { return }
        lastAcceptedAtMs = progress.updatedAt
        showSyncBanner("已同步\(label)阅读位置")
        restoreTarget = target
    }

    /// 服务端拒写了本次进度（本机时钟比服务端慢、或别处已有更新进度）：
    /// 直接采用回包里的服务端权威位置。同一章且位置没变时不做任何事，避免反复重载。
    private func applyRejectedProgress(_ progress: Progress) {
        if progress.index == index {
            let target = paragraphIndex(for: progress.position)
            guard target != topParagraph else { return }
            showSyncBanner("服务端已有更新的进度，已同步阅读位置")
            restoreTarget = target
            return
        }
        showSyncBanner("服务端已有更新的进度，已同步到第 \(progress.index + 1) 章")
        Task { await loadChapter(progress.index, restorePosition: progress.position, restoring: true) }
    }

    private func showSyncBanner(_ text: String) {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { syncBanner = text }
        bannerTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { syncBanner = nil }
        }
    }

    private func flushReadingTime() {
        guard let provider, readSeconds >= 60, !chapters.isEmpty else { return }
        let seconds = readSeconds
        let chaptersRead = pendingChapters
        readSeconds = 0
        pendingChapters = 0
        Task {
            await provider.saveReadingTime(seconds: seconds, chapters: chaptersRead)
        }
    }

    private func startTTS() {
        let remaining = Array(paragraphs.dropFirst(max(0, topParagraph)))
        guard !remaining.isEmpty else { return }
        // startingAt 传绝对段号，跟读高亮靠它对齐本章段落。
        tts.start(texts: remaining, startingAt: topParagraph)
        showTTS = true
    }

    private func addBookmark() async {
        guard let provider else { return }
        let excerpt = paragraphs.indices.contains(topParagraph)
            ? String(paragraphs[topParagraph].prefix(48))
            : ""
        do {
            try await provider.saveBookmark(
                index: index,
                title: chapterTitle,
                paragraph: topParagraph,
                excerpt: excerpt
            )
            bookmarkedPages.insert("\(index)-\(topParagraph)")
            Haptics.success()
            notice = "已加入书签"
        } catch {
            Haptics.warning()
            notice = error.localizedDescription
        }
    }

    /// 从本章第一页往回翻：加载上一章正文第一页。
    /// 跨章节的翻页由分页器加载真实相邻页后，用系统分页器翻过去。
    /// 后台把下一章的纯文本排版先做好；切章时 layout 缓存可直接命中。
    @MainActor
    /// 后台按真实正文 + 段评气泡 + 神评卡片预先完成分页。
    /// 打开章节时 CurlPaginator 会命中同一份 layout cache，不再现场重新分页。
    private func prewarmLayout(index target: Int, text: String, title: String,
                               markers: [DpMarker], cards: [DpCard],
                               discussions: [ParagraphDiscussion],
                               discussionState: Top3DiscussionState,
                               sourceImages: [String: UIImage]) async {
        // 1.9.96：预热与正式排版共用同一份 body 构建逻辑（段落文本 + CARD
        // 标记）与同一份配置口径，预热 key 才能与进章时的正式排版对上、
        // 预热才有效；否则预热布局与正式布局 key 不一致，预热白做。
        // 评论材料用预热时拉到的那份数据（目标章），不是本章 live 态。
        guard curlViewSize.width > 1, curlViewSize.height > 1 else { return }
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
        guard !Task.isCancelled else { return }
        let config = configWithCards(
            baseConfig,
            cardImages: built.cardImages, cardWidth: built.cardWidth,
            cardIdentities: built.cardIdentities, cardsPending: built.cardsPending,
            top3Paragraph: paragraphs.count
        )
        _ = await CurlPaginator.layoutOffMain(
            text: built.text, size: size, config: config,
            paragraphMap: built.paragraphMap,
            textHash: CurlLayoutDiskCache.sha256Hex(built.text)
        )
    }

    /// PF-01：尺寸到达后补预热暂存的章节。只重放仍在预加载范围内的章；
    /// 布局缓存按内容 key，旧章的布局不会被当成新章的，取消后的半成品
    /// 不污染新章；超出范围的暂存直接丢弃。
    private func replayPendingPrewarms() {
        guard !pendingPrewarms.isEmpty,
              curlViewSize.width > 1, curlViewSize.height > 1 else { return }
        let pending = pendingPrewarms
        pendingPrewarms.removeAll()
        let low = max(0, index - 1)
        let high = min(chapters.count - 1, index + preloadCount)
        let replay = pending.filter { $0.key >= low && $0.key <= high }
        Task(priority: .utility) {
            for (chapter, payload) in replay {
                if Task.isCancelled { break }
                await prewarmLayout(
                    index: chapter,
                    text: payload.text,
                    title: payload.title,
                    markers: payload.markers,
                    cards: payload.cards,
                    discussions: payload.discussions,
                    discussionState: payload.discussionState,
                    sourceImages: payload.sourceImages
                )
                await Task.yield()
            }
        }
    }

    /// 1.9.144 B：全缓存章预排版——本书全部有数据缓存的章入持久化
    /// 队列，后台低优先级逐章取数据包材料预排（与进章同一材料口径，
    /// key 对得上），产物落盘后翻章只读零计算。逐章 yield 让帧，
    /// 不与翻页动画抢主线程；杀进程后队列落盘续排。
    private func startPreLayoutQueue() {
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
        guard preLayoutTask == nil else { return }
        preLayoutTask = Task(priority: .utility) {
            defer { preLayoutTask = nil }
            var emptyWaits = 0
            while !Task.isCancelled {
                guard let job = ReaderPreLayoutQueue.shared.nextJob(bookUrl: bookUrl) else {
                    // 入队在 detached 任务里扫盘，排空先到时等几轮再退。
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
                await preLayoutChapter(job.index, bookUrl: bookUrl)
                ReaderPreLayoutQueue.shared.markDone(job)
                await Task.yield()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    /// 预排单章：材料全走 ChapterPack（正文+markers+cards+discussions
    /// 定稿版），卡图只读盘上已清洗图不下载；包缺正文直接跳过。
    private func preLayoutChapter(_ target: Int, bookUrl: String) async {
        guard let provider, book.bookUrl == bookUrl,
              curlViewSize.width > 1, curlViewSize.height > 1,
              let pack = ReaderCache.loadChapterPack(bookUrl: bookUrl, index: target),
              let text = pack.text, !text.isEmpty else { return }
        let title = pack.title
            ?? (chapters.indices.contains(target) ? chapters[target].title : "")
        let markers = DpMarker.normalized(pack.markers ?? [])
        let cards = provider.kind == .server ? DpCard.normalized(pack.dpCards) : []
        let discussions = ParagraphDiscussion.normalized(pack.discussions ?? [])
        let stored = await fetchCardImagesFromStoreOnly(cards: cards, provider: provider)
        guard !Task.isCancelled, book.bookUrl == bookUrl else { return }
        CurlLayoutDiskCache.ownerBookUrl = bookUrl
        await prewarmLayout(
            index: target, text: text, title: title,
            markers: markers, cards: cards,
            discussions: discussions,
            discussionState: Top3DiscussionState(
                complete: pack.discussionsComplete,
                failedParagraphs: pack.failedParagraphs
            ),
            sourceImages: stored.images
        )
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
    private func cancelPreloadPipeline() {
        preloadGeneration += 1
        preloadTask?.cancel()
        preloadTask = nil
        DpWebPrefetcher.shared.cancelPrefetch()
        preloadAvatarPrefetchHandle?.cancel()
        preloadAvatarPrefetchHandle = nil
        CommentRequestLimiter.shared.cancelActive(priority: .preload)
        CommentRequestLimiter.qget.cancelActive(priority: .preload)
    }

    private func startPreload(after chapter: Int, count: Int? = nil) {
        guard let provider, !chapters.isEmpty else { return }
        CurlLayoutDiskCache.ownerBookUrl = book.bookUrl
        startPreLayoutQueue()
        let targets = fullAssemblyTargets(after: chapter, count: count)
        guard !targets.isEmpty else {
            if preloadTask != nil { cancelPreloadPipeline() }
            preloadTargets = []
            return
        }
        // 超出本轮预加载范围的暂存预热直接丢弃（PF-01），避免滚动模式下
        // 尺寸一直不到、暂存越积越多。
        pendingPrewarms = pendingPrewarms.filter { targets.contains($0.key) }
        // 作者说暂存只留当前章 ± 窗口，防整本书越积越多。
        authorNoteByChapter = authorNoteByChapter.filter {
            $0.key == chapter || targets.contains($0.key)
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
                // 快相优先：窗口里任何一章的正文+markers 没做完，都先做
                // 快相，不让慢相堵住后面的章。
                if let target = window.first(where: { !fastDone.contains($0) }) {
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

    /// 后台全量组装的顺序：下一章永远首位，上一章第二，其后按远近排，
    /// 一直到 count 章（默认用户预设的 preloadCount，另加上一章）。
    private func fullAssemblyTargets(after chapter: Int, count: Int? = nil) -> [Int] {
        // 阶段0：日常窗口封顶 2 章（下+上）；手动「缓存后20章」显式
        // 传 count 不受封顶。存量设置 5 已在 onAppear 一次性迁移。
        let planned = count ?? min(preloadCount, ReaderDeliveryDefaults.preloadCountCap)
        guard planned > 0, !chapters.isEmpty else { return [] }
        var targets: [Int] = []
        if chapter + 1 < chapters.count { targets.append(chapter + 1) }
        if chapter > 0 { targets.append(chapter - 1) }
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
    private func ensureNextChapterPrefetched() {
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
    private func preloadChapterFast(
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
        if Task.isCancelled { return nil }
        guard provider.book.bookUrl == providerBookUrl else { return nil }
        return (text: text, markers: markers, cards: cards)
    }

    /// 1.9.135：预加载慢相——热评 + 卡片图 + 排版预热 + 面板首页预取
    /// 后行（慢）。正文+markers 用快相已备好的材料，不重拉。写盘口径与
    /// 当前章一致，预热好的章进章时直接走秒开快路（正文 + 段评 + 热评 +
    /// 本章说 + 卡片图齐了直接上屏，见 loadChapter 的缓存分支）。
    private func preloadChapterSlow(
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
             && authorNoteByChapter[target] == nil)
            ? Task { await provider.chapterInteraction(index: target, priority: .preload) }
            : nil
        // 快相 markers 为空时补读缓存种子供热评/本章说差集。
        var effectiveMarkers = markers
        if effectiveMarkers.isEmpty, needsDiscussions,
           let cached = await ReaderCache.loadDPAsync(
               bookUrl: currentBook.bookUrl, index: target,
               identity: provider.commentCacheIdentity) {
            effectiveMarkers = DpMarker.normalized(cached.markers)
        }
        // 3) 热评：走当前章同一条取数路径（fetchHotData）；预载优先级
        // 最低，不与当前章抢请求；失败段只记失败，不拖垮整章。
        // 神评/本章说都关时 fetchHotData 只回缓存种子，不发网络。
        let hot = await fetchHotData(markers: effectiveMarkers, chapter: target, provider: provider, bookUrl: currentBook.bookUrl, priority: .preload)
        if target == index {
            // 预加载拉的已是当前章：材料主动合并上屏，再差集补拉。
            mergeCommentMaterialIntoCurrent(
                chapter: target, markers: effectiveMarkers, cards: cards,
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
                authorNoteByChapter[target] = authorResult
            }
        }
        if Task.isCancelled { return }
        guard provider.book.bookUrl == providerBookUrl else { return }
        // 4) 卡片图 + 排版预热：一次做齐（prewarmPreparedChapter 内含下载缺图）。
        let title = titles.indices.contains(target) ? titles[target].title : ""
        await prewarmPreparedChapter(
            index: target, text: text, title: title,
            markers: effectiveMarkers, cards: cards,
            discussions: hot.discussions,
            discussionState: Top3DiscussionState(complete: hot.complete, failedParagraphs: hot.failedParagraphs),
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

    /// 卡片图 + 排版预热：先取已清洗的在盘图，缺的下载；尺寸没到先把
    /// 已备好的材料暂存 pendingPrewarms，尺寸到达后 replayPendingPrewarms
    /// 重放。清洗口径与当前章一致（hotCardFill，1.9.96 后改的口径；
    /// 旧代码的 artFill 已不对，预热图会命中不上开章时的查找）。
    private func prewarmPreparedChapter(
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
        // 本次预热作废，不调 prewarmLayout、不暂存，换章优先。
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
            // PF-01：尺寸还没到，先把已备好的排版材料暂存，尺寸到达后补预热；
            // 不丢弃，避免首批预热只预了文本、没预排版。
            pendingPrewarms[index] = PendingPrewarm(
                text: text,
                title: title,
                markers: markers,
                cards: cards,
                discussions: discussions,
                discussionState: discussionState,
                sourceImages: fetched.images
            )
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
    private func preloadCommentPanels(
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
    private func prefetchDpWebPages(for markers: [DpMarker], provider: any ReaderDataProvider) {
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
    private func cacheNextChapters(count: Int = 20) async {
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

    private func openWebReader() {
        guard let provider, let url = provider.readerWebURL() else { return }
        openURL(url)
    }

    private func findSources() async {
        guard let provider else { return }
        sourceCandidates = []
        showSourceSwitch = true
        sourceLoading = true
        do {
            sourceCandidates = try await provider.availableSources()
            if sourceCandidates.isEmpty {
                notice = "其它书源里没找到同名书"
            }
        } catch {
            notice = error.localizedDescription
        }
        sourceLoading = false
    }

    private func switchTo(_ candidate: SwitchCandidate) async {
        guard let provider else { return }
        sourceLoading = true
        cancelPreloadPipeline()
        authorNoteByChapter = [:]
        markersSettledChapters = []
        markersEmptyStreak = [:]
        markersEmptyLastAt = [:]
        markersRevalidatedKeys = []
        discussionsRevalidatedKeys = []
        sectionMaterialRetryAt = [:]
        pollTask?.cancel()
        saveTask?.cancel()
        dpFetchTask?.cancel()
        hotPrefetchTask?.cancel()
        chapterInteractionTask?.cancel()
        dpRefreshTask?.cancel()
        dpCardImagesTask?.cancel()
        openProgressTask?.cancel()
        // PF-08：换书后预加载的卡片图失败标记失效，清空。
        failedDpCardImages.removeAll()
        pendingChapter = nil
        loadGeneration += 1
        loadedBookUrl = ""
        loadedIndex = nil
        do {
            _ = try await provider.switchSource(candidate)
            let newBook = provider.book
            let newChapters = try await provider.chapters()
            if newChapters.isEmpty {
                throw NSError(
                    domain: "ReaderView",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "新书源没有返回目录"]
                )
            }
            book = newBook
            chapters = newChapters
            ReaderCache.saveTOCAuthoritative(bookUrl: book.bookUrl, chapters: chapters)
            sourceLines = []
            currentLineURL = ""
            showSourceSwitch = false
            let latest = await provider.progress()
            let target = min(max(0, latest?.index ?? book.durChapterIndex), max(0, chapters.count - 1))
            await loadChapter(target, restorePosition: latest?.position ?? book.durChapterPos, restoring: true)
            startPolling()
            notice = "已切换到「\(candidate.originName)」"
            // 1.9.133 15：切源后补一次静默线路检测，菜单不再一直空着等下次开书。
            await refreshSourceLines()
        } catch {
            // provider 可能已经切到新书，但目录没拿到；不要把旧正文继续挂在新书下面。
            book = provider.book
            chapters = []
            paragraphs = []
            layoutBodyParagraphsHash = ""
            cachedTotalChars = 0
            index = 0
            // 问题 2-1：换源失败已清空章节，显示标题也回到跟随数据，不留旧章标题。
            displayedChapterTitle = nil
            loadedBookUrl = ""
            loadedIndex = nil
            showSourceSwitch = false
            loading = false
            self.error = "换源失败：\(error.localizedDescription)"
        }
        sourceLoading = false
    }

    private func toggleConvert() {
        let position = paragraphs.prefix(topParagraph).reduce(0) { $0 + $1.count }
        convertMode = convertMode == "tw" ? "cn" : "tw"
        Task { await loadChapter(index, restorePosition: position, restoring: false) }
    }
}

private final class OffsetsBox {
    var values: [Int: CGFloat] = [:]
}

/// curlLayoutBody 的结果缓存（PF-06）：只在指纹变化时重算。
/// 三期 分页真页流邻章排版包缓存盒：按章号存指纹+包，窗口滑动
/// 只留当前章 ±1；指纹含材料计数/尺寸/样式，材料变了才重排邻章。
private final class FlowLayoutBox {
    var bundles: [Int: (fingerprint: String, bundle: CurlFlowChapter)] = [:]
    /// 邻章备包在途登记（指纹去重 + 任务句柄，窗口外可取消）。
    var prepareKeys: [Int: String] = [:]
    var prepareTasks: [Int: Task<Void, Never>] = [:]
}

/// 当前章后台排版准备/页码统计的去重盒：body 求值只登记盒子，
/// 不写 @State，避免求值期改状态。
private final class CurlLayoutPrepareBox {
    var inFlightKey: String?
    var attemptedKey: String?
    var task: Task<Void, Never>?
    var statsKey: String?
    var statsTask: Task<Void, Never>?
}

private final class LayoutBodyCacheBox {
    var key: String?
    var body: (text: String, paragraphMap: [Int], cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, textHash: String)?
}

/// 占位卡图后台渲完待刷新登记（目标2）：当前章排版在途时
/// 先登记章号，scheduleCurlLayoutPrepare 收尾钩子补触发一次
/// 同高替换刷新；只在 MainActor 上读写。
private final class CardArtRefreshBox {
    var pendingChapters: Set<Int> = []
    /// 同章占位刷新单飞：排版多路调用不重复登记/重排。
    var inFlightChapters: Set<Int> = []
}

/// sortedMarkers 的缓存盒子（PF-07）：重建逻辑与旧计算属性完全一致
///（去重计数 + 取每段第一个 marker 的 url + 按段号排序），只是重建时机
/// 从“每次访问”改为“dpMarkers 变化时”。
private final class SortedMarkersBox {
    private var source: [DpMarker] = []
    private var result: [DpMarker] = []
    private var valid = false

    func markers(for dpMarkers: [DpMarker]) -> [DpMarker] {
        if valid, source == dpMarkers { return result }
        // 精确重复不重复计数；同段同 URL 取最大值，多个不同面板才相加。
        let built = DpMarker.normalized(dpMarkers)
        source = dpMarkers
        result = built
        valid = true
        return built
    }
}

private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct ParagraphOffsetKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

// 1.9.141：原 private，拆阅读器后 ReaderSheets/ReaderChromeViews 跨文件引用，放宽为 internal。
struct DPBubbleFrameKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

/// 轻量三点脉冲加载态（竞品录屏同款体感）：阅读器底色上的三个圆点依次明暗，
/// 只在正文还没出来时出现，绝不盖住正文。
/// 1.9.95（第 9 条）：样式/大小/速度可配——style pulse（默认，三点脉冲）
/// / none（不显示）；size 为直径倍数（1 = 8pt，与原来一致）；speed 为
/// 相位速度倍数（1 = 原来速度）。默认值外观不变。
/// 1.9.129：改 internal——Top-3 空态（ReaderExtras）也用它，不再各写一套。
struct ThreeDotPulse: View {
    var tint: Color
    var size: Double = 1
    var speed: Double = 1
    var style: String = "pulse"

    var body: some View {
        if style != "none" {
            TimelineView(.animation) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                HStack(spacing: 8 * size) {
                    ForEach(0..<3) { i in
                        let phase = (t * 1.1 * speed + Double(i) / 3.0).truncatingRemainder(dividingBy: 1.0)
                        let glow = 0.5 - 0.5 * cos(phase * 2 * Double.pi)
                        Circle()
                            .fill(tint)
                            .frame(width: 8 * size, height: 8 * size)
                            .opacity(0.35 + 0.65 * glow)
                            .scaleEffect(0.8 + 0.2 * glow)
                    }
                }
            }
        }
    }
}

enum ReaderTheme: String, CaseIterable, Identifiable {
    case white, landscape, linen, green, gray, mist, plum, leaf, paper, paper1, lilac, jade, paper2, inkwash, flax, parchment, kraft, blackboard, dark
    var id: String { rawValue }
    var name: String {
        switch self {
        case .paper: return "米黄"
        case .paper1: return "旧纸"
        case .paper2: return "牛皮纸"
        case .mist: return "远山"
        case .leaf: return "疏枝"
        case .white: return "白纸"
        case .green: return "浅绿"
        case .gray: return "灰调"
        case .lilac: return "淡紫"
        case .dark: return "夜间"
        case .parchment: return "羊皮纸"
        case .flax: return "亚麻"
        case .landscape: return "山水"
        case .inkwash: return "水墨"
        case .blackboard: return "黑板报"
        // kraft 是从起点读书提取的信封色（TH-M6：曾叫“起点牛皮纸”，与 paper2 的“牛皮纸”重名，改名“信封”区分）。
        case .kraft: return "信封"
        case .jade: return "玉色"
        case .linen: return "亚麻色"
        case .plum: return "梅红"
        }
    }
    var background: Color {
        switch self {
        case .paper: return Color(red: 0.953, green: 0.914, blue: 0.824)
        case .paper1: return Color(red: 0.949, green: 0.914, blue: 0.835)
        case .paper2: return Color(red: 0.906, green: 0.863, blue: 0.753)
        case .mist: return Color(red: 0.898, green: 0.922, blue: 0.937)
        case .leaf: return Color(red: 0.914, green: 0.922, blue: 0.875)
        case .white: return .white
        case .green: return Color(red: 0.902, green: 0.941, blue: 0.886)
        case .gray: return Color(red: 0.925, green: 0.925, blue: 0.925)
        case .lilac: return Color(red: 0.93, green: 0.88, blue: 0.95)
        case .dark: return Color(red: 0.055, green: 0.055, blue: 0.062)
        case .parchment: return Color(red: 0.875, green: 0.769, blue: 0.592)
        case .flax: return Color(red: 0.835, green: 0.792, blue: 0.725)
        case .landscape: return Color(red: 0.969, green: 0.965, blue: 0.969)
        case .inkwash: return Color(red: 0.871, green: 0.855, blue: 0.827)
        case .blackboard: return Color(red: 0.102, green: 0.102, blue: 0.102)
        case .kraft: return Color(red: 0.788, green: 0.698, blue: 0.510)
        case .jade: return Color(red: 0.824, green: 0.894, blue: 0.824)
        case .linen: return Color(red: 0.980, green: 0.941, blue: 0.902)
        case .plum: return Color(red: 1.0, green: 0.894, blue: 0.882)
        }
    }
    var backgroundImage: String? {
        switch self {
        case .paper1: return "ReaderPaper1"
        case .paper2: return "ReaderPaper2"
        case .mist: return "ReaderMist"
        case .leaf: return "ReaderLeaf"
        case .parchment: return "ReaderParchment"
        case .flax: return "ReaderFlax"
        case .landscape: return "ReaderLandscape"
        case .inkwash: return "ReaderInkwash"
        case .blackboard: return "ReaderBlackboard"
        case .kraft: return "ReaderKraft"
        default: return nil
        }
    }

    var isDark: Bool { self == .dark || self == .blackboard }

    /// 玻璃 tint 的底色来源：图片主题用背景图平均色（GlassTintCache 后台算好，
    /// 未算好时用 theme.background 兜底），纯色主题直接用 theme.background。
    /// 19 个主题共用这一处派生，任何卡片都不写死颜色。
    var tintBaseColor: Color {
        if let name = backgroundImage,
           let avg = GlassTintCache.averageColor(forKey: "theme-\(name)") {
            return avg
        }
        return background
    }

    /// 真玻璃的 tint：跟随当前阅读背景自适应（紫色就紫色、淡黄就淡黄、
    /// 羊皮纸就羊皮纸、蓝色就蓝色）；深色主题返回 nil，靠 .regular 玻璃
    /// 自适应变暗，不用亮 tint 糊底。具体不透明度（0.35）需真机调。
    var glassTint: Color? {
        guard !isDark else { return nil }
        return tintBaseColor.opacity(0.35)
    }

    /// 标题/徽标色一律走 ReaderPalette.accent（从当前背景派生），
    /// 不再保留写死紫色的 legacy fallback。

    /// 卷页位图卡片的近似底色（不是真玻璃）：取样色/主题底色朝文字色
    /// 混 6%（淡紫约加深 3–5%）；深色主题朝浅色字混 10% 微微提亮。
    /// 发白修复选方案 ①：卡片内填这个不透明底色，不依赖 alpha 合成。
    var artCardFill: Color {
        tintBaseColor.mixed(toward: text, amount: isDark ? 0.10 : 0.06)
    }

    var hex: String {
        switch self {
        case .paper: return "#F3E9D2"
        case .paper1: return "#F2E9D5"
        case .paper2: return "#E7DCC0"
        case .mist: return "#E5EBEF"
        case .leaf: return "#E9EBDF"
        case .white: return "#FFFFFF"
        case .green: return "#E6F0E2"
        case .gray: return "#ECECEC"
        case .lilac: return "#EDE0F2"
        case .dark: return "#0E0E10"
        case .parchment: return "#DFC497"
        case .flax: return "#D5CAB9"
        case .landscape: return "#F7F6F7"
        case .inkwash: return "#DEDAD3"
        case .blackboard: return "#1A1A1A"
        case .kraft: return "#C9B282"
        case .jade: return "#D2E4D2"
        case .linen: return "#FAF0E6"
        case .plum: return "#FFE4E1"
        }
    }
    var text: Color {
        switch self {
        case .paper: return Color(red: 0.231, green: 0.184, blue: 0.141)
        case .paper1: return Color(red: 0.243, green: 0.196, blue: 0.149)
        case .paper2: return Color(red: 0.255, green: 0.204, blue: 0.149)
        case .mist: return Color(red: 0.243, green: 0.290, blue: 0.322)
        case .leaf: return Color(red: 0.227, green: 0.247, blue: 0.208)
        case .white: return Color(red: 0.14, green: 0.14, blue: 0.14)
        case .green: return Color(red: 0.17, green: 0.23, blue: 0.16)
        case .gray: return Color(red: 0.17, green: 0.17, blue: 0.17)
        case .lilac: return Color(red: 0.24, green: 0.17, blue: 0.25)
        case .dark: return Color(red: 0.85, green: 0.83, blue: 0.79)
        case .parchment: return Color(red: 0.188, green: 0.137, blue: 0.012)
        case .flax: return Color(red: 0.188, green: 0.137, blue: 0.012)
        case .landscape: return Color(red: 0.184, green: 0.231, blue: 0.231)
        case .inkwash: return Color(red: 0.169, green: 0.169, blue: 0.169)
        case .blackboard: return Color(red: 0.929, green: 0.922, blue: 0.890)
        case .kraft: return Color(red: 0.188, green: 0.137, blue: 0.012)
        case .jade: return Color(red: 0.075, green: 0.125, blue: 0.075)
        case .linen: return Color(red: 0.188, green: 0.137, blue: 0.012)
        case .plum: return Color(red: 0.2, green: 0.02, blue: 0.0)
        }
    }
}

// 1.9.141：原 private，拆阅读器后 ReaderSheets/ReaderChromeViews 跨文件引用，放宽为 internal。
struct ChapterListView: View {
    let chapters: [Chapter]
    let current: Int
    /// 1.9.135（面板统一）：当前阅读背景的调色板，面板底色 sheetFill 用，
    /// 与外观/设置面板同一口径，随阅读主题自适应。
    let palette: ReaderPalette
    /// CT-B05：目录页下拉刷新回调（由阅读器接 refreshTOCUserInitiated）。
    let onRefresh: (() async -> Void)?
    let select: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var jump: Double = 0
    /// 菜单落位：正倒序（持久化；只改显示序，选章仍传原始 index）。
    @AppStorage("reader.toc.reversed") private var reversed = false
    /// 已折叠的分卷（卷行 chapter.index 集合），默认全展开。
    @State private var collapsedVolumes: Set<Int> = []
    /// PF-34：目录搜索索引。filteredChapters 是按 query 缓存的结果，
    /// 只在 query/章节变化时重算，不再每次 body 求值全量过滤；
    /// titleCharIndex 是标题字符倒排索引（每章标题的不同字符 →
    /// 含该字符的章），搜索时取查询串里最稀有字符的桶做候选集再过滤，
    /// 与全量 contains 语义完全一致（命中必然含查询串的每个字符）。
    @State private var filteredChapters: [Chapter]?
    @State private var titleCharIndex: [Character: [Chapter]] = [:]

    private var filtered: [Chapter] { filteredChapters ?? chapters }
    private var hasVolumes: Bool { chapters.contains(where: \.isVolume) }

    /// 章 → 所属卷名（卷行之后、下一卷之前的章归该卷；卷前章为 nil）。
    private var volumeTitleByIndex: [Int: String] {
        var result: [Int: String] = [:]
        var currentVolume: String?
        for chapter in chapters {
            if chapter.isVolume {
                currentVolume = chapter.title
                result[chapter.index] = chapter.title
            } else if let currentVolume {
                result[chapter.index] = currentVolume
            }
        }
        return result
    }

    /// 搜索：标题命中 / 所属卷名命中（整卷章都出）/ 章序命中
    ///（纯数字或「第N章」按原始序号 index+1 匹配）。卷名与章序命中
    /// 不在标题倒排索引里，单独扫卷行与数字解析后并入。
    private func filterChapters(_ query: String, index: [Character: [Chapter]]) -> [Chapter] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return chapters }
        var matched = Set<Int>()
        var candidates: [Chapter]?
        for ch in Set(key) {
            guard let bucket = index[ch] else { candidates = []; break }
            if candidates == nil || bucket.count < candidates!.count { candidates = bucket }
        }
        for chapter in (candidates ?? chapters)
        where chapter.title.lowercased().contains(key) {
            matched.insert(chapter.index)
        }
        // 卷名搜索：卷名命中则该卷全部章（含卷行）都出。
        let volumeTitles = volumeTitleByIndex
        for chapter in chapters where chapter.isVolume
            && chapter.title.lowercased().contains(key) {
            for member in chapters where volumeTitles[member.index] == chapter.title {
                matched.insert(member.index)
            }
        }
        // 章序搜索：提取数字（「128」「第128章」），按原始序号匹配。
        let digits = key.filter(\.isNumber)
        if !digits.isEmpty, digits.count == key.count || key.hasPrefix("第"),
           let number = Int(digits), number >= 1 {
            if let chapter = chapters.first(where: { $0.index + 1 == number }) {
                matched.insert(chapter.index)
            }
        }
        return chapters.filter { matched.contains($0.index) }
    }

    private var targetIndex: Int {
        guard chapters.count > 1 else { return 0 }
        return min(chapters.count - 1, max(0, Int((jump * Double(chapters.count - 1)).rounded())))
    }

    /// 显示行：分卷头（含卷内章数/折叠态）或章节行。倒序时卷序与
    /// 卷内章序都反过来，行内 chapter.index 始终是原始序号。
    private enum Row: Identifiable {
        case volume(Chapter, count: Int, collapsed: Bool, containsCurrent: Bool)
        case chapter(Chapter)
        var id: String {
            switch self {
            case .volume(let chapter, _, _, _): return "v-\(chapter.index)"
            case .chapter(let chapter): return "c-\(chapter.index)"
            }
        }
    }

    private var rows: [Row] {
        // 先按原始序分组：(卷行?, [章])；卷前章归无卷组。
        var groups: [(volume: Chapter?, chapters: [Chapter])] = []
        for chapter in filtered {
            if chapter.isVolume {
                groups.append((chapter, []))
            } else if groups.isEmpty {
                groups.append((nil, [chapter]))
            } else {
                groups[groups.count - 1].chapters.append(chapter)
            }
        }
        // 搜索时只剩章行、无卷行：直接平铺，不硬造卷头。
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        var result: [Row] = []
        let orderedGroups = reversed ? Array(groups.reversed()) : groups
        for group in orderedGroups {
            let orderedChapters = reversed ? Array(group.chapters.reversed()) : group.chapters
            if let volume = group.volume {
                let collapsed = !searching && collapsedVolumes.contains(volume.index)
                result.append(.volume(
                    volume, count: group.chapters.count, collapsed: collapsed,
                    containsCurrent: group.chapters.contains(where: { $0.index == current })))
                if !collapsed {
                    result += orderedChapters.map(Row.chapter)
                }
            } else {
                result += orderedChapters.map(Row.chapter)
            }
        }
        return result
    }

    var body: some View {
        // 六期布局容器 readerDirectory：有自定义文档时插槽放原生目录，
        // 无文档回退原生逐字不变；解析失败回退不白屏。
        LayoutAreaHost(
            area: .readerDirectory,
            slots: [LayoutSlot("directory") { nativeBody }],
            nightOverride: palette.isDark
        ) { nativeBody }
    }

    private var nativeBody: some View {
        // 1.9.144 A：目录进 scaffold 同皮——自绘标题栏（标题+accent
        // 胶囊完成）、sheetFill 实底撤玻璃、自绘搜索胶囊、进度区进
        // artFill 卡、行 palette 色、当前章卡片式高亮（不再通栏色块）。
        // 菜单落位：工具栏加正倒序/分卷展开收起/当前章定位，皮不变。
        VStack(spacing: 14) {
            ZStack {
                Text("目录 · \(chapters.count) 章")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.text)
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Text("完成")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.onAccent)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(palette.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 18)
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(palette.secondaryText)
                    TextField("搜索章节 / 卷名 / 章序", text: $query)
                        .foregroundStyle(palette.text)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(palette.secondaryText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(palette.artFill, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        palette.text.opacity(palette.isDark ? 0.14 : 0.08), lineWidth: 1
                    )
                }
                toolbarButton(
                    icon: reversed ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle",
                    label: reversed ? "倒序" : "正序"
                ) { reversed.toggle() }
            }
            if hasVolumes {
                HStack(spacing: 8) {
                    toolbarButton(icon: "rectangle.expand.vertical", label: "全部展开") {
                        collapsedVolumes = []
                    }
                    toolbarButton(icon: "rectangle.compress.vertical", label: "全部收起") {
                        collapsedVolumes = Set(chapters.filter(\.isVolume).map(\.index))
                    }
                    Spacer()
                    Text(reversed ? "倒序显示，选章仍按原序号" : "正序显示")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
            }
            jumpHeader
            ScrollViewReader { proxy in
                Group {
                    if chapters.isEmpty {
                        emptyState(
                            icon: "list.bullet.rectangle",
                            title: "目录为空",
                            message: "下拉刷新目录，或稍后再试。")
                    } else if filtered.isEmpty {
                        emptyState(
                            icon: "text.magnifyingglass",
                            title: "没有匹配的章节",
                            message: "换个关键词，或按卷名/章序搜（如 128）。",
                            actionTitle: "清除搜索") { query = "" }
                    } else {
                        List(rows) { row in
                            rowView(row)
                                .listRowBackground(Color.clear)
                                .listRowSeparatorTint(palette.text.opacity(0.08))
                                .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .refreshable {
                            if let onRefresh { await onRefresh() }
                        }
                    }
                }
                .onAppear {
                    locateCurrent(proxy: proxy)
                }
                .onChange(of: reversed) { _, _ in
                    locateCurrent(proxy: proxy)
                }
                .overlay(alignment: .bottomTrailing) {
                    Button {
                        locateCurrent(proxy: proxy)
                    } label: {
                        Label("定位当前章", systemImage: "scope")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.onAccent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(palette.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                    .padding(.bottom, 8)
                }
            }
            .task(id: chapters) {
                var index: [Character: [Chapter]] = [:]
                for chapter in chapters {
                    for ch in Set(chapter.title.lowercased()) {
                        index[ch, default: []].append(chapter)
                    }
                }
                titleCharIndex = index
                filteredChapters = filterChapters(query, index: index)
            }
            .task(id: query) {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                filteredChapters = filterChapters(query, index: titleCharIndex)
            }
        }
        .padding(.horizontal, 18)
        .background { palette.sheetFill.ignoresSafeArea() }
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .onAppear {
            jump = chapters.count > 1 ? Double(current) / Double(chapters.count - 1) : 0
        }
    }

    /// 当前章定位：先展开它所在的分卷（折叠时行不存在滚不到），再滚动。
    private func locateCurrent(proxy: ScrollViewProxy) {
        var volumeIndex: Int?
        for chapter in chapters {
            if chapter.isVolume { volumeIndex = chapter.index }
            if chapter.index == current { break }
        }
        if let volumeIndex {
            collapsedVolumes.remove(volumeIndex)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            proxy.scrollTo("c-\(current)", anchor: .center)
        }
    }

    private func toolbarButton(icon: String, label: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(palette.artFill, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        palette.text.opacity(palette.isDark ? 0.14 : 0.08), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private func emptyState(icon: String, title: String, message: String,
                            actionTitle: String? = nil,
                            action: (() -> Void)? = nil) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(palette.secondaryText)
            Text(title)
                .font(.headline)
                .foregroundStyle(palette.text)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        switch row {
        case .volume(let volume, let count, let collapsed, let containsCurrent):
            LayoutAreaHost(
                area: .readerVolume,
                slots: [LayoutSlot("volume") { volumeRow(volume, count: count, collapsed: collapsed, containsCurrent: containsCurrent) }],
                nightOverride: palette.isDark
            ) { volumeRow(volume, count: count, collapsed: collapsed, containsCurrent: containsCurrent) }
        case .chapter(let chapter):
            LayoutAreaHost(
                area: .readerChapter,
                slots: [LayoutSlot("chapter") { chapterRow(chapter) }],
                nightOverride: palette.isDark
            ) { chapterRow(chapter) }
        }
    }

    private func volumeRow(_ volume: Chapter, count: Int, collapsed: Bool, containsCurrent: Bool) -> some View {
            Button {
                if collapsed {
                    collapsedVolumes.remove(volume.index)
                } else {
                    collapsedVolumes.insert(volume.index)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    Text(volume.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                    Spacer()
                    if containsCurrent {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    Text("\(count) 章")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(palette.artFill,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id("v-\(volume.index)")
    }

    private func chapterRow(_ chapter: Chapter) -> some View {
            Button {
                select(chapter.index)
            } label: {
                HStack {
                    Text(chapter.title)
                        .font(.subheadline)
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                    Spacer()
                    if chapter.index == current {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    chapter.index == current
                        ? palette.accent.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id("c-\(chapter.index)")
    }

    private var jumpHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("阅读进度").font(.caption).foregroundStyle(palette.secondaryText)
                Spacer()
                Text("第 \(targetIndex + 1) 章").font(.caption).foregroundStyle(palette.secondaryText)
            }
            Slider(value: $jump, in: 0...1) { editing in
                if !editing {
                    select(targetIndex)
                }
            }
            .tint(palette.accent)
        }
        // 1.9.144 A：进度区进 artFill 卡；滑杆水平 inset 28，
        // iOS 26 大拇指左缘不再被切（1.9.143 真机仍切，加大）。
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .background(palette.artFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(palette.text.opacity(palette.isDark ? 0.14 : 0.08), lineWidth: 1)
        }
    }
}

// ReaderChromeViews 共用，放宽为 internal（1.9.142 编译修）
extension LabelStyle where Self == VerticalLabelStyle {
    static var vstack: VerticalLabelStyle { VerticalLabelStyle() }
}

struct VerticalLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 4) {
            configuration.icon.font(.system(size: 20, weight: .medium))
            configuration.title.font(.system(size: 11.5, weight: .medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// 1.9.141：原 private，拆阅读器后 ReaderSheets/ReaderChromeViews 跨文件引用，放宽为 internal。
struct ReaderSearchSheet: View {
    let paragraphs: [String]
    /// 1.9.144 A：与目录/外观/设置同皮。
    let palette: ReaderPalette
    let select: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// PF-34：章内搜索增量索引。lowercasedParagraphs 是段落小写副本，
    /// 只在 paragraphs 变化时重建一次，不再每击键逐段做大小写不敏感
    /// 匹配；matches 按 query 缓存并 150ms 防抖重算。
    @State private var matches: [Match] = []
    @State private var lowercasedParagraphs: [String] = []

    private struct Match: Identifiable {
        let index: Int
        let text: String
        var id: Int { index }
    }

    private func refreshMatches(query: String) {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { matches = []; return }
        matches = Array(lowercasedParagraphs.enumerated().compactMap { index, text -> Match? in
            guard text.contains(key) else { return nil }
            return Match(index: index, text: paragraphs[index])
        }.prefix(100))
    }

    var body: some View {
        NavigationStack {
            Group {
                if query.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: "正文查找", message: "输入关键词，匹配当前章节的段落。")
                } else if matches.isEmpty {
                    EmptyStateView(icon: "text.magnifyingglass", title: "没有匹配", message: "换个关键词试试。")
                } else {
                    List(matches) { match in
                        Button {
                            select(match.index)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(match.text)
                                    .font(.subheadline)
                                    .lineLimit(2)
                                    .foregroundStyle(palette.text)
                                Text("第 \(match.index + 1) 段")
                                    .font(.caption2)
                                    .foregroundStyle(palette.secondaryText)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("正文查找")
            .navigationBarTitleDisplayMode(.inline)
            .background { palette.sheetFill.ignoresSafeArea() }
            .tint(palette.accent)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索本章内容")
            .task(id: paragraphs) {
                lowercasedParagraphs = paragraphs.map { $0.lowercased() }
                refreshMatches(query: query)
            }
            .task(id: query) {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                refreshMatches(query: query)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// 1.9.141：原 private，拆阅读器后 ReaderSheets/ReaderChromeViews 跨文件引用，放宽为 internal。
struct SourceSwitchSheet: View {
    let candidates: [SwitchCandidate]
    let loading: Bool
    /// 1.9.144 A：与目录/外观/设置同皮。
    let palette: ReaderPalette
    let onSelect: (SwitchCandidate) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView()
                } else if candidates.isEmpty {
                    EmptyStateView(icon: "arrow.left.arrow.right", title: "没有找到其它来源",
                                   message: "其它书源里没有搜到同名书。")
                } else {
                    List(candidates) { candidate in
                        Button {
                            onSelect(candidate)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(candidate.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(palette.text)
                                Text(candidate.originName)
                                    .font(.caption2)
                                    .foregroundStyle(palette.secondaryText)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("换源")
            .navigationBarTitleDisplayMode(.inline)
            .background { palette.sheetFill.ignoresSafeArea() }
            .tint(palette.accent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

/// 段落图卡列表（独立 struct）：从正文大表达式里摘出来，
/// 避免编译器对 content 整体类型检查超时。
private struct ParagraphCardList: View {
    let cards: [DpCard]
    let theme: ReaderTheme
    let provider: (any ReaderDataProvider)?
    let tint: Color
    let palette: ReaderPalette
    let revealed: Bool
    let onRetry: () -> Void

    var body: some View {
        ForEach(cards) { card in
            DpCardView(card: card, theme: theme, provider: provider,
                       tint: tint, palette: palette, onRetry: onRetry)
                .opacity(revealed ? 1 : 0)
                .scaleEffect(revealed ? 1 : 0.98)
                .animation(.easeOut(duration: 0.25), value: revealed)
        }
    }
}


/// 1.9.156：预加载后台保活——退出阅读器/切后台/锁屏时申请系统
/// 后台运行时间，预加载整窗跑完后释放。App 被系统杀掉时下次进书
/// 由 reader.pendingPreload 记录续跑。
@MainActor
final class PreloadBackgroundKeeper {
    static let shared = PreloadBackgroundKeeper()
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        guard taskID == .invalid else { return }
        taskID = UIApplication.shared.beginBackgroundTask(withName: "panghu-preload") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
        taskID = .invalid
    }
}
