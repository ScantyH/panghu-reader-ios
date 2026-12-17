import SwiftUI
import PhotosUI
import AVFoundation
import UIKit
import os

@MainActor
struct ReaderView: View {
    @State var book: Book
    let startChapter: Int?
    let startPosition: Int?
    let localBook: OfflineSearchBook?
    let localFileBook: LocalBook?
    @State var provider: (any ReaderDataProvider)?
    @State var loadedBookUrl = ""
    @State var loadedIndex: Int?
    @State var loadGeneration = 0
    @State var pendingChapter: ChapterLoadRequest?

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

    @EnvironmentObject var session: Session
    @Environment(\.dismiss) var dismiss
    /// 菜单落位：上滑退出走封面缩回同路径（readerOnClose），无注入时 dismiss。
    @Environment(\.readerOnClose) var readerOnClose
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.openURL) var openURL
    @Environment(\.colorScheme) var colorScheme

    @State var chapters: [Chapter] = []
    @State var index = 0
    @State var paragraphs: [String] = []
    @State var loading = true
    /// 1.9.94：本次 loading 对应的加载目标章（loadChapter/loadChapters
    /// 入口处写，见 loadingTarget 赋值点）。跨章加载时旧章是否 dim
    /// 就看它——目标章不是当前章时旧章保持全亮（见 isContentDimmed）。
    @State var loadingTarget: Int? = nil
    /// 1.9.94（问题 7 半透明冻住的根因）：loading 在任何章节加载期间都
    /// 为真，旧实现把整页（含气泡覆盖层）dim 到 0.35——跨章翻页等下一章
    /// 时，旧章在慢网络下半透明冻住数秒（1.9.93 录屏 f_100/f_110/f_131
    /// 整页发灰、气泡发白就是它）。
    /// 1.9.135：跨章加载改回轻 dim——loading 期间都 dim，但 opacity 只
    /// 到 0.9（见 body），点按上一章/下一章立刻有反馈，又不冻住观感。
    var isContentDimmed: Bool {
        loading
    }
    /// 1.9.90 评论动画展开：气泡/卡片按段落逐个淡入（缩放 0.6→1 + 透明度 0→1），
    /// 正文先出、评论后到；换章时由 applyContent 清掉。
    @State var revealedCommentParagraphs: Set<Int> = []
    @State var commentRevealGeneration = 0
    @State var commentRevealTask: Task<Void, Never>?
    @State var error: String?
    @State var showTOC = false
    @State var showSettings = false
    @State var showAppearance = false
    @State var styleRevision = 0
    @ObservedObject var customBackgrounds = ReaderBackgroundStore.shared
    /// 1.9.100（第 15 条第一刀）：自定义主题列表——改颜色直接进 palette，
    /// themeRaw 不变也照样重算（palette.signature 变了就重排）。
    @ObservedObject var customThemes = CustomReaderThemeStore.shared
    /// 四期 CSS 叠加层：改 CSS 立刻进 palette/config 指纹。
    @ObservedObject var themeOverlays = ReaderThemeOverlayStore.shared
    @AppStorage("reader.customBackground") var customBackground = ReaderSettingsDefaults.customBackground
    @State var sourceLines: [SourceLine] = []
    @State var currentLineURL = ""
    @State var lineNotice: String?
    @State var lastDPTap = Date.distantPast
    @State var showSearch = false
    @State var showSourceSwitch = false
    @State var sourceCandidates: [SwitchCandidate] = []
    @State var sourceLoading = false
    @State var showDpSheet = false
    @State var showAllCommentsSheet = false
    @State var showDiscussSheet = false
    @State var showNotes = false
    @State var showQuickNote = false
    @State var quickQuote = ""
    @State var syncBanner: String?
    @State var bannerTask: Task<Void, Never>?
    @State var dpMarkers: [DpMarker] = []
    /// sortedMarkers 的缓存盒子（PF-07）：盒子是引用类型，@State 只存引用，
    /// 缓存在结构体反复重建的 body 求值之间保持有效。
    @State var sortedMarkersBox = SortedMarkersBox()
    /// curlLayoutBody 的结果缓存盒子（PF-06）：盒子是引用类型，@State 只存引用。
    @State var layoutBodyCacheBox = LayoutBodyCacheBox()
    /// 当前章节正文的内容哈希（PF-06）：applyContent 时对原始正文算一次，
    /// 供分页正文缓存指纹用；正文只在 applyContent 里变，不用每次 body 求值重算。
    @State var layoutBodyParagraphsHash = ""
    /// 当前章节正文总字数（UTF-16 计，与 plainOffset 同系，PF-06）：
    /// applyContent 时算一次，progressFraction 不再每次全章 String.count 求和。
    @State var cachedTotalChars = 0
    @State var dpCards: [DpCard] = []
    @State var dpCardImages: [String: UIImage] = [:]
    @State var dpBubbleFrames: [Int: CGRect] = [:]
    @State var dpFocus: Int?
    @State var dpPanelTarget: DpMarker?
    @State var dpPanelQuote = ""
    @State var notice: String?
    @State var bookmarkedPages: Set<String> = []
    @State var showChrome = false
    @State var topParagraph = 0
    @State var restoreTarget: Int?
    /// 1.9.133 13b：回翻落章末的到达时间；评论后到时凭它判断用户是否
    /// 还停在章末（未再滚动），只补滚一次，随即清掉；换章由 applyContent 清掉。
    @State var endArrivalAt: Date?
    @State var saveTask: Task<Void, Never>?
    @State var preloadTask: Task<Void, Never>?
    /// 1.9.144 B：全缓存章预排版队列任务（独立于预加载管线）。
    @State var preLayoutTask: Task<Void, Never>?
    @State var preLayoutBookUrl: String?
    /// PF-01：预加载代次——正文 lane 完成时只有代次仍是最新才清句柄，
    /// 避免清掉后一次 startPreload 新建的任务句柄（PF-40 靠句柄是否为空
    /// 判断正文 lane 是否空闲）。
    @State var preloadGeneration = 0
    /// 1.9.135：预加载当前窗口——换章时 startPreload 只重算窗口写这里，
    /// 跑着的管线每做完一章就按最新窗口继续，不取消重跑；已完成章节的
    /// 材料已在盘上，不丢。
    @State var preloadTargets: [Int] = []
    /// 1.9.135：排版预热代次——点按换章与 loadChapter 入口各 +1；
    /// prewarmPreparedChapter 取图期间代次变了，本次预热作废，不上屏。
    @State var prewarmGeneration = 0
    /// 尺寸未到时不暂存排版材料：材料已落盘 + bundle 单一真相，
    /// 尺寸到达后按盘上数据包重放预热（replayPrewarmsFromCache）。
    /// PF-03：loadChapter 发起正文的同时并行发出的段评请求句柄；
    /// refreshParagraphComments 优先消费它，不再等正文回来才发段评。
    @State var dpFetchTask: Task<DpCommentsResult?, Error>?
    @State var dpFetchChapter = -1
    /// 四组并行（正文∥段评数∥热评批量∥本章说/作者说预留组）：
    /// loadChapter 开头与正文同发，单项失败留空、不阻塞整章。
    @State var hotPrefetchTask: Task<Void, Never>?
    @State var hotPrefetchChapter = -1
    @State var chapterInteractionTask: Task<Void, Never>?
    /// 作者说材料只存 commentBundlesByChapter 单一真相，
    /// 不再 chapterInteractionResult 单份暂存与 bundle 对照。
    /// 整章交付是固定口径，不再有「等齐/先上」总开关：
    /// 开着的组全部结算才交付，失败明确留空。
    /// 四组互动独立开关（孤岛四组口径，默认全开）：关 = 该组不拉、
    /// 不显示、不等待。markers=段评气泡，hot=神评卡，
    /// chapter=本章说 Top-3，author=作者说。
    @AppStorage("reader.interaction.markers") var interactionMarkers = ReaderSettingsDefaults.interactionMarkers
    @AppStorage("reader.interaction.hot") var interactionHot = ReaderSettingsDefaults.interactionHot
    @AppStorage("reader.interaction.chapter") var interactionChapter = ReaderSettingsDefaults.interactionChapter
    @AppStorage("reader.interaction.author") var interactionAuthor = ReaderSettingsDefaults.interactionAuthor
    /// 四组开关指纹：进排版/快照指纹，开关变化必重排且不串旧包。
    var interactionGateKey: String {
        "\(interactionMarkers)-\(interactionHot)-\(interactionChapter)-\(interactionAuthor)"
    }
    /// 取数门控统一口径：markers 是气泡/神评/本章说三组共同入参，
    /// 任一组开就要拉 markers（显示仍各认各的组）；discussions 是
    /// 神评与本章说共同数据，任一组开就要拉齐并计入整包齐判定，
    /// 只关神评、开本章说时 Top-3 不能靠缓存种子定稿。
    var needsMarkers: Bool {
        interactionMarkers || interactionHot || interactionChapter
    }
    var needsDiscussions: Bool {
        interactionHot || interactionChapter
    }
    /// 预载触发阈值实际值：封顶 75%（读到 75% 前备齐下一章
    /// 整包），存量 90% 按 75% 执行，设置页同步回写。
    var effectivePreloadThreshold: Double {
        min(preloadThreshold, ReaderDeliveryDefaults.preloadThresholdCap)
    }
    /// 关气泡开热评/本章说时 markers 最小化口径：只取段号/url/
    /// count 作热评入参；同包返回的 cards 不下载、不展示、
    /// 不进排版（loadDpCardImages/快照/预热均认气泡组门控），
    /// 面板预取与网页预热同样不发。后端段评接口不可拆分，
    /// 这是现有接口下最小请求面。
    var markersOnlyForHotOrChapter: Bool {
        !interactionMarkers && needsDiscussions
    }
    /// 评论材料按章暂存的单一真相：邻章/预加载提前拉到的材料
    /// （当前主要是作者说组，其余组落盘缓存+驻留 section 已有
    /// 真相，不在此重复存一份）只以 ChapterCommentBundle 表达，
    /// 不再有 authorNoteByChapter 等材料字典。晋升/交付时种子
    /// 进 live 态，无缝滚动流按章号取 bundle；驻留 section 同步
    /// applyBundle 同一份。换源时清空，防串书。
    @State var commentBundlesByChapter: [Int: ChapterCommentBundle] = [:]
    /// 优化2 作者说组失败登记（章号→原因）：失败只空作者说一块，
    /// 章末/讨论页显式提示+重试；成功或已有内容时清除。
    /// 换源清空、预加载窗口外淘汰，与 bundle 同口径防串章。
    @State var authorFetchErrorsByChapter: [Int: String] = [:]
    /// 作者说真拉取已结算的章（成功含真空/失败都算）：就绪判定
    /// 查此集，不再拿 bundle 有条目冒充——段评/热评先到建的
    /// bundle 条目曾误判作者说就绪、种子空交付后迟到被门挡。
    @State var authorSettledChapters: Set<Int> = []
    @State var authorRetryingChapters: Set<Int> = []
    /// 头像预取句柄：当前章与预加载分开存，抢占时只取消预加载那批，
    /// 不误杀当前章正在下的头像。
    @State var currentAvatarPrefetchHandle: AvatarImageStore.PrefetchHandle?
    @State var preloadAvatarPrefetchHandle: AvatarImageStore.PrefetchHandle?
    /// 上一份已交付的卷页排版（孤岛口径：body 只读缓存，未命中时
    /// 旧 layout 占位、后台算完再换，不在 body 现场分页）。
    /// 改外观/字号/旋转重排期间同样靠它占位，页不闪白。
    @State var lastCurlLayout: CurlChapterLayout?
    /// lastCurlLayout 属于哪一章（1.9.171）：晋升后旧章 layout
    /// 不许冒充新章页表，章号不一致只给邻章包/占位。
    @State var lastCurlLayoutChapter = -1
    /// lastCurlLayout 是按哪份排版快照排的（快照指纹，问题4）：
    /// 降级存邻章包时只有指纹与当前快照一致才带 snapshot 入盒，
    /// 防「快照已变、prepare 在途」时把旧页表配新快照存错包。
    @State var lastCurlLayoutSnapshotFingerprint = ""
    /// 晋升过户成功标记（问题4）：promoteSection 过户邻章包
    /// 快照/页表后记该章号，尾部不再 scheduleCurlLayoutPrepare
    /// 按 live 快照重排；每次晋升开头清零。
    @State var promotedFlowBundleChapter = -1
    /// 可见页所属章（1.9.180）：真实落页才更新；邻章占位
    /// 页不更新（问题2：标题/页码与可见正文同源同切，
    /// 晋升交付同帧才切到目标章）。
    @State var visibleChapterIndex = -1
    /// 后台排版准备的去重盒（引用类型，body 里只读/登记不写 @State）。
    @State var curlLayoutPrepareBox = CurlLayoutPrepareBox()
    /// 邻章排版包备齐计数：备包完成 bump，body 重求值把占位页换成真包。
    @State var flowBundleRevision = 0
    /// 二期 无缝接章（孤岛 reader.seamless）：滚动模式同一流跨章不断流，
    /// 默认开；关 = 回退旧换章模型，行为与改版前一致。
    @AppStorage("reader.seamless") var seamlessReading = ReaderSettingsDefaults.seamlessReading
    /// 二期 保留已读章节（孤岛 reader.keepReadSections）：已读 section
    /// 留在流里回看，默认开；关 = 只留当前章（+下一章预接）。
    @AppStorage("reader.keepReadSections") var keepReadSections = ReaderSettingsDefaults.keepReadSections
    /// 多章驻留窗口（当前章渲染用 live 态覆盖，其余用快照）。
    @State var sections: [ReaderSection] = []
    @State var sectionTasks: [Int: Task<Void, Never>] = [:]
    @State var sectionGeneration = 0
    /// 邻章正文已到手、评论未齐的早期快照（问题3/4）：
    /// 占位卡「先看正文」与总预算到点正文先上都发布这份，
    /// 装配任务继续后台补齐后合并发布，不整轮重拉。
    @State var sectionEarlySnapshots: [Int: ReaderSection] = [:]
    @State var sectionOffsetsBox = SectionOffsetsBox()
    /// 三期 分页真页流邻章排版包缓存盒（指纹命中复用，不逐帧重排邻章）。
    @State var flowLayoutBox = FlowLayoutBox()
    /// 卡图后台渲完待刷新登记：占位卡同高进流后图到只刷新一次；
    /// 在途排版/备包没收尾时先登记，收尾钩子再触发，不被去重吞掉。
    @State var cardArtRefreshBox = CardArtRefreshBox()
    /// prepend 锚点补偿：插入上一章前记下当前锚点段的屏内位置，
    /// 布局更新后按位移补偿 scrollPosition，视口不跳。
    @State var pendingPrependAnchor: ChapterAnchor?
    @State var pendingPrependOffset: CGFloat?
    @State var pendingPrependArmedAt = Date.distantPast
    /// 无缝流顶段更新节流（与单章 PF-36 同口径 100ms 合批）。
    @State var sectionTopThrottleDeadline = Date.distantPast
    @State var pendingSectionOffsets: [ChapterAnchor: CGFloat]?
    @State var sectionTopFlushTask: Task<Void, Never>?
    /// PF-27：段评刷新任务句柄，切章/重复触发时取消旧任务，
    /// 避免旧任务的 1.2s 等待空转。
    @State var dpRefreshTask: Task<Void, Never>?
    /// 段评/热评重试统一走 scheduleHotRetry（1/2/3 秒三档），
    /// 不再另设段评 30 秒单次重试旧链。
    /// 1.9.95：热评/本章说拉取失败后的 30 秒延迟重试（模板口径）——
    /// 每章 + 每份 marker 指纹最多一次；换章时取消、标记重置，不串章。
    /// 热评快速重试档位（1/2/3 秒三档真跑三次，attempt 统一管辖；
    /// 成功/换章清零，三档用完靠回前台/翻页低频兜底再触发）。
    /// 段评请求已完成且结果为空的章（真无段评）：与「markers 没拉到」
    /// 区分——未知不算齐、不定稿，真空才算 settled 不无限等待。
    /// markers 非空本身即已拉到，不必入集；换源/切线时清空防串身份。
    /// markers 真空确认计数：单次空成功不算真空（可能是一路空、
    /// 另一路 401/超时被上层吞成空），间隔 1 秒以上的两次空成功
    /// 才记 settled；失败/超时不计数、不置 settled。
    /// 非空缓存种子后台复核去重（书#章#身份）：同章一轮会话只
    /// 复核一次，失败清登记留重试；种子先上屏，复核结果并集。
    /// 段评权威刷新在途登记：热评权威写前等它落盘，保证
    /// saveDPAuthoritative 先、saveDiscussionsAuthoritative 后。
    /// 热评低频兜底（回前台/翻页）上次触发时间，节流防连翻连打。
    @State var hotFallbackLastAt = Date.distantPast
    /// 邻章 section 未齐后台补拉的上次触发时间（按章节流）。
    /// 滚动模式评论插入锚点（1.9.91 问题 3）：气泡/卡片在当前段上方插入时
    /// 会把正文往下顶；评论到达时记下顶段的屏内位置，布局更新后按位移量
    /// 补偿滚动，不顶走当前段。
    @State var scrollCommentAnchorParagraph: Int?
    @State var scrollCommentAnchorOffset: CGFloat?
    @State var scrollCommentAnchorArmedAt = Date.distantPast
    /// PF-08：卡片图批量下载任务句柄，切章时取消，半成品不回填旧章。
    @State var dpCardImagesTask: Task<Void, Never>?
    /// PF-08：预加载阶段下载失败的卡片图（key 为“章#src”），本章预热不再
    /// 反复请求；只约束预加载，当前章打开时 loadDpCardImages 仍会重试一次，
    /// 避免一次偶发失败让卡片永久缺席；换书时清空。
    @State var failedDpCardImages: Set<String> = []
    /// PF-40：本章已触发过章末前预取的章节号，避免同一章内反复触发；
    /// 切章时清掉（loadChapter 里 next != index 时重置）。
    @State var nextChapterPrefetchChapter = -1
    /// PF-05：开书时后台等待远端进度的纠偏任务句柄，退出阅读器时取消。
    @State var openProgressTask: Task<Void, Never>?
    @State var pollTask: Task<Void, Never>?
    @StateObject var tts = TTSController()
    @State var showTTS = false
    @State var stream = ProgressStream()
    @State var readSeconds = 0
    @State var pendingChapters = 0
    @State var boundaryLoadTarget: Int?
    @State var offsetsBox = OffsetsBox()
    @State var lastScrollY: CGFloat = 0
    @State var scrollDownAccum: CGFloat = 0
    @State var scrollUpAccum: CGFloat = 0
    @State var lastScrollAt = Date.distantPast
    /// 用户手动翻页时刻（问题1）：开章远程进度后台纠偏
    /// 只在用户还没手动翻页时执行，已开始读就不静默拽走
    /// （跨设备同步交给轮询/SSE 停手跟随）。
    @State var lastUserPageTurnAt = Date.distantPast
    /// 滚动顶段更新的节流窗口（PF-36）：onPreferenceChange 在滚动中高频触发，
    /// 顶段 @State 写入 100ms 合批一次；段落位置盒子（不参与渲染）仍每次都写。
    @State var topParagraphThrottleDeadline = Date.distantPast
    @State var pendingTopParagraphValues: [Int: CGFloat]?
    /// 节流器里攒着的那份快照是何时收到的：评论锚点只认装配之后的上报，
    /// 布局变化前上报、装配后才送达的旧快照不能消耗锚点（见 updateTopParagraph）。
    @State var pendingTopParagraphReceivedAt = Date.distantPast
    @State var topParagraphFlushTask: Task<Void, Never>?
    /// 本地最后一次保存进度的时间戳（毫秒，与 Progress.updatedAt 同单位）：
    /// 跨设备同步只跟随比它新的进度，旧进度不能把正在读的人拉走。
    @State var lastLocalSaveAtMs = 0
    /// 最后一次接受的远程同步进度的时间戳（毫秒）：已跟随过的进度不再重复跟随。
    @State var lastAcceptedAtMs = 0
    @State var loadingChapter = false
    @State var curlPageIndex = 0
    @State var curlViewSize: CGSize = .zero
    /// 1.9.106：阅读器真实视口尺寸（窗口宽高，由 onReaderSizeChange 记录）。
    /// 点按分区、翻页快照动画用它，不用 UIScreen.main.bounds——分屏时
    /// 屏幕宽 ≠ 窗口宽，分区会错位、快照会超宽。
    @State var readerViewportSize: CGSize = .zero
    /// 1.9.106：视口宽（分屏/旋转后的窗口宽），没量到时退回屏幕宽；iPhone
    /// 全屏下两者相等，行为不变。
    var readerViewportWidth: CGFloat {
        readerViewportSize.width > 1 ? readerViewportSize.width : UIScreen.main.bounds.width
    }
    @State var boundaryRequest = 0
    @State var cancelBoundaryRequest = 0
    /// 页面下标单一真相（1.9.180，孤岛口径）：正文页+本章说页
    /// 同在 layout.pages 一个数组里，翻页/页码/落点只认下标。
    /// 旧字符偏移锚点（curlTargetOffset/curlPageStartOffset/
    /// lastCurlChapter）已删——偏移含卡片标记、总长口径不一，
    /// 后段页被判过期后按段重算，正是本章说往回翻跳到中间页
    /// 的根因。锚点只记章+页下标+页数+页首段+距末页数，
    /// 重排恢复幂等：页数不变落原下标，页数变了按段/距末落。
    @State var curlAnchorChapter = -1
    @State var curlAnchorPage = 0
    @State var curlAnchorPageCount = 0
    @State var curlAnchorParagraph = 0
    @State var curlAnchorFromEnd = 0
    /// 锚点段内 UTF-16 偏移（长段跨页区分同段各页）。
    @State var curlAnchorCharOffset = 0
    /// 章作用域落点意图（唯一落点轨，问题4）：定型分页
    /// 后落点一次性消费，用户手动翻页/滚动也清除；评论
    /// 回填重排按页首锚点对齐，不再靠意图/双轨重演。
    @State var landingIntent: ReaderLandingIntent?
    /// 开章远程进度后台复核未结算：期间抑制自动保存，
    /// 防旧位置顶水位吞掉迟到的更新进度。
    @State var openProgressPending = false
    /// 尺寸变化/段评回填等重排计数：.task 靠它重新按页首锚点定位。
    @State var curlReflowRevision = 0
    /// 1.9.96：开章排版快照——开章时同步读盘上缓存拼出的一份评论/卡片
    /// 材料（段评标记/卡片、热评、Top-3 状态、卡片原图），只供分页器
    /// body 构建与 plainOffset 用。
    /// 评论组结算（齐或彻底失败）后经
    /// scheduleLayoutExtrasSnapshotRefresh 一次写回这份快照
    /// （见 refreshLayoutExtrasSnapshotIfChanged），不按时间
    /// 上限先上后补；滚动模式仍是 live 态，不走这里。
    /// 快照指纹变了 body 才重算（curlLayoutBody 的盒子 key），指纹不变不重排。
    @State var layoutExtrasSnapshot = LayoutExtrasSnapshot()
    /// 交付状态单一真相（见 ReaderDeliveryState）：等待相位、
    /// 整包交付章、交付种子与快照结算章只存这一份，不再
    /// 重排预算/种子暂存/快照刷新任务多份对照。整包章后台
    /// 静默刷新只合并 live/落盘，不再写快照重排顶走正在读
    /// 的页；未整包章组齐或彻底失败结算时只写一次快照。
    @State var deliveryState = ReaderDeliveryState()
    var wholeDeliveredChapter: Int {
        get { deliveryState.wholeChapter }
        nonmutating set { deliveryState.wholeChapter = newValue }
    }
    /// 1.9.91 纯正文分页：页码/页数只由正文与排版参数决定，段评/热评/卡片图
    /// 不再进指纹——评论到了不再触发 .task 重跑与分页器重建，页码不再乱跳。
    /// 与 layoutBodyFingerprint 同一份口径（正文哈希 + 尺寸 + 主题/字体）。
    var dpLayoutFingerprint: String {
        let config = curlLayoutConfig(title: chapterTitle)
        let size = curlLayoutSize(config: config)
        return layoutBodyFingerprint(size: size)
    }
    /// 外观面板打开时的排版参数快照 key；关闭时与当前 key 比较，没变就不重排。
    @State var appearanceKeySnapshot: String?
    /// 外观面板打开时的背景快照 key（TH-L1）：背景变化不影响排版几何，
    /// 单独记、单独比，避免“只换背景”被当成排版变化触发无谓重排，
    /// 也避免只换背景时被当成“没变化”漏记快照。
    @State var appearanceBackgroundSnapshot: String?
    /// 菜单落位：外观面板打开时的评论颜色指纹快照，只改色时靠它触发
    /// recolor（styleRevision 换 identity、布局缓存命中原地换色），不重排。
    @State var appearanceColorSnapshot: String?
    /// 外观面板打开时所在的段落，滚动模式改完外观后按它恢复位置。
    @State var appearanceScrollAnchor = 0
    /// 滚动模式 ScrollView 的精确滚动位置（内容坐标），随滚动实时更新（TH-M8）。
    @State var scrollPosition = ScrollPosition()
    /// 旋转恢复锚点（PF-37）：旋转前顶段 + 段内 UTF-16 偏移；布局就绪后一次
    /// ScrollPosition 替换恢复，不再定时器盲等。锚点过期（2s）则丢弃。
    @State var rotationAnchorParagraph: Int?
    @State var rotationAnchorUTF16Offset = 0
    @State var rotationAnchorArmedAt = Date.distantPast
    /// 待恢复的段落目标（PF-37）：目标段未布局时不盲等定时器，等
    /// onPreferenceChange 收到该段偏移后再一次定位；2s 过期兜底。
    @State var pendingRestoreTarget: Int?
    @State var pendingRestoreTargetArmedAt = Date.distantPast
    /// 最近一次旋转恢复已应用到的段落（PF-37）：偏好更新可能先于 onChange
    /// 到达，旋转锚点已被提前应用过；onChange 再看到同一目标时跳过段首
    /// 定位，不抵消段内偏移。2s 后过期，换章时清掉。
    @State var rotationAppliedParagraph: Int?
    @State var rotationAppliedAt = Date.distantPast
    /// 外观面板打开时的滚动位置快照；为 nil（从未滚动过）时退回段锚点恢复。
    @State var appearanceScrollPoint: CGPoint?
    /// 设置面板打开时「会影响排版几何的屏幕设置」快照 key（方向/状态栏）。
    @State var screenLayoutKeySnapshot: String?
    @State var chapterPage = 1
    /// 1.9.129：大标题首帧门控——chapterPage 初值就是 1，续读恢复到
    /// 非第 1 页时首帧会先闪一下大标题；只在 onPageChanged /
    /// syncCurlPage 第一次按实际落点页刷新后才允许按页码判断大标题；
    /// 换章时 loadChapter 复位（与 titleScrolledOut 同一处）。
    @State var titlePageSynced = false
    @State var chapterPageCount = 1
    @State var pageStarts: [Int] = []
    /// 1.9.129：恢复 1.9.95 的章节名 HUD 设置项（1.9.96 标题进流时删掉）。
    @AppStorage("reader.showChapterHUD") var showChapterHUD = ReaderSettingsDefaults.showChapterHUD
    @AppStorage("reader.chapterHUDAlign") var chapterHUDAlign = ReaderSettingsDefaults.chapterHUDAlign
    @AppStorage("reader.showPageHUD") var showPageHUD = ReaderSettingsDefaults.showPageHUD
    @AppStorage("reader.pageHUDAlign") var pageHUDAlign = ReaderSettingsDefaults.pageHUDAlign
    @AppStorage("reader.showPercentHUD") var showPercentHUD = ReaderSettingsDefaults.showPercentHUD
    @AppStorage("reader.percentHUDAlign") var percentHUDAlign = ReaderSettingsDefaults.percentHUDAlign
    /// 1.9.95：加载动画可配（第 9 条）——style pulse/none，size 0.5...2 倍，
    /// speed 0.25...3 倍；默认值就是现在的紫色三点脉冲，外观不变。
    @AppStorage("reader.loadingStyle") var loadingStyle = ReaderSettingsDefaults.loadingStyle
    @AppStorage("reader.loadingSize") var loadingSize = ReaderSettingsDefaults.loadingSize
    @AppStorage("reader.loadingSpeed") var loadingSpeed = ReaderSettingsDefaults.loadingSpeed
    /// 1.9.95：底部菜单可配（第 10 条）——每项单独开关，默认全开；
    /// 进度显示 book 全书 / chapter 本章 / hidden 隐藏，默认全书。
    @AppStorage("reader.menu.prevChapter") var menuShowPrevChapter = ReaderSettingsDefaults.menuShowPrevChapter
    @AppStorage("reader.menu.toc") var menuShowTOC = ReaderSettingsDefaults.menuShowTOC
    @AppStorage("reader.menu.appearance") var menuShowAppearance = ReaderSettingsDefaults.menuShowAppearance
    @AppStorage("reader.menu.settings") var menuShowSettings = ReaderSettingsDefaults.menuShowSettings
    @AppStorage("reader.menu.nextChapter") var menuShowNextChapter = ReaderSettingsDefaults.menuShowNextChapter
    @AppStorage("reader.menu.progressMode") var menuProgressMode = ReaderSettingsDefaults.menuProgressMode
    /// 菜单落位（设置→操作）：点击区域左/中/右动作 prev/next/menu/none，
    /// 默认与改版前一致（左上一页/中菜单/右下一页）；上滑退出默认关。
    @AppStorage("reader.tap.leftAction") var tapLeftAction = ReaderSettingsDefaults.tapLeftAction
    @AppStorage("reader.tap.centerAction") var tapCenterAction = ReaderSettingsDefaults.tapCenterAction
    @AppStorage("reader.tap.rightAction") var tapRightAction = ReaderSettingsDefaults.tapRightAction
    @AppStorage("reader.gesture.swipeUpExit") var swipeUpExit = ReaderSettingsDefaults.swipeUpExit
    /// 菜单落位（外观→段评气泡/热评卡）：与 ReaderCommentStyle 同 key。
    @AppStorage("reader.bubble.style") var bubbleStyle = ReaderSettingsDefaults.bubbleStyle
    @AppStorage("reader.bubble.numberMode") var bubbleNumberMode = ReaderSettingsDefaults.bubbleNumberMode
    @AppStorage("reader.bubble.heatMode") var bubbleHeatMode = ReaderSettingsDefaults.bubbleHeatMode
    @AppStorage("reader.bubble.heatThreshold") var bubbleHeatThreshold = ReaderSettingsDefaults.bubbleHeatThreshold
    @AppStorage("reader.bubble.followTheme") var bubbleFollowTheme = ReaderSettingsDefaults.bubbleFollowTheme
    @AppStorage("reader.hotTemplate.preset") var hotTemplatePreset = ReaderSettingsDefaults.hotTemplatePreset
    @AppStorage("reader.hotTemplate.customJSON") var hotTemplateCustomJSON = ReaderSettingsDefaults.hotTemplateCustomJSON

    var bubbleConfig: BubbleStyleConfig {
        BubbleStyleConfig(
            style: bubbleStyle, numberMode: bubbleNumberMode,
            heatMode: bubbleHeatMode, heatThreshold: bubbleHeatThreshold,
            followTheme: bubbleFollowTheme)
    }
    var hotTemplate: HotCardTemplate {
        HotCardTemplateStore.effective(
            presetID: hotTemplatePreset, customJSON: hotTemplateCustomJSON)
    }
    /// 评论外观尺寸指纹（气泡+模板尺寸字段）：进排版失效键。
    var commentSizeKey: String {
        bubbleConfig.sizeKey + ";" + hotTemplate.sizeKey
    }
    /// 评论外观颜色指纹：只改色走 recolor，不重排。
    var commentColorKey: String {
        bubbleConfig.colorKey + ";" + hotTemplate.fullKey + "|" + cssResolved.colorFingerprint
    }
    @State var showingCache = false
    /// 1.9.129：恢复 1.9.95 的浮层标题状态机（1.9.96 标题进流时删掉）。
    /// 滚动模式标题是否已滚出顶部（卷页模式不用它，看 chapterPage）。
    @State var titleScrolledOut = false
    /// 滚动恢复期间标题切换的暂缓窗口（问题 2-5）：restoreTarget /
    /// pendingRestoreTarget / 旋转锚点生效时，handleScroll 只记下最新 y，
    /// 不立即切换 titleScrolledOut；窗口结束后按最终 y 结算一次。
    @State var titleSwitchSuppressUntil = Date.distantPast
    @State var titleSettlePendingY: CGFloat?
    @State var titleSettleTask: Task<Void, Never>?
    /// 标题行显示用的章节名（问题 2-1）：nil 时跟随 chapterTitle；跨章卷页
    /// 等待期钉住旧章标题，loadChapter 换 index 时不立即跟随，只在
    /// onPageChanged 按实际落点页结算后才切到新章。
    @State var displayedChapterTitle: String?
    /// 标题行显示标题的不透明度（问题 2-3）：跨章卷页触发时先降到 0，
    /// 落点确认后再淡回 1；只作用在标题文字上，不碰返回箭头与控制条动画。
    @State var displayedTitleOpacity = 1.0
    @State var discussions: [ParagraphDiscussion] = []
    /// 评论组状态单一真相（见 ReaderCommentState）：以下同名
    /// 转发访问器只读写这一份，不再各存一份章号/档位/登记。
    @State var commentState = ReaderCommentState()
    var discussionsLoadedChapter: Int {
        get { commentState.loadedChapter }
        nonmutating set { commentState.loadedChapter = newValue }
    }
    var discussionsFetchedChapter: Int {
        get { commentState.fetchedChapter }
        nonmutating set { commentState.fetchedChapter = newValue }
    }
    var discussionsFetchingChapter: Int {
        get { commentState.fetchingChapter }
        nonmutating set { commentState.fetchingChapter = newValue }
    }
    var discussionsFetchFailedChapter: Int {
        get { commentState.fetchFailedChapter }
        nonmutating set { commentState.fetchFailedChapter = newValue }
    }
    var discussionsCompleteChapter: Int {
        get { commentState.completeChapter }
        nonmutating set { commentState.completeChapter = newValue }
    }
    var discussionsFailedParagraphs: [Int] {
        get { commentState.failedParagraphs }
        nonmutating set { commentState.failedParagraphs = newValue }
    }
    var discussionsMarkerFingerprint: String {
        get { commentState.markerFingerprint }
        nonmutating set { commentState.markerFingerprint = newValue }
    }
    var discussionsTask: Task<Void, Never>? {
        get { commentState.discussionsTask }
        nonmutating set { commentState.discussionsTask = newValue }
    }
    var discussionsGeneration: Int {
        get { commentState.discussionsGeneration }
        nonmutating set { commentState.discussionsGeneration = newValue }
    }
    var paragraphCommentsTask: Task<Void, Never>? {
        get { commentState.paragraphTask }
        nonmutating set { commentState.paragraphTask = newValue }
    }
    var paragraphCommentsGeneration: Int {
        get { commentState.paragraphGeneration }
        nonmutating set { commentState.paragraphGeneration = newValue }
    }
    var discussionsRetryTask: Task<Void, Never>? {
        get { commentState.retryTask }
        nonmutating set { commentState.retryTask = newValue }
    }
    var discussionsRetryDoneKey: String {
        get { commentState.retryDoneKey }
        nonmutating set { commentState.retryDoneKey = newValue }
    }
    var discussionsRetryAttempt: Int {
        get { commentState.retryAttempt }
        nonmutating set { commentState.retryAttempt = newValue }
    }
    var markersSettledChapters: Set<Int> {
        get { commentState.markersSettledChapters }
        nonmutating set { commentState.markersSettledChapters = newValue }
    }
    var markersEmptyStreak: [Int: Int] {
        get { commentState.markersEmptyStreak }
        nonmutating set { commentState.markersEmptyStreak = newValue }
    }
    var markersEmptyLastAt: [Int: Date] {
        get { commentState.markersEmptyLastAt }
        nonmutating set { commentState.markersEmptyLastAt = newValue }
    }
    var markersRevalidatedKeys: Set<String> {
        get { commentState.markersRevalidatedKeys }
        nonmutating set { commentState.markersRevalidatedKeys = newValue }
    }
    var markersRevalidateInFlightKeys: Set<String> {
        get { commentState.markersRevalidateInFlightKeys }
        nonmutating set { commentState.markersRevalidateInFlightKeys = newValue }
    }
    var discussionsRevalidatedKeys: Set<String> {
        get { commentState.discussionsRevalidatedKeys }
        nonmutating set { commentState.discussionsRevalidatedKeys = newValue }
    }
    var sectionMaterialRetryAt: [Int: Date] {
        get { commentState.sectionRetryAt }
        nonmutating set { commentState.sectionRetryAt = newValue }
    }
    /// 神评拉取进行中的章节：旧实现启动前就置 discussionsFetchedChapter，
    /// 它同时当“进行中”与“已成功”用，失败后本章内不再重试。拆开后，
    /// 成功拿到非空结果才置 fetched，失败记 failed，下次触发只重试一次（RC-L5）。
    /// Top-3 是否完整、失败段集合与当前 marker 指纹：部分失败不得冒充精确。
    @State var avatarRevision = 0
    @State var failedDpCardNamespaces: Set<String> = []

    @AppStorage("reader.fontSize") var fontSize = ReaderSettingsDefaults.fontSize
    @AppStorage("reader.lineHeight") var lineHeight = ReaderSettingsDefaults.lineHeight
    @AppStorage("reader.theme") var themeRaw = ReaderSettingsDefaults.themeRaw
    /// 1.9.129：夜间模式（开关在我的页-显示-主题，AppThemePickerView）。
    @AppStorage("app.nightModeForReader") var nightModeForReader = ReaderSettingsDefaults.nightModeForReader
    /// 1.9.133 第 1 条：夜间改读 app.appearance（dark 档，或 system 档+
    /// 系统深色）&& app.nightModeForReader；口径与 AppThemePickerView /
    /// PanghuReaderApp 的 isNightActive 一致。旧 app.nightMode 由
    /// PanghuReaderApp 启动时迁移为 dark 档后退役，这里不再读它。
    @AppStorage("app.appearance") var appearanceRaw = ReaderSettingsDefaults.appAppearanceRaw
    /// 夜间模式是否正作用在阅读器上：夜间档（或跟随系统且系统深色）生效，
    /// 且阅读器跟随开关开着。
    var nightModeActive: Bool {
        (appearanceRaw == "dark" || (appearanceRaw == "system" && colorScheme == .dark)) && nightModeForReader
    }

    /// 四期 CSS 叠加层解析（日夜单独样式：夜间生效且 separateNight 时
    /// 用夜间 CSS，否则日间 CSS + @dark 块）。CSS 出错回退底座。
    var cssResolved: ReaderCSSResolved {
        themeOverlays.resolved(themeRaw: themeRaw, dark: nightModeActive || effectiveIsDark)
    }
    var cssDark: Bool { nightModeActive || effectiveIsDark }
    /// 标题 CSS 上下文（整体/.text/伪元素/::match 共用）。
    var titleCSSContext: ReaderCSSContext {
        ReaderCSSContext(
            text: titleForDisplay,
            count: sortedMarkers.first(where: { $0.paragraph == -1 })?.count ?? 0,
            dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            pageMode: turnMode)
    }
    /// 标题 CSS 求值（整体 + .text 部分，.text 优先）。
    var titleCSSStyle: ReaderCSSStyle {
        let context = titleCSSContext
        var merged = cssResolved.title.resolve(part: nil, context: context, baseFontSize: fontSize)
        let textPart = cssResolved.title.resolve(part: "text", context: context, baseFontSize: fontSize)
        for (key, value) in textPart.values { merged.values[key] = value }
        return merged
    }
    /// 标题 ::match 是否实际命中：命中时高亮标题由
    /// ReaderCSSTitleAdvancedView 绘制，原标题行文字置空防重影。
    var titleHasMatch: Bool {
        cssResolved.title.hasMatchRules
            && !cssResolved.title.matchStyles(
                basePart: nil, context: titleCSSContext,
                baseFontSize: fontSize).isEmpty
    }
    /// 标题伪元素图片行高：有图才预留（样式 height 或默认 48，
    /// 失败占位同高不改页码）；无图为 0，预留与旧版一致。
    var titlePseudoImageHeight: CGFloat {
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
    var titleDisplayText: String {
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
    @AppStorage("reader.turnMode") var turnMode = ReaderSettingsDefaults.turnMode
    @AppStorage("reader.turnModeVersion") var turnModeVersion = 0
    /// 需求 4：默认主题/字体改过一次；只迁移仍停留在旧默认值（米黄/系统字体）
    /// 的设备，明确选过其他主题/字体的不动。
    @AppStorage("reader.appearanceDefaultVersion") var appearanceDefaultVersion = 0
    @AppStorage("reader.firstLineIndent") var firstLineIndent = ReaderSettingsDefaults.firstLineIndent
    @AppStorage("reader.textAlignment") var textAlignment = ReaderSettingsDefaults.textAlignment
    @AppStorage("reader.titleScale") var titleScale = ReaderSettingsDefaults.titleScale
    @AppStorage("reader.fontName") var fontName = ReaderSettingsDefaults.fontName

    var pageMode: Bool { turnMode != "scroll" }
    @AppStorage("reader.convert") var convertMode = ReaderSettingsDefaults.convertMode
    @AppStorage("reader.paragraphSpacing") var paragraphSpacing = ReaderSettingsDefaults.paragraphSpacing
    @AppStorage("reader.letterSpacing") var letterSpacing = ReaderSettingsDefaults.letterSpacing
    @AppStorage("reader.leftPadding") var leftPadding = ReaderSettingsDefaults.leftPadding
    @AppStorage("reader.rightPadding") var rightPadding = ReaderSettingsDefaults.rightPadding
    @AppStorage("reader.topPadding") var topPadding = ReaderSettingsDefaults.topPadding
    @AppStorage("reader.bottomPadding") var bottomPadding = ReaderSettingsDefaults.bottomPadding
    @AppStorage("reader.preloadCount") var preloadCount = ReaderSettingsDefaults.preloadCount
    @AppStorage("reader.preloadCountVersion") var preloadCountVersion = 0
    /// 1.9.114：预载触发阈值——读到本章该比例时触发预载管线补位
    /// （默认 75%，50% / 75% / 90% 三档）。只影响触发时机，不影响预载
    /// 章数与顺序；开章那一轮与“缓存后 20 章”手动触发不受阈值影响。
    @AppStorage("reader.preloadThreshold") var preloadThreshold = ReaderSettingsDefaults.preloadThreshold

    // MARK: - 屏幕设置（对应设置 → 屏幕）
    @AppStorage("reader.screen.orientation") var screenOrientation = ReaderSettingsDefaults.screenOrientationRaw
    /// 需求 2：背景图平均色在后台算好后 bump 一次，触发 body 重算，
    /// 滚动模式的真玻璃与下次排版的位图卡片即用取样色；该值本身不参与显示。
    @State var glassTintRevision = 0
    @AppStorage("reader.screen.keepAwake") var keepScreenAwake = ReaderSettingsDefaults.screenKeepAwake
    @AppStorage("reader.screen.hideHomeIndicator") var hideReaderHomeIndicator = ReaderSettingsDefaults.screenHideHomeIndicator
    @AppStorage("reader.screen.hideStatusBar") var hideReaderStatusBar = ReaderSettingsDefaults.screenHideStatusBar
    @AppStorage("reader.screen.showBrightness") var showBrightnessControl = ReaderSettingsDefaults.screenShowBrightnessControl
    @AppStorage("reader.screen.followSystemBrightness") var followSystemBrightness = ReaderSettingsDefaults.screenFollowSystemBrightness
    @AppStorage("reader.screen.brightness") var readerBrightness = ReaderSettingsDefaults.readerBrightness
    @State var systemBrightness: Double?

    /// 1.9.100：当前自定义主题（themeRaw = "custom:<id>" 时才有），
    /// 被删了返回 nil，theme 回落淡紫（见下）。
    var customTheme: CustomReaderTheme? {
        guard let id = CustomReaderThemeStore.id(from: themeRaw) else { return nil }
        return customThemes.theme(id: id)
    }

    /// 自定义主题没有背景图：来源成品主题的纹理不带过来，只带六个颜色。
    /// 1.9.129：夜间模式跟随时也不带背景图（纯黑底）。
    var effectiveBackgroundImageName: String? {
        nightModeActive ? nil : (customTheme == nil ? theme.backgroundImage : nil)
    }

    /// 自定义主题的底色 / 字色 / 明暗 / hex：没自定义主题时就是成品主题的值。
    /// 1.9.129：夜间模式跟随时一律按“夜间”（.dark）取值，背景图也不带过来。
    var effectiveBackground: Color {
        nightModeActive ? ReaderTheme.dark.background : (customTheme?.backgroundColor ?? theme.background)
    }

    var effectiveText: Color {
        nightModeActive ? ReaderTheme.dark.text : (customTheme?.textColor ?? theme.text)
    }

    var effectiveTintBaseColor: Color {
        nightModeActive ? ReaderTheme.dark.tintBaseColor : (customTheme?.backgroundColor ?? theme.tintBaseColor)
    }

    var effectiveIsDark: Bool {
        nightModeActive ? true : (customTheme?.isDark ?? theme.isDark)
    }

    var effectiveHex: String {
        customTheme?.background ?? theme.hex
    }

    var theme: ReaderTheme {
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
    static var loggedInvalidThemeRaws: Set<String> = []

    static func logInvalidThemeRaw(_ raw: String) {
        guard !loggedInvalidThemeRaws.contains(raw) else { return }
        loggedInvalidThemeRaws.insert(raw)
        os_log("非法的 reader.theme 值 %{public}@，已回落到淡紫", log: .default, type: .error, raw)
    }

    /// 段评气泡数字：>99 显示 99+（需求 4，三处气泡共用；链接里的原始
    /// count 与 marker.count 本身不变，只改显示）。
    static func dpCountText(_ count: Int) -> String {
        BubbleStyleConfig.current().label(count: count)
    }
    var chapterTitle: String {
        chapters.indices.contains(index) ? chapters[index].title : book.durChapterTitle
    }

    /// 标题行实际显示的章节名（问题2 同源同切）：只认
    /// 当前可见正文所属章——等待交付/邻章占位期正文仍是
    /// 旧章，顶部标题就停旧章，目标章名只在中间占位卡/
    /// 占位页明示；交付同帧 index 切换后才切新章标题。
    /// 不再等待期先切目标章（标题新章+正文旧章末页错位）。
    var titleForDisplay: String {
        displayedChapterTitle ?? chapterTitle
    }

    /// 段评标记去重并按段落顺序排好，气泡/章末/全部段评都用它，避免重复段落导致顺序乱。
    /// PF-07：结果缓存进盒子——dpMarkers 只在段评回包/清章时变，访问却极频
    ///（curlLayoutBody、plainOffset 每段一次）。盒子用数组 == 做失效判断
    ///（DpMarker 是 Hashable，逐元素比较 O(M) 且常量极小），命中直接返回，
    /// 不再每访问一次就重建 dict + 线性扫 + 排序。
    var sortedMarkers: [DpMarker] { sortedMarkersBox.markers(for: dpMarkers) }

    /// 段号 → marker / 卡片组 / 讨论：每轮循环只建一次、循环内 O(1) 查（PF-07）。
    /// 注意它们是计算属性，每次访问都重建——调用方每轮只取一次，不要每段取一次。
    var markerByParagraph: [Int: DpMarker] {
        // sortedMarkers 已规范化；这里仍用合并构建防御任何旧缓存/异常入口，
        // 绝不因重复段号在 Dictionary(uniqueKeysWithValues:) 里 trap。
        Dictionary(
            DpMarker.normalized(sortedMarkers).map { ($0.paragraph, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }
    var cardsByParagraph: [Int: [DpCard]] {
        Dictionary(grouping: DpCard.normalized(dpCards), by: \.paragraph)
    }
    var discussionByParagraph: [Int: ParagraphDiscussion] {
        Dictionary(
            ParagraphDiscussion.normalized(discussions).map { ($0.marker.paragraph, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }
    var progressFraction: Double {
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
                    subtitle: chapters.isEmpty ? chapterTitle : "\(showingCache ? "离线 · " : "")\(titleForDisplay) · \(index + 1)/\(chapters.count)",
                    palette: palette,
                    // 优化6：书源不支持段评/本章说时入口也保留，
                    // 点开是「该书源不支持」说明页，不无声消失
                    // （卷页章末不排说明卡，靠入口+说明页覆盖）。
                    showDpEntry: interactionMarkers && (provider?.hasNativeComments == true || !dpMarkers.isEmpty || !dpCards.isEmpty || discussionsFetchFailedChapter == index || provider?.commentCapabilityState == .unsupported),
                    showDiscussEntry: interactionChapter && (!dpMarkers.isEmpty || !dpCards.isEmpty || discussionsFetchFailedChapter == index || provider?.commentCapabilityState == .unsupported),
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
                    onOpenWeb: { openWebReader() },
                    onBack: deliveryState.waiting == nil
                        && deliveryState.failed == nil ? nil : {
                        cancelDeliveryWaiting()
                        if let readerOnClose { readerOnClose() }
                        else { dismiss() }
                    }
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
                    titleMarker: interactionMarkers && deliveryState.waiting == nil ? sortedMarkers.first(where: { $0.paragraph == -1 }) : nil,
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

            // 等待/失败占位（问题1/3/4）：中间三点 + 目标章名
            // + 状态，返回书架/上一章常驻，正文到手先看正文，
            // 总预算超时/失败转终态卡给重试，不空白假死、不
            // 困人；卡外点按不挡菜单/切章（新请求抢占旧等待）。
            if deliveryState.waiting != nil || deliveryState.failed != nil {
                let waiting = deliveryState.waiting
                let failed = deliveryState.failed
                let targetChapter = waiting?.chapter ?? failed?.chapter ?? index
                ReaderDeliveryPlaceholderView(
                    title: waiting?.title ?? failed?.title ?? "",
                    status: waiting?.status ?? failed?.message ?? "",
                    tint: palette.text.opacity(0.5),
                    textColor: palette.text,
                    secondaryColor: palette.secondaryText,
                    loadingSize: loadingSize,
                    loadingSpeed: loadingSpeed,
                    loadingStyle: loadingStyle,
                    canShowTextEarly: waiting != nil
                        && deliveryState.textReadyChapter == targetChapter,
                    onBack: {
                        cancelDeliveryWaiting()
                        if let readerOnClose { readerOnClose() }
                        else { dismiss() }
                    },
                    onPrevChapter: targetChapter > 0 ? {
                        cancelDeliveryWaiting()
                        Task { await loadChapter(targetChapter - 1, startAtEnd: true) }
                    } : nil,
                    onRetry: failed == nil ? nil : {
                        Task { await loadChapter(targetChapter) }
                    },
                    onShowTextEarly: { requestEarlyText() }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(2)
                // 等待期返回箭头常显：不随标题淡出、44pt 热区，
                // 任意时刻可返回书架（取消等待真停重试）。
                // 菜单打开时顶栏已有返回箭头，不重复叠。
                if !showChrome {
                    Button {
                        cancelDeliveryWaiting()
                        if let readerOnClose { readerOnClose() }
                        else { dismiss() }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(palette.text.opacity(0.85))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .topLeading)
                    .safeAreaPadding(.top, 2)
                    .padding(.leading, 4)
                    .zIndex(4)
                }
            }
            if let error, paragraphs.isEmpty, deliveryState.failed == nil {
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
            // 退出真停本轮交付/重试：代次+1 使在途等待与
            // 预取完成合并全部失效，不在书架后台复活重试。
            loadGeneration += 1
            pendingChapter = nil
            discussionsTask?.cancel()
            paragraphCommentsTask?.cancel()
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
            authorNote: interactionAuthor ? storedAuthorResult(chapter: index)?.authorNote : nil,
            authorNoteComments: interactionAuthor
                ? (storedAuthorResult(chapter: index)?.authorNoteComments?.comments ?? []) : [],
            authorError: interactionAuthor
                ? authorFetchErrorsByChapter[index] : nil,
            authorRetrying: authorRetryingChapters.contains(index),
            markersFetchFailed: discussionsFetchFailedChapter == index
                && sortedMarkers.isEmpty
                && !markersSettledChapters.contains(index),
            css: cssResolved, cssDark: cssDark,
            dpFocus: dpFocus,
            dpPanelQuote: dpPanelQuote,
            topParagraph: topParagraph,
            quickQuote: quickQuote,
            onRefreshTOC: { await refreshTOCUserInitiated() },
            onSelectChapter: { target in Task { await loadChapter(target) } },
            onApplyScreenSettings: { applyScreenSettingsFromPanel() },
            onApplyAppearance: { applyAppearanceIfChanged() },
            onSearchSelect: { jumpToParagraphAnchor($0) },
            onSelectSource: { candidate in Task { await switchTo(candidate) } },
            onRetryDiscuss: { fetchChapterComments(sortedMarkers, force: true) },
            onRetryAuthor: { retryAuthorNote(chapter: index) },
            onRetryMarkers: { refreshParagraphComments(forceRefresh: true) }
        ))
        .onChange(of: tts.currentParagraphIndex) { _, target in
            // 跟读：读到哪段，阅读器就跟到哪段。scroll 模式走 onChange 里的
            // scrollTo，卷页模式走 landingIntent 锚点落页，两边同一口。
            guard tts.speaking, tts.followReading, let target else { return }
            jumpToParagraphAnchor(target)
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
    func ensureProvider() {
        guard provider == nil else { return }
        if let localFileBook {
            let local = LocalFileReaderDataProvider(localBook: localFileBook)
            provider = local
            book = local.book
        } else if let localBook {
            let local = LocalReaderDataProvider(localBook: localBook)
            provider = local
            book = local.book
        } else if book.bookUrl.hasPrefix("cay://"),
                  let cay = CaySourceStore.shared.provider(for: book) {
            // Cay Source v1 书源：数据走 CayReaderDataProvider，其余 UI 完全复用本视图。
            provider = cay
            book = cay.book
        } else if let client = session.client {
            provider = BackendReaderDataProvider(book: book, client: client)
        }
    }

    // MARK: - 屏幕设置

    func applyScreenSettings() {
        ReaderScreenController.shared.applyOrientation(screenOrientation)
        ReaderScreenController.shared.setHomeIndicator(hidden: hideReaderHomeIndicator)
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        applyScreenBrightness()
    }

    /// 屏幕设置里真正会影响排版几何的只有两项：屏幕方向（窗口尺寸变）和
    /// 状态栏显隐（状态栏占安全区顶部，分页的 topInset 取 max(上边距, 安全区顶部)）。
    /// 常亮、小横条、亮度都不参与正文排版，不纳入这个 key。
    var screenLayoutKey: String {
        "\(screenOrientation)|\(hideReaderStatusBar)"
    }

    /// 设置面板的生效入口：面板内点「完成」先走 onApply、下滑关闭只走 onDismiss，
    /// 两处都调这里，靠快照 key 去重，同一组设置只重排一次。
    /// 屏幕设置本身每次都应用（方向/小横条/亮度，幂等无副作用）；
    /// 只有方向/状态栏变了才重建分页器并按页首锚点恢复，其余情况关面板位置不动。
    func applyScreenSettingsFromPanel() {
        applyScreenSettings()
        let key = screenLayoutKey
        guard key != screenLayoutKeySnapshot else { return }
        screenLayoutKeySnapshot = key
        styleRevision += 1
        curlLayoutPrepareBox.attemptedKey = nil
        refreshPageStats()
        scheduleCurlLayoutPrepare()
        curlReflowRevision += 1
    }

    func applyScreenBrightness() {
        if showBrightnessControl, !followSystemBrightness {
            if systemBrightness == nil { systemBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = CGFloat(min(1, max(0.01, readerBrightness)))
        } else if let original = systemBrightness {
            UIScreen.main.brightness = original
            systemBrightness = nil
        }
    }

    func restoreScreenSettings() {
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
    func curlLayoutConfig(title: String) -> CurlPageConfig {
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
    func curlLayoutSize(config: CurlPageConfig) -> CGSize {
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
    /// 排版快照（layoutExtrasSnapshot）；评论组结算后一次写回快照
    /// （refreshLayoutExtrasSnapshotIfChanged），指纹变了才重算一次。
    /// PF-06：结果缓存——指纹命中时直接返回，不再逐段拼全文、逐 UTF-16
    /// 建 paragraphMap；指纹见 layoutBodyFingerprint。
    /// textHash 随正文只算一次，供分页键复用（PF-39），不再每次全文 SHA-256。
    /// 盒子 key = 纯正文指纹 + 快照指纹：同章重开、盘上评论变了也要按
    /// 新快照重排；只用纯正文指纹会命中旧 body（旧卡片/旧 Top-3）。
    /// body 拼装结果的类型别名（peek 与 async 构建共用）。
    typealias CurlLayoutBody = (text: String, paragraphMap: [Int], cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, textHash: String)

    /// 只读 peek（阶段2，孤岛口径）：body 求值/plainOffset/页码统计
    /// 只查已拼好的 body 缓存，未命中返回 nil 占位/近似，绝不在
    /// body 里同步拼全文、渲卡。拼装只发生在交付/备包的 async 路径。
    func cachedCurlLayoutBody(size: CGSize) -> CurlLayoutBody? {
        let key = layoutBodyFingerprint(size: size) + "|" + layoutExtrasSnapshotFingerprint
        guard layoutBodyCacheBox.key == key else { return nil }
        return layoutBodyCacheBox.body
    }

    /// async 拼 body（交付/备包任务里跑）：逐卡预渲并 yield 让帧
    /// （见 buildChapterLayoutBodyAsync），拼好填盒子供 body 只读。
    /// 期间章节/快照变了不写盒子，防旧 body 顶掉新章缓存。
    func curlLayoutBodyAsync(size: CGSize) async -> CurlLayoutBody {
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
    func curlLayoutPrepareKey(size: CGSize) -> String {
        [book.bookUrl, String(index), layoutBodyFingerprint(size: size),
         layoutExtrasSnapshotFingerprint, interactionGateKey,
         String(styleRevision)].joined(separator: "|")
    }

    /// body 未命中时触发后台准备（只登记盒子 + 起任务，不写 @State，
    /// 可在 body 求值里调用）：拼 body/渲卡逐卡 yield、分页走
    /// layoutOffMain 后台串行队列，算完 prepareCurrentChapterLayout
    /// 写 lastCurlLayout 并 bump reflow，body 下一帧命中缓存换真包。
    /// 同 key 已试过且仍未命中（异常兜底）不再连环触发，等指纹变化。
    func scheduleCurlLayoutPrepare() {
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
    func prepareCurrentChapterLayout() async {
        guard turnMode != "scroll", !paragraphs.isEmpty,
              curlViewSize.width > 1, curlViewSize.height > 1 else { return }
        let chapter = index
        let bookUrl = book.bookUrl
        let baseConfig = curlLayoutConfig(title: chapterTitle)
        let size = curlLayoutSize(config: baseConfig)
        // 快照指纹拼 body 前捕获：async 期间快照变了也不把
        // 旧页表配新指纹（降级存包错配防线）。
        let snapshotFingerprintAtStart = layoutExtrasSnapshotFingerprint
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
        lastCurlLayoutSnapshotFingerprint = snapshotFingerprintAtStart
        pageStarts = layout.pages.map(\.start)
        chapterPageCount = max(1, layout.pages.count)
        chapterPage = min(chapterPage, chapterPageCount)
        curlReflowRevision += 1
        // 当前章首帧排版就绪后再备邻章整包，不抢首帧 CPU。
        startPreload(after: chapter)
    }

    /// 四组开关变化的生效入口：快照按新门控重拼（绕过整包冻结，
    /// 关掉的组立刻消失）、后台重排、页码统计刷新；新打开的组
    /// 立刻补拉（段评回填/热评/作者说各走自己的组）。
    func handleInteractionGateChange() {
        // 开关变化是新一轮交付：清整包/结算标记，新开的组
        // 补齐后能写一次快照，不被旧结算挡住。
        wholeDeliveredChapter = -1
        deliveryState.snapshotSettledChapter = -1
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
    func shouldShowHot(paragraph: Int, cards: [DpCard], hot: DpComment?) -> Bool {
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
    func isChapterDiscussionCard(_ card: DpCard) -> Bool {
        if card.alt.localizedCaseInsensitiveContains("本章讨论") { return true }
        let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
        return DpCardImageStore.shared.isChapterDiscussionCard(namespace: namespace) ?? false
    }

    /// 去掉章节级讨论图卡后的段卡片：滚动模式段后图卡/热评卡共用同一口径；
    /// shouldShowHot 也必须传过滤后的卡片，否则只剩章节卡的段会被当成
    /// “有图卡兜底”，本地热评卡出不来。
    func visibleCards(for paragraph: Int, from cards: [DpCard]? = nil) -> [DpCard] {
        let all = cards ?? (cardsByParagraph[paragraph] ?? [])
        return all.filter { !isChapterDiscussionCard($0) }
    }

    func layoutBodyFingerprint(size: CGSize) -> String {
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
        parts.append(contentsOf: layoutGeometryParts(size: size))
        return ReaderArtIdentity.hash(parts)
    }

    /// 排版几何指纹部件（问题4）：只含尺寸/字号/行距/字体/
    /// 间距/scale/气泡模板尺寸/CSS 几何/四组开关，不含当前章
    /// 正文哈希/章号/标题。layoutBodyFingerprint 原样拼接
    /// （输出逐字不变）；邻章包指纹只认几何，晋升换章后回翻
    /// 包不因当前章变了被误杀重备、页表不换。
    func layoutGeometryParts(size: CGSize) -> [String] {
        var parts: [String] = []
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
        return parts
    }

    /// 当前章 Top-3 的讨论完成度：滚动/卷页/空态共用同一口径。
    var currentTop3State: Top3DiscussionState {
        Top3DiscussionState(
            complete: discussionsCompleteChapter == index,
            failedParagraphs: discussionsFailedParagraphs,
            fetchFailed: discussionsFetchFailedChapter == index,
            // 问题7：有标记/热评材料即按支持显示，静态
            // 误判不支持不压卡；无材料不支持仍不显示卡。
            unsupported: provider?.commentCapabilityState == .unsupported
                && dpMarkers.isEmpty
                && layoutExtrasSnapshot.top3Markers.isEmpty
                && discussions.isEmpty
        )
    }

    /// 本章说 Top-3：拍平全部 discussions（含标题段、纯图片/纯音频/空正文），
    /// 按 agree 倒序取前 3——与 ChapterCommentsSection.items 同一口径。
    func top3Items(discussions: [ParagraphDiscussion]) -> [(marker: DpMarker, comment: DpComment)] {
        // 本章说独立组派生收敛到 bundle 一处，不再另算一份。
        ChapterCommentBundle(chapter: index, discussions: discussions).top3Items
    }

    /// 排版快照指纹：决定 body 的快照输入（标记、卡片、热评内容、Top-3
    /// 状态、已就绪的卡片原图）。同章重开、盘上评论变了也要按新快照
    /// 重排，所以 curlLayoutBody 的盒子 key 要加这一份；评论到达不改
    /// 快照，到达本身不触发重算（第 4 条）。头像就绪与否不进指纹——
    /// 头像到了不重排，位图仍用占位头像，下次开章再换（与模板口径一致）。
    var layoutExtrasSnapshotFingerprint: String {
        snapshotFingerprint(of: layoutExtrasSnapshot)
    }

    /// 排版快照指纹：决定 body 的快照输入（标记、卡片、热评内容、Top-3
    /// 状态、已就绪的卡片原图）。同章重开、盘上评论变了也要按新快照
    /// 重排，所以 curlLayoutBody 的盒子 key 要加这一份；1.9.135 起评论到达
    /// 也会写回快照（refreshLayoutExtrasSnapshotIfChanged），到达本身
    /// 只在指纹变了时触发一次重算（第 6 条）。头像就绪与否不进指纹——
    /// 头像到了不重排，位图仍用占位头像，下次开章再换（与模板口径一致）。
    func snapshotFingerprint(of snap: LayoutExtrasSnapshot) -> String {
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

    var cardArtFill: Color { hotTemplate.backgroundColor(palette: palette) }

    /// 卡图缓存 peek（目标2）：只查后台渲染器内存层，命中贴图、
    /// 未命中返回 nil 由占位/后台渲处理；主线程不再 ImageRenderer
    /// 现渲、也不再同步读盘解码 PNG（盘命中由后台 image() 载入内存）。
    func cachedArtImage(key: String) -> UIImage? {
        ReaderCardBitmapRenderer.memoryCachedImage(
            key: key, scale: UIScreen.main.scale)
    }

    func artKey(_ fields: [String], width: CGFloat) -> String {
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
        // artv11：用户名弹性截断、三点脉冲动图、胶囊 continuous，旧 artv10
        // 位图高度/像素与新 spec 可能差几 pt，升版失效旧图，
        // 占位同高换真图不改页数。
        // artv12：卷页卡等效玻璃模拟（半透明霜面+glassTint 罩色+
        // 镜面高光/内描边），几何不变、像素变，升版失效旧实色图。
        return "artv13|" + ReaderArtIdentity.hash(parts)
    }

    func avatarToken(for comment: DpComment) -> String {
        guard let provider, !comment.avatar.isEmpty,
              let url = provider.mediaURL(comment.avatar) else { return "none" }
        return AvatarImageStore.shared.image(for: url) == nil
            ? "missing:\(AvatarImageStore.token(for: url))"
            : "ready:\(AvatarImageStore.token(for: url))"
    }

    /// 卡片原图就绪状态：images 是调用方传入的已就绪原图集（快照或
    /// 预热数据），不是 live 态——排版只认这一份。
    func cardImageToken(_ card: DpCard, images: [String: UIImage]) -> String {
        let namespace = DpCardImageLoader.namespace(card: card, provider: provider)
        if images[card.src] != nil { return "ready:\(namespace)" }
        if failedDpCardNamespaces.contains(namespace) { return "failed:\(namespace)" }
        return "pending:\(namespace)"
    }

    // MARK: 卡图 key/spec 共用（后台渲与 cacheOnly 贴图同一口径）

    func godArtKey(_ comment: DpComment, width: CGFloat) -> String {
        artKey([
            ReaderArtIdentity.comment(comment, avatarToken: avatarToken(for: comment))
        ], width: width)
    }

    func godCardJob(
        _ comment: DpComment, width: CGFloat
    ) -> (key: String, job: ReaderCardBitmapRenderer.Job) {
        (godArtKey(comment, width: width),
         .god(ReaderCardBitmapRenderer.godSpec(
            comment: comment, theme: theme, width: width,
            fill: cardArtFill, palette: palette,
            avatarImage: cachedAvatarImage(for: comment),
            template: hotTemplate, css: cssResolved,
            cssDark: cssDark, cssPageMode: turnMode)))
    }

    func inlineArtKey(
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

    func inlineCardJob(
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
    func top3Signature(discussions: [ParagraphDiscussion]) -> String {
        ReaderArtIdentity.hash(top3Items(discussions: discussions).map {
            "\($0.marker.paragraph)|" + ReaderArtIdentity.comment(
                $0.comment, avatarToken: avatarToken(for: $0.comment)
            )
        })
    }

    func top3ArtKey(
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

    func top3CardJob(
        discussions: [ParagraphDiscussion], markers: [DpMarker],
        width: CGFloat, chapter: Int, state: Top3DiscussionState
    ) -> (key: String, job: ReaderCardBitmapRenderer.Job)? {
        // markers 整组失败也出章末失败卡，不静默留空。书源不支持
        // 段评/本章说时主人定案直接不显示本章说卡（问题5），不造占位卡。
        guard width > 0, !state.unsupported,
              !markers.isEmpty || state.fetchFailed else { return nil }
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
                    cssDark: cssDark, cssPageMode: turnMode)))
    }

    /// cacheOnly 贴图：只查内存，未命中 nil（占位/后台渲另走）。
    func inlineDpCardImage(_ cards: [DpCard], width: CGFloat, images: [String: UIImage]) -> UIImage? {
        let normalized = DpCard.normalized(cards)
        guard width > 0, !normalized.isEmpty,
              normalized.allSatisfy({ images[$0.src] != nil }) else { return nil }
        return cachedArtImage(
            key: inlineArtKey(normalized, width: width, images: images))
    }

    func godCommentImage(_ comment: DpComment, width: CGFloat) -> UIImage? {
        guard width > 0 else { return nil }
        return cachedArtImage(key: godArtKey(comment, width: width))
    }

    /// 章末 Top-3 位图 peek：state 必须由调用方按该章讨论的拉取状态
    /// 传入——当前章用快照的 top3State，预热用目标章的
    /// discussionState，不得用本章 state 猜目标章。空态进 artKey，
    /// 状态变了位图必重渲，不会复用旧的空态图。
    func top3CommentsImage(discussions: [ParagraphDiscussion], markers: [DpMarker], width: CGFloat, chapter: Int, state: Top3DiscussionState) -> UIImage? {
        guard width > 0, !state.unsupported,
              !markers.isEmpty || state.fetchFailed else { return nil }
        return cachedArtImage(key: top3ArtKey(
            discussions: discussions, markers: markers, width: width,
            chapter: chapter, state: state))
    }

    /// 占位卡图：与 spec 同宽同高（measuredHeight），只填卡底色；
    /// scale=1 省内存，附件 bounds 按 point 尺寸算、与真图同高，
    /// 图到后同高替换不改页数。cardsPending 标记防占位版落盘分页。
    func placeholderCardImage(width: CGFloat, height: CGFloat) -> UIImage? {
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

    func cachedAvatarImage(for comment: DpComment) -> UIImage? {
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
    func buildChapterLayoutBody(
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
        // 问题5：不支持直接无卡——不拼 CARD 标记进分页流，末页即正文末页，
        // .last 意图落 pages.count-1 口径不变、落点不漂。
        let showTop3Card = !top3State.unsupported
            && (!sortedInputMarkers.isEmpty || top3State.fetchFailed)
        let top3Image = !showTop3Card ? nil
            : top3CommentsImage(
                discussions: chapterDiscussions, markers: sortedInputMarkers,
                width: cardWidth, chapter: chapter, state: top3State)
        if showTop3Card,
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
        } else if showTop3Card {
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
    func buildChapterLayoutBodyAsync(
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
        if !top3State.unsupported,
           !chapterMarkers.isEmpty || top3State.fetchFailed,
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
    func scheduleCardArtRefresh(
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
    func gatedLayoutInputs(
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
    func configWithCards(_ config: CurlPageConfig, cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, top3Paragraph: Int) -> CurlPageConfig {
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
    func updateCurlViewSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        if abs(size.width - curlViewSize.width) > 1 || abs(size.height - curlViewSize.height) > 1 {
            curlViewSize = size
            // 旋转/分屏：尺寸变化后按页面下标锚点重定位。
            curlReflowRevision += 1
            curlLayoutPrepareBox.attemptedKey = nil
            // PF-01：尺寸到达后补预热之前因尺寸未知而暂存的章节。
            replayPrewarmsFromCache()
            scheduleCurlLayoutPrepare()
        }
    }

    /// 首开/无旧 layout 时的占位页：只量尺寸上报，等尺寸 + 后台
    /// 算完再换真页，不同步兜底分页（孤岛口径）。
    var curlLayoutPlaceholder: some View {
        // 等待交付期中间占位由 body 的 deliveryState.waiting
        // 统一出（三点+章名+状态），这里只量尺寸不双份三点；
        // 交付后排版准备期同样给中间三点+章名+状态。
        Group {
            if deliveryState.waiting == nil, deliveryState.failed == nil {
                // 排版占位同样常驻出口（问题4）：返回书架/
                // 上一章恒显，不只能等排版。
                ReaderDeliveryPlaceholderView(
                    title: chapterTitle,
                    status: "正在排版…",
                    tint: palette.text.opacity(0.5),
                    textColor: palette.text,
                    secondaryColor: palette.secondaryText,
                    loadingSize: loadingSize,
                    loadingSpeed: loadingSpeed,
                    loadingStyle: loadingStyle,
                    onBack: {
                        cancelDeliveryWaiting()
                        if let readerOnClose { readerOnClose() }
                        else { dismiss() }
                    },
                    onPrevChapter: index > 0 ? {
                        Task { await loadChapter(index - 1, startAtEnd: true) }
                    } : nil
                )
            } else {
                Color.clear
            }
        }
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

    var curlPager: some View {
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
        // 问题4 同页表：当前章现成页表（晋升过户的邻章包 layout
        // 或 prepare 成品）优先，快照变化 body miss 时停在现成表
        // 等 prepare，不退回邻章旧包来回翻页表；未认包时章号
        // 不一致仍落到邻章包占位。
        let layout = cachedLayout
            ?? (lastCurlLayoutChapter == index ? lastCurlLayout : nil)
            ?? flowLayoutBox.bundles[index]?.bundle.layout
        // 三期 真页流邻章包（关 seamless 时为空，旧边界换章）：
        // 邻章包同样只 peek，miss 给占位页、备包任务后台补。
        let flowNeighbors = layout.map {
            flowNeighborChapters(size: size, placeholderLayout: $0)
        } ?? []
        let flowRevision = flowNeighbors
            .map { "\($0.chapterIndex):\($0.pages.count):\($0.isPlaceholder ? "ph" : $0.revision)" }
            .joined(separator: ",") + "|\(flowBundleRevision)"
        // displayPages 恒等于 layout.pages：页数只由排版快照与排版参数决定，
        // 评论组结算后快照一次写回、指纹变了才重排一次。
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
                        // 落点意图只认用户手势清零：手动翻页后
                        // 页首锚点接管，回填重排按锚点对齐当前
                        // 页、不拽回意图落点、不跳页（问题4）。
                        if isUserGesture {
                            landingIntent = nil
                            lastScrollAt = Date()
                            lastUserPageTurnAt = Date()
                        }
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
                        visibleChapterIndex = index
                        if displayPages.indices.contains(page) {
                            noteCurlLanding(chapter: index, page: page,
                                            pageCount: displayPages.count,
                                            paragraph: displayPages[page].paragraph,
                                            charOffset: displayPages[page].charOffset)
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
                        // 落点是该章末页且方向向后（回上一章）才记章末意图
                        // （landingIntent .last 一轨）；向前落下章末页
                        // 不记，避免粘住末页。
                        promotePagedChapter(chapter: chapter, localPage: localPage,
                                            paragraph: paragraph, pageCount: pageCount,
                                            pageCharOffset: start,
                                            atChapterEnd: chapter < index && pageCount > 0
                                                && localPage >= pageCount - 1,
                                            isBoundaryLanding: true)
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
                                           pageCharOffset: neighbor?.pages.indices.contains(page) == true ? neighbor!.pages[page].charOffset : 0,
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
                                           pageCharOffset: neighbor?.pages.indices.contains(page) == true ? neighbor!.pages[page].charOffset : 0,
                                           atChapterEnd: false)
                        openDpPanel(marker)
                    },
                    onFlowTop3Tap: { chapter in
                        let neighbor = flowNeighbors.first(where: { $0.chapterIndex == chapter })
                        let page = max(0, (neighbor?.pages.count ?? 1) - 1)
                        promotePagedChapter(chapter: chapter, localPage: page, paragraph: 0,
                                           pageCount: neighbor?.pages.count ?? 0,
                                           pageCharOffset: neighbor?.pages.indices.contains(page) == true ? neighbor!.pages[page].charOffset : 0,
                                           atChapterEnd: true)
                        showAllCommentsSheet = true
                    },
                    onFlowPlaceholder: { chapter in
                        // 占位页原地等待（问题2 同源同切）：占位页
                        // 本身明示目标章，页眉标题/页码仍停旧章，
                        // 备齐晋升同帧才一起切；只 join 在途装配，
                        // 绝不 force 重启打断已备一半的上一章。
                        loadSectionIfNeeded(chapter: chapter)
                    }
                )
                .task(id: "\(index)-\(curlReflowRevision)-\(styleRevision)") {
                    // 落点只认锚点一轨（问题4）：交付/排版定型/
                    // 快照结算/尺寸外观变化 bump reflow 时按
                    // landingIntent（一次性消费）或页首锚点
                    // 结算；不再用页数/恢复段/排版指纹重演落点，
                    // 评论回填只补槽位、重排按同一锚点对齐。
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

    func loadDpCardImages() {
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
            }
            // 卡图结算（到齐或失败留空）触发快照结算判定，
            // 全失败也不悬着不写。
            scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
        }
    }

    func loadDpCardImage(_ card: DpCard) async -> UIImage? {
        await DpCardImageLoader.load(
            card: card, provider: provider,
            reference: UIColor(palette.hotCardFill),
            accent: UIColor(palette.accent)
        )
    }


    func prefetchHotAvatars() {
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

    /// 记录落点锚点（下标单源）：每次真实落页都写，重排恢复
    /// 只读这一份，不再用字符偏移反算页码。
    func noteCurlLanding(chapter: Int, page: Int, pageCount: Int,
                         paragraph: Int, charOffset: Int = 0) {
        curlAnchorChapter = chapter
        curlAnchorPage = page
        curlAnchorPageCount = pageCount
        curlAnchorParagraph = paragraph
        curlAnchorCharOffset = charOffset
        curlAnchorFromEnd = pageCount > 0 ? max(0, pageCount - 1 - page) : 0
    }

    /// 按锚点（段+段内偏移）找页：长段多页同段号时落含
    /// 锚点的那页，不再 lastIndex 段号落到该段最后一页。
    func pageIndex(forAnchorParagraph paragraph: Int,
                   charOffset: Int, pages: [CurlPage]) -> Int {
        if paragraph >= paragraphs.count {
            return max(0, pages.count - 1)
        }
        // 段后哨兵（charOffset=段长+1，停在热评/图卡页）：
        // 落该段最后一页（卡页），不回退卡前正文页。
        if paragraphs.indices.contains(paragraph),
           charOffset > (paragraphs[paragraph] as NSString).length {
            return pages.lastIndex(where: {
                $0.paragraph <= paragraph
            }) ?? 0
        }
        return pages.lastIndex(where: {
            $0.paragraph < paragraph
                || ($0.paragraph == paragraph && $0.charOffset <= charOffset)
        }) ?? 0
    }

    /// 落到指定页下标并结算页码/标题/锚点（唯一落点入口）。
    func landCurlPage(_ pages: [CurlPage], page rawPage: Int) {
        guard !pages.isEmpty else { return }
        let page = min(max(0, rawPage), pages.count - 1)
        curlPageIndex = page
        chapterPage = page + 1
        chapterPageCount = pages.count
        titleScrolledOut = page > 0
        titlePageSynced = true
        visibleChapterIndex = index
        topParagraph = min(max(0, pages[page].paragraph),
                           max(0, paragraphs.count - 1))
        noteCurlLanding(chapter: index, page: page,
                        pageCount: pages.count,
                        paragraph: pages[page].paragraph,
                        charOffset: pages[page].charOffset)
        settleDisplayedTitle()
    }

    /// 同章跳段（搜索/TTS 跟读/进度跟随）统一走锚点一轨：
    /// 分页模式立 landingIntent 并 bump reflow 触发落点
    /// 一次性消费；滚动模式仍走 restoreTarget scrollTo。
    func jumpToParagraphAnchor(_ paragraph: Int) {
        if turnMode == "scroll" {
            restoreTarget = paragraph
        } else {
            landingIntent = ReaderLandingIntent(
                chapter: index,
                kind: .anchor(ChapterAnchor(
                    chapter: index, paragraph: paragraph)))
            curlReflowRevision += 1
        }
    }

    /// 分页落点结算（锚点一轨，问题4）：整章包定型分页
    /// 后才结算——先认本章落点意图（第一页/本章说最后
    /// 一页/续读锚点页）落点并一次性消费，残留
    /// restoreTarget 同清；之后评论回填重排只按页首锚点
    /// （段+段内偏移，章末区按距末）静默对齐当前页，
    /// 不跳页。交付前等待期只占位、旧页表不结算新章
    /// 落点（意图章号与当前章不一致时不消费）。
    func syncCurlPage(_ pages: [CurlPage]) {
        guard !pages.isEmpty else { return }
        if let intent = landingIntent, intent.chapter == index {
            switch intent.kind {
            case .first:
                landCurlPage(pages, page: 0)
            case .last:
                landCurlPage(pages, page: pages.count - 1)
            case .anchor(let anchor):
                // 按四级锚点找页：段+段内偏移定位（评论卡
                // 入流改分页不漂）；章末哨兵段按距末页定位。
                // 章首锚点恒落第一页，不认可能残留的页提示。
                if anchor.paragraph == 0, anchor.charOffset == 0 {
                    landCurlPage(pages, page: 0)
                } else if anchor.page >= 0, anchor.page < pages.count,
                   anchor.pageCount == pages.count,
                   pages[anchor.page].paragraph == anchor.paragraph {
                    // 分页未变：页提示精确回原页（含卡页）。
                    landCurlPage(pages, page: anchor.page)
                } else if anchor.paragraph >= paragraphs.count,
                   anchor.pageCount > 0, anchor.page >= 0 {
                    let fromEnd = max(0, anchor.pageCount - 1 - anchor.page)
                    landCurlPage(pages, page: pages.count - 1 - fromEnd)
                } else {
                    landCurlPage(pages, page: pageIndex(
                        forAnchorParagraph: anchor.paragraph,
                        charOffset: anchor.charOffset, pages: pages))
                }
            }
            // 评论还在后台补齐时锚点/末页意图暂不消费：
            // 页表未定型就消费会把续读段内偏移降级成页首
            // 段、回填插入卡片后差一页；补齐定型后落点
            // 一次性消费。用户手动翻页（手势/点按）清意图，
            // 不会被拽回。第一页恒定，立即消费。
            if intent.kind == .first
                || deliveryState.backfillChapter != index {
                landingIntent = nil
            }
            restoreTarget = nil
            return
        }
        if let target = restoreTarget {
            restoreTarget = nil
            landCurlPage(pages, page: pageIndex(
                forAnchorParagraph: target, charOffset: 0, pages: pages))
            return
        }
        if curlAnchorChapter == index {
            if curlAnchorParagraph >= paragraphs.count {
                landCurlPage(pages, page: pages.count - 1 - curlAnchorFromEnd)
            } else {
                landCurlPage(pages, page: pageIndex(
                    forAnchorParagraph: curlAnchorParagraph,
                    charOffset: curlAnchorCharOffset, pages: pages))
            }
            return
        }
        landCurlPage(pages, page: curlPageIndex < 0 ? pages.count - 1 : curlPageIndex)
    }

    // 正文段落子视图拆分（防 content 大表达式类型检查超时）。
    func bubbleCSSContext(count: Int, index: Int) -> ReaderCSSContext {
        ReaderCSSContext(count: count, index: index, dark: cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height),
                         pageMode: "scroll", region: "content", part: "bubble")
    }
    func bubbleCSSStyle(count: Int, index: Int) -> ReaderCSSStyle {
        cssResolved.content.resolve(
            part: "bubble", context: bubbleCSSContext(count: count, index: index),
            baseFontSize: fontSize)
    }
    func bubbleCSSOverall(count: Int, index: Int) -> ReaderCSSStyle {
        cssResolved.content.resolve(
            part: nil, context: bubbleCSSContext(count: count, index: index),
            baseFontSize: fontSize)
    }

    @ViewBuilder func justifiedParagraph(offset: Int, paragraph: String, markerCount: Int) -> some View {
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

    @ViewBuilder func paragraphBubble(offset: Int, paragraph: String, marker: DpMarker) -> some View {
                Button {
                    lastDPTap = Date()
                    dpPanelQuote = paragraph
                    dpPanelTarget = marker
                } label: {
                    DpBubbleLabel(count: marker.count, palette: palette,
                                  config: bubbleConfig,
                                  cssStyle: bubbleCSSStyle(count: marker.count, index: offset),
                                  cssOverall: bubbleCSSOverall(count: marker.count, index: offset))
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

    @ViewBuilder func hotCommentCard(offset: Int, discussion: ParagraphDiscussion, hot: DpComment) -> some View {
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

    var content: some View {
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
                                                  config: bubbleConfig,
                                                  cssStyle: bubbleCSSStyle(count: titleMarker.count, index: -1),
                                                  cssOverall: bubbleCSSOverall(count: titleMarker.count, index: -1))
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
                    // 1.9.181 作者说评论与正文解耦：正文提取不到
                    // 也显示评论，两者都空才不占位。
                    if interactionAuthor,
                       (storedAuthorResult(chapter: index)?.authorNote
                           .map { !$0.isEmpty } ?? false)
                           || !(storedAuthorResult(chapter: index)?
                               .authorNoteComments?.comments ?? []).isEmpty {
                        AuthorNoteSection(
                            note: storedAuthorResult(chapter: index)?.authorNote
                                ?? AuthorNote(),
                            comments: storedAuthorResult(chapter: index)?.authorNoteComments?.comments ?? [],
                            theme: theme, palette: palette,
                            mediaURL: { provider?.mediaURL($0) },
                            provider: provider, chapterIndex: index,
                            css: cssResolved, cssDark: cssDark,
                            cssPageMode: turnMode
                        )
                        .padding(.top, 10)
                    } else if interactionAuthor,
                              let authorError = authorFetchErrorsByChapter[index] {
                        // 优化2：作者说拉取失败只空这一块，显式提示
                        // +重试，不静默消失冒充本章没有作者说，
                        // 也不拖垮正文/段评/热评/本章说。
                        AuthorNoteFailureCard(
                            message: authorError, theme: theme,
                            palette: palette,
                            retrying: authorRetryingChapters.contains(index),
                            css: cssResolved, cssDark: cssDark,
                            cssPageMode: turnMode
                        ) { retryAuthorNote(chapter: index) }
                        .padding(.top, 10)
                    }
                    // 问题7：有标记材料即显示本章说（静态误判
                    // 不支持不压卡）；无标记且无失败仍无卡。
                    if interactionChapter,
                       (!(sortedMarkers.isEmpty ? layoutExtrasSnapshot.top3Markers : sortedMarkers).isEmpty
                        || (discussionsFetchFailedChapter == index
                            && !markersSettledChapters.contains(index))) {
                        ChapterCommentsSection(
                            discussions: discussions,
                            markers: sortedMarkers.isEmpty ? layoutExtrasSnapshot.top3Markers : sortedMarkers,
                            theme: theme,
                            provider: provider,
                            onOpen: { marker in openDpPanel(marker) },
                            onOpenAll: { showAllCommentsSheet = true },
                            chapterIndex: index,
                            tint: glassTint,
                            palette: palette,
                            incomplete: discussionsCompleteChapter != index
                                && (!discussionsFailedParagraphs.isEmpty
                                    || discussionsFetchFailedChapter == index),
                            css: cssResolved, cssDark: cssDark,
                            cssPageMode: turnMode,
                            discussionsComplete: discussionsCompleteChapter == index,
                            onRetry: {
                                if sortedMarkers.isEmpty {
                                    refreshParagraphComments(forceRefresh: true)
                                } else {
                                    fetchChapterComments(sortedMarkers, force: true)
                                }
                            },
                            template: hotTemplate
                        )
                        // 1.9.133 13b：本章说锚点，回翻落章末后评论后到时补滚到这里。
                        .id("chapter-end")
                        .padding(.top, 10)
                        .opacity(isCommentRevealed(paragraphs.count) ? 1 : 0)
                        .scaleEffect(isCommentRevealed(paragraphs.count) ? 1 : 0.98)
                        .animation(.easeOut(duration: 0.25), value: isCommentRevealed(paragraphs.count))
                    } else if interactionChapter,
                              provider?.commentCapabilityState != .unsupported,
                              discussionsFetchFailedChapter == index {
                        // markers 整组失败：章末显式失败卡+重试，
                        // 不静默留空（整章交付工单失败留空口径）。
                        ChapterCommentsSection(
                            discussions: discussions,
                            markers: [],
                            theme: theme,
                            provider: provider,
                            onOpen: { marker in openDpPanel(marker) },
                            onOpenAll: { showAllCommentsSheet = true },
                            tint: glassTint,
                            palette: palette,
                            incomplete: true,
                            css: cssResolved, cssDark: cssDark,
                            discussionsComplete: false,
                            onRetry: {
                                wholeDeliveredChapter = -1
                                deliveryState.snapshotSettledChapter = -1
                                refreshParagraphComments(forceRefresh: true)
                            },
                            template: hotTemplate
                        )
                        .id("chapter-end")
                        .padding(.top, 10)
                    }
                    // 问题5：书源不支持段评/本章说时滚动章末同样不显示
                    // 本章说卡（原 UnsupportedCommentsCard 占位已删）；
                    // 顶栏入口保留，点开仍是「该书源不支持」说明页。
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
                    if provider?.commentCapabilityState == .unsupported,
                       dpMarkers.isEmpty, discussions.isEmpty {
                        // 问题5+7：不支持且无材料无本章说卡/
                        // chapter-end 锚点，
                        // 章末落点改落最后一段，不 scrollTo 不存在的 id。
                        proxy.scrollTo(max(0, paragraphs.count - 1), anchor: .top)
                    } else {
                        proxy.scrollTo("chapter-end", anchor: .top)
                    }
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
    var seamlessActive: Bool {
        seamlessReading && turnMode == "scroll"
    }

    /// 三期 分页真页流生效条件：开关开 + 分页类模式（curl/slide/
    /// cover/fold/vertical/ripple/fade/none 全覆盖）；关 seamless
    /// 回退旧边界挂起换章。
    var pagedSeamlessActive: Bool {
        seamlessReading && turnMode != "scroll"
    }

    /// 邻章材料驻留条件（三期泛化）：滚动流与分页页流共用同一份
    /// sections 材料（正文+段评+热评+本章说种子），模式切换不重拉。
    var seamlessMaterialActive: Bool { seamlessReading }

    /// 当前章 live 态拼成的 section（渲染覆盖快照，评论回填实时可见）。
    var liveSection: ReaderSection {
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
                ? storedAuthorResult(chapter: index)?.authorNote : nil,
            authorNoteComments: interactionAuthor
                ? (storedAuthorResult(chapter: index)?.authorNoteComments?.comments ?? [])
                : [],
            state: .ready
        )
    }

    var sectionStyle: ReaderSectionStyle {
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
    func resetSeamlessSections() {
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
    func armScrollCompensation() {
        // 分页页流没有滚动补偿概念，晋升/淘汰不钉锚点。
        guard seamlessActive, pendingPrependAnchor == nil else { return }
        let anchor = ChapterAnchor(chapter: index, paragraph: topParagraph)
        pendingPrependAnchor = anchor
        pendingPrependOffset = sectionOffsetsBox.values[anchor]
        pendingPrependArmedAt = Date()
    }

    /// 补齐相邻章：下一章恒预接；上一章 keepRead 开或分页页流时恒备
    /// （1.9.168 回翻高频，上一章现成页面常驻、切章只换页面）。
    func ensureNeighborSections() {
        guard seamlessMaterialActive else { return }
        // 上下章并行备齐（1.9.180）：上一章先发、优先级不低于
        // 下一章——章首回翻是最需要上一章的位置，不排队尾。
        if keepReadSections || pagedSeamlessActive, index > 0 {
            loadSectionIfNeeded(chapter: index - 1)
        }
        if index + 1 < chapters.count {
            loadSectionIfNeeded(chapter: index + 1)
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
    func sectionMaterialIncomplete(_ section: ReaderSection) -> Bool {
        guard localFileBook == nil else { return false }
        // 完整性一处表达：与交付/晋升同一 bundle 判定。
        return !completeness(
            chapter: section.chapterIndex, markers: section.markers,
            discussions: section.discussions,
            completeFlag: section.discussionsComplete
        ).all
    }

    func loadSectionIfNeeded(chapter: Int, force: Bool = false) {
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
            if case .failed = existing.state, !force,
               let last = sectionMaterialRetryAt[chapter],
               Date().timeIntervalSince(last) < 15 {
                // 失败占位节流（问题3）：分页占位页反复出现
                // 不连打重试，15 秒后到达自动重试，手动
                // 「重试本章」force 立刻重试。
                return
            }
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
    func startSectionMaterialTask(chapter: Int, title: String) {
        sectionTasks[chapter]?.cancel()
        sectionEarlySnapshots[chapter] = nil
        sectionMaterialRetryAt[chapter] = Date()
        let generation = sectionGeneration
        let bookUrl = book.bookUrl
        sectionTasks[chapter] = Task {
            // 整章交付：邻章五组结算后一次发布 ready
            // section 并调度备排版包；未结算占位，不增量
            // 发布中间态。
            let section = await fetchSectionMaterial(
                chapter: chapter, title: title)
            guard !Task.isCancelled, generation == sectionGeneration,
                  bookUrl == book.bookUrl, seamlessMaterialActive else { return }
            sectionTasks[chapter] = nil
            sectionEarlySnapshots[chapter] = nil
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
            guard let mergedSection = publishSectionMaterial(section) else { return }
            if mergedSection.state == .ready,
               sectionMaterialIncomplete(mergedSection) {
                // 总预算到点正文先上/单项失败留空后，节流
                // 窗口过后只补差集一轮（不整章重拉）；期间
                // 晋升为当前章则由当前章回填链接管。
                Task {
                    try? await Task.sleep(nanoseconds: 16_000_000_000)
                    guard !Task.isCancelled, bookUrl == book.bookUrl,
                          chapter != index else { return }
                    loadSectionIfNeeded(chapter: chapter)
                }
            }
            // 材料齐后在后台任务里把排版包备齐（卡图渲染+分页），
            // body 只读现成包，翻到章末/章首直接换页面。
            if mergedSection.state == .ready, pagedSeamlessActive,
               curlViewSize.width > 1, curlViewSize.height > 1 {
                let config = curlLayoutConfig(title: mergedSection.title)
                let size = curlLayoutSize(config: config)
                await prepareFlowChapterBundle(section: mergedSection, size: size)
            }
        }
    }

    /// 邻章材料发布唯一入口：只增不减合并已有 ready
    /// section（空 markers/更少热评不把现成页面换差），
    /// upsert 后立刻调度备排版包；材料五组结算后一次
    /// 发布，未结算页流给占位。
    @discardableResult
    func publishSectionMaterial(_ section: ReaderSection) -> ReaderSection? {
        var mergedSection = section
        if let existing = sections.first(where: {
            $0.chapterIndex == section.chapterIndex && $0.state == .ready
        }) {
            guard section.state == .ready else { return nil }
            if mergedSection.markers.isEmpty, !existing.markers.isEmpty {
                mergedSection.markers = existing.markers
                mergedSection.cards = existing.cards
            }
            if mergedSection.authorNote == nil {
                mergedSection.authorNote = existing.authorNote
            }
            if mergedSection.authorNoteComments.isEmpty {
                mergedSection.authorNoteComments = existing.authorNoteComments
            }
            let freshParagraphs = ParagraphDiscussion
                .hotCoveredParagraphs(mergedSection.discussions)
            let kept = existing.discussions.filter {
                !freshParagraphs.contains($0.marker.paragraph)
                    && !$0.comments.isEmpty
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
        if mergedSection.state == .ready {
            storeCommentBundle(mergedSection.bundle)
        }
        if mergedSection.state == .ready, pagedSeamlessActive,
           curlViewSize.width > 1, curlViewSize.height > 1 {
            let config = curlLayoutConfig(title: mergedSection.title)
            let size = curlLayoutSize(config: config)
            scheduleFlowChapterBundlePrepare(section: mergedSection, size: size)
        }
        return mergedSection
    }

    /// 邻章材料装配（问题3 根除）：整章总预算 8 秒从装配
    /// 发起起算，正文/段评/热评/本章说/作者说并行或串行
    /// 都认同一 deadline，不再各路超时串行叠加成分钟级
    /// 「正在加载本章…」。到点正文已到手则正文先上、未齐
    /// 组留空，装配继续后台补齐合并（单段失败已记
    /// failedParagraphs 算结算，不整轮重拉；超时未结算段
    /// 不伪造失败登记，补拉只补差集）；到点正文未到手真
    /// 取消在途请求转 failed 占位（重试/返回/上一章）。
    /// 预算内五组齐仍一次发布 ready，不增量换包重排。
    func fetchSectionMaterial(
        chapter: Int, title: String
    ) async -> ReaderSection {
        guard let provider else {
            return ReaderSection(chapterIndex: chapter, title: title,
                                 state: .failed("本章加载失败，请重试"))
        }
        let deadline = Date().addingTimeInterval(
            ReaderSettingsDefaults.chapterLoadBudgetSeconds)
        // 作者说组与正文/段评/热评并行（邻章装配传 .preload 分道）：
        // 关 author 不发；无接口返回空不造假，空不算未齐。
        let authorTask: Task<ChapterInteractionResult, Never>? =
            (interactionAuthor && provider.supportsChapterInteraction
             && localFileBook == nil
             && !authorGroupSettled(chapter: chapter))
            ? Task { await provider.chapterInteraction(index: chapter, priority: .preload) }
            : nil
        var text: String?
        if localFileBook == nil,
           let cached = ReaderCache.loadChapter(bookUrl: book.bookUrl, index: chapter, convert: convertMode),
           cached.title.isEmpty || cached.title == title {
            text = cached.text
        }
        if text == nil {
            // 正文认总预算硬上限：到点真取消（底层重试不
            // 叠加），转失败占位可重试，不无限等待。
            let outcome = await awaitWithBudget(
                deadline: deadline, cancelOnTimeout: true
            ) {
                await fetchContentSettled(
                    index: chapter,
                    convert: convertMode.isEmpty ? nil : convertMode,
                    provider: provider, priority: .preload)
            }
            guard let outcome else {
                if Task.isCancelled {
                    return ReaderSection(chapterIndex: chapter, title: title,
                                         state: .loading)
                }
                authorTask?.cancel()
                Diagnostics.shared.record("LOAD",
                    "第\(chapter + 1)章邻章装配正文总预算超时转失败占位")
                return ReaderSection(
                    chapterIndex: chapter, title: title,
                    state: .failed("本章加载超时（\(Int(ReaderSettingsDefaults.chapterLoadBudgetSeconds)) 秒），网络或书源无响应，可重试或返回"))
            }
            switch outcome {
            case .success(let fetched):
                if ReaderKeyPrompt.isPrompt(fetched) {
                    authorTask?.cancel()
                    return ReaderSection(chapterIndex: chapter, title: title,
                                         state: .failed("这个书源需要密钥，请到书源管理填写后再阅读"))
                }
                text = fetched
                if localFileBook == nil {
                    ReaderCache.saveChapter(bookUrl: book.bookUrl, index: chapter,
                                            title: title, text: fetched, convert: convertMode)
                }
            case .failure(let error):
                authorTask?.cancel()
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
        // 正文已到手：登记早期快照供占位卡「先看正文」，
        // 总预算到点也发布这份（正文先上、评论留空后台
        // 补齐）。预算内组齐仍只在末尾一次发布，不增量
        // 换包重排；早期发布只发生在到点/用户点按时。
        sectionEarlySnapshots[chapter] = section
        var earlyPublished = false
        let publishEarlyIfNeeded: () -> Void = {
            guard !earlyPublished, chapter != index else { return }
            earlyPublished = true
            _ = publishSectionMaterial(section)
            Diagnostics.shared.record("LOAD",
                "第\(chapter + 1)章总预算到点正文先上，评论后台补齐")
        }
        // 1.9.168 邻章整包备齐：缺段评补段评（单项失败留空），
        // 热评/本章说走 fetchHotData 整章批量第一路+差集补齐
        // （本地书源自动逐段回退），预加载优先级分道不抢当前章。
        // 备齐的邻章晋升时零回填；没备齐才在晋升后补差集。
        if needsMarkers, section.markers.isEmpty, localFileBook == nil,
           !markersSettledChapters.contains(chapter) {
            let dpOutcome = await awaitWithBudget(
                deadline: deadline, onTimeout: publishEarlyIfNeeded
            ) {
                try? await dedupedCommentRequest(
                    key: "dp#\(book.bookUrl)#\(chapter)#\(provider.commentCacheIdentity)"
                ) { try await provider.paragraphComments(index: chapter, priority: .preload) }
            }
            if let result = dpOutcome ?? nil {
                // 单次空成功不记 settled（真空须两次确认，见
                // noteMarkersResult）；失败（nil）是未知，同样不记。
                noteMarkersResult(chapter: chapter, markers: result.markers)
                if !result.markers.isEmpty || !result.cards.isEmpty {
                    section.markers = DpMarker.normalized(result.markers)
                    section.cards = DpCard.normalized(result.cards)
                    if result.cacheSavedAt == nil {
                        ReaderCache.saveDPAuthoritative(
                            bookUrl: book.bookUrl, index: chapter,
                            markers: section.markers, cards: section.cards,
                            identity: provider.commentCacheIdentity)
                    }
                }
            }
        }
        sectionEarlySnapshots[chapter] = section
        if (interactionHot || interactionChapter),
           !section.markers.isEmpty,
           !(section.discussionsComplete
             && hotCoverageComplete(markers: section.markers,
                                    discussions: section.discussions)),
           localFileBook == nil {
            let markersForHot = section.markers
            let hotOutcome = await awaitWithBudget(
                deadline: deadline, onTimeout: publishEarlyIfNeeded
            ) {
                await fetchHotData(
                    markers: markersForHot, chapter: chapter,
                    provider: provider, bookUrl: book.bookUrl, priority: .preload)
            }
            var hot = hotOutcome
                ?? (discussions: section.discussions,
                    complete: section.discussionsComplete,
                    failedParagraphs: section.failedParagraphs)
            if !hot.complete, Date() < deadline, !Task.isCancelled {
                // 种子未齐不靠后台复核拖到晋升后：预算内直拉
                // 差集备齐，失败段留空记失败算结算；已过总
                // 预算不再开第二轮整组重拉（问题3 重试叠加
                // 根除），未结算段留给节流补拉只补差集。
                let directOutcome = await awaitWithBudget(
                    deadline: deadline, onTimeout: publishEarlyIfNeeded
                ) {
                    await fetchHotDirect(
                        markers: markersForHot, chapter: chapter,
                        provider: provider, bookUrl: book.bookUrl,
                        priority: .preload)
                }
                if let directOutcome { hot = directOutcome }
            }
            if !hot.discussions.isEmpty || hot.complete {
                // 只增不减合并种子，空结果不覆盖已有讨论。
                let fresh = Set(hot.discussions.map { $0.marker.paragraph })
                let kept = section.discussions.filter { !fresh.contains($0.marker.paragraph) }
                section.discussions = ParagraphDiscussion.normalized(kept + hot.discussions)
                section.failedParagraphs = hot.failedParagraphs
                section.discussionsComplete = hot.complete
            }
        }
        sectionEarlySnapshots[chapter] = section
        // 作者说组与正文/段评/热评并行跑，这里认领结果进
        // section 一次发布；认领同样认总预算，到点正文先
        // 上、作者说后台到齐再合并，不拖住整章发布。
        if let authorTask {
            if let authorResult = await awaitWithBudget(
                deadline: deadline, onTimeout: publishEarlyIfNeeded,
                operation: { await authorTask.value }) {
                storeAuthorResult(authorResult, chapter: chapter,
                                  authorFetchSettled: true)
                section.authorNote = authorResult.authorNote
                section.authorNoteComments =
                    authorResult.authorNoteComments?.comments ?? []
            }
        } else if let cachedAuthor = storedAuthorResult(chapter: chapter) {
            section.authorNote = cachedAuthor.authorNote
            section.authorNoteComments =
                cachedAuthor.authorNoteComments?.comments ?? []
        }
        // 邻章材料进 bundle 单一真相，晋升/交付种子同读一份。
        if section.state == .ready {
            storeCommentBundle(section.bundle)
        }
        return section
    }

    /// 滚进邻章时晋升为当前章：旧章 live 态先落快照，新章材料直接
    /// 上 live 态（不走 loadChapter、不重载、不清评论），随后单路回填
    /// 补齐评论、预加载补位、进度按复合锚点结算（格式不变）。
    func promoteSection(chapter: Int, paragraph: Int) {
        guard chapter != index,
              let section = sections.first(where: { $0.chapterIndex == chapter }),
              section.state == .ready else { return }
        promotedFlowBundleChapter = -1
        // 刚读完的当前章现成 layout 降级存入邻章包盒（1.9.180）：
        // 顺读晋升后回翻上一章直接换现成页面，不再因指纹没包
        // 变占位等待。指纹按 liveSection 材料算，与回翻 peek 同口径。
        if pagedSeamlessActive, curlViewSize.width > 1, curlViewSize.height > 1,
           let layout = lastCurlLayout, lastCurlLayoutChapter == index,
           !layout.pages.isEmpty {
            let outgoing = liveSection
            let config = curlLayoutConfig(title: outgoing.title)
            let size = curlLayoutSize(config: config)
            let fingerprint = flowChapterBundleFingerprint(
                section: outgoing, size: size)
            var bundle = CurlFlowChapter(
                chapterIndex: index,
                layout: layout,
                pages: layout.pages,
                revealedBubbles: interactionMarkers
                    ? Set(outgoing.markers.map(\.paragraph))
                        .union(interactionChapter ? [outgoing.paragraphs.count] : [])
                    : (interactionChapter ? [outgoing.paragraphs.count] : [])
            )
            bundle.revision = String(
                CurlLayoutDiskCache.stableHash(fingerprint).prefix(12))
            // 问题4 同页表：降级包带当时排版快照（指纹与当前
            // 快照一致才带，防快照已变 prepare 在途时错配），
            // 回翻晋升原样过户、不重排。
            if lastCurlLayoutSnapshotFingerprint
                == layoutExtrasSnapshotFingerprint {
                bundle.snapshot = layoutExtrasSnapshot
            }
            bundle.layoutSize = layout.textContainer.size
            bundle.styleRevision = styleRevision
            flowLayoutBox.bundles[index] = (fingerprint, bundle)
        }
        sections = ReaderSectionStore.upsert(liveSection, into: sections)
        index = chapter
        paragraphs = section.paragraphs
        // 晋升种子按组门控进 live 态；作者说从邻章 bundle 暂存
        // 种子进 live（关 author 不显示，数据留暂存重开即用）。
        dpMarkers = needsMarkers ? section.markers : []
        dpCards = interactionMarkers ? section.cards : []
        discussions = needsDiscussions ? section.discussions : []
        if section.authorNote != nil || !section.authorNoteComments.isEmpty {
            storeAuthorResult(
                ChapterInteractionResult(
                    authorNote: section.authorNote,
                    authorNoteComments: section.authorNoteComments.isEmpty
                        ? nil
                        : ChapterCommentsPage(comments: section.authorNoteComments)),
                chapter: chapter)
        }
        storeCommentBundle(section.bundle)
        discussionsCompleteChapter = discussionsGroupComplete(
            chapter: chapter, markers: section.markers,
            discussions: section.discussions,
            completeFlag: section.discussionsComplete,
            failedParagraphs: section.failedParagraphs)
            ? chapter : -1
        discussionsFailedParagraphs = section.failedParagraphs
        discussionsLoadedChapter = discussions.isEmpty ? -1 : chapter
        discussionsFetchingChapter = -1
        discussionsFetchFailedChapter = -1
        // 换章快速重试档位清零；落点意图先清，晋升再按落点写。
        resetHotRetry()
        landingIntent = nil
        discussionsMarkerFingerprint = ReaderCache.markerFingerprint(section.markers)
        revealedCommentParagraphs = interactionMarkers
            ? Set(section.markers.map(\.paragraph)) : []
        if interactionChapter, !section.discussions.isEmpty {
            revealedCommentParagraphs.insert(section.paragraphs.count)
        }
        cachedTotalChars = section.charCount
        layoutBodyParagraphsHash = CurlLayoutDiskCache.sha256Hex(
            section.paragraphs.joined(separator: "\n"))
        // 问题4 同页表过户：邻章包自带备包时同一次拼装的
        // 排版快照，晋升原样过户给当前章并认包页表——同一
        // 快照/同一页表，晋升不按 live 快照重排，落点不漂。
        // 无包/占位/尺寸样式已变才走旧合并兜底（滚动晋升、
        // 旋转后跨章），靠写死锚点对齐。
        let flowSize = curlLayoutSize(
            config: curlLayoutConfig(title: section.title))
        let flowBundle = pagedSeamlessActive
            ? flowLayoutBox.bundles[chapter]?.bundle : nil
        if let flowBundle, let bundleSnapshot = flowBundle.snapshot,
           !flowBundle.pages.isEmpty,
           curlViewSize.width > 1, curlViewSize.height > 1,
           abs(flowBundle.layoutSize.width - flowSize.width) < 1,
           abs(flowBundle.layoutSize.height - flowSize.height) < 1,
           flowBundle.styleRevision == styleRevision {
            layoutExtrasSnapshot = bundleSnapshot
            lastCurlLayout = flowBundle.layout
            lastCurlLayoutChapter = chapter
            lastCurlLayoutSnapshotFingerprint =
                snapshotFingerprint(of: bundleSnapshot)
            pageStarts = flowBundle.pages.map(\.start)
            chapterPageCount = max(1, flowBundle.pages.count)
            // 钉住当前准备 key：body miss 触发的后台准备被挡，
            // 不按同一快照无谓重排；快照后变（显式解冻）key
            // 变自动重排，靠哨兵/首段锚点对齐不漂。
            curlLayoutPrepareBox.attemptedKey =
                curlLayoutPrepareKey(size: flowSize)
            promotedFlowBundleChapter = chapter
        } else {
            // 阶段1 兜底：晋升快照由 section 材料生成并与盘上
            // 种子合并，不再只靠重读盘。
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
                    failedParagraphs: section.failedParagraphs,
                    unsupported: provider?.commentCapabilityState == .unsupported
                        && section.markers.isEmpty)
            }
            layoutExtrasSnapshot = promoted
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
        // 神评/本章说任一组开，discussions 都须覆盖全部段才算齐，
        // 作者说也须已结算。邻章材料组装已等五组结算；晋升时
        // 仍未齐 = 失败留空交付并冻结，后台回填只更新缓存，
        // 不改当章显示/落点，失败卡手动重试才开启新一轮。
        let bundleComplete = discussionsGroupComplete(
            chapter: chapter, markers: section.markers,
            discussions: section.discussions,
            completeFlag: section.discussionsComplete,
            failedParagraphs: section.failedParagraphs)
        deliveryState.snapshotSettledChapter = bundleComplete ? -1 : chapter
        deliveryState.phase = .delivered(chapter: chapter, whole: bundleComplete)
        wholeDeliveredChapter = bundleComplete ? chapter : -1
        discussionsFetchedChapter = chapter
        if !bundleComplete, needsMarkers, section.markers.isEmpty,
           !markersSettledChapters.contains(chapter) {
            discussionsFetchFailedChapter = chapter
        }
        // 晋升后当前章排版后台准备：过户成功页表已定型，不再
        // 按 live 快照重排（问题4）；未过户才后台准备。
        if promotedFlowBundleChapter != chapter {
            scheduleCurlLayoutPrepare()
        }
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
    func flowNeighborChapters(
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
    func cleanedCardImages(for cards: [DpCard]) -> [String: UIImage] {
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
    func flowChapterBundleFingerprint(section: ReaderSection, size: CGSize) -> String {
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
            String(styleRevision),
            // 问题4：指纹只认排版几何，不含当前章正文哈希/章号/
            // 标题（旧 dpLayoutFingerprint 含当前章，晋升后回翻
            // 包必 miss 被重备换页表）；补本章说整组失败/不支持，
            // 章末卡状态变了旧包不带过期材料入流。
            layoutGeometryParts(size: size).joined(separator: ","),
            discussionsFetchFailedChapter == section.chapterIndex ? "1" : "0",
            provider?.commentCapabilityState == .unsupported ? "1" : "0",
            interactionGateKey,
        ].joined(separator: "|")
    }

    /// 邻章包 peek（body 只读）：指纹命中返回现成包，未命中 nil
    /// 给占位页，绝不在 body 拼全文/渲卡/分页。
    func flowChapterBundlePeek(section: ReaderSection, size: CGSize) -> CurlFlowChapter? {
        let fingerprint = flowChapterBundleFingerprint(section: section, size: size)
        guard let cached = flowLayoutBox.bundles[section.chapterIndex],
              cached.fingerprint == fingerprint else { return nil }
        return cached.bundle
    }

    /// 触发邻章备包任务（body miss 时登记盒子去重，不写 @State）：
    /// 备包在任务里 async 拼 body/逐卡 yield/layoutOffMain 后台
    /// 分页，备齐 bump flowBundleRevision 换掉占位页。
    func scheduleFlowChapterBundlePrepare(section: ReaderSection, size: CGSize) {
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

    /// 邻章包排版快照（问题4 同页表载体）：四组门控输入同
    /// 一次拼装进 snapshot，备包 body 只取 snapshot 字段，
    /// 成品 bundle 携带它；晋升原样过户，同一性由构造保证，
    /// 不再事后拿 live 快照与包材料逐项比对。
    func flowLayoutSnapshot(section: ReaderSection) -> LayoutExtrasSnapshot {
        let gated = gatedLayoutInputs(
            markers: section.markers, cards: section.cards,
            discussions: section.discussions)
        var snapshot = LayoutExtrasSnapshot()
        snapshot.markers = gated.markers
        snapshot.cards = gated.cards
        snapshot.discussions = gated.discussions
        snapshot.top3Markers = gated.top3Markers
        snapshot.top3Discussions = gated.top3Discussions
        snapshot.top3State = Top3DiscussionState(
            complete: section.discussionsComplete,
            failedParagraphs: section.failedParagraphs,
            fetchFailed: discussionsFetchFailedChapter
                == section.chapterIndex,
            unsupported: provider?.commentCapabilityState == .unsupported
                && section.markers.isEmpty && section.discussions.isEmpty
        )
        // 邻章包带已清洗卡图，图卡在邻章页不再恒 pending。
        snapshot.cardImages = cleanedCardImages(for: gated.cards)
        if interactionAuthor {
            snapshot.authorNote = section.authorNote
            snapshot.authorNoteComments = section.authorNoteComments
        }
        return snapshot
    }

    /// 邻章备包（async，材料就绪/占位触发时跑）：快照输入
    /// 拼 body、逐卡预渲 yield、layoutOffMain 后台分页，成品
    /// 连同快照存指纹盒供 body peek 与晋升过户。作者说不进
    /// 卷页分页（无卡位），只进 bundle 暂存 + 滚动显示。
    @discardableResult
    func prepareFlowChapterBundle(section: ReaderSection, size: CGSize) async -> CurlFlowChapter? {
        let fingerprint = flowChapterBundleFingerprint(section: section, size: size)
        if let cached = flowLayoutBox.bundles[section.chapterIndex],
           cached.fingerprint == fingerprint {
            return cached.bundle
        }
        let snapshot = flowLayoutSnapshot(section: section)
        let baseConfig = curlLayoutConfig(title: section.title)
        let body = await buildChapterLayoutBodyAsync(
            paragraphs: section.paragraphs,
            title: section.title,
            markers: snapshot.markers,
            cards: snapshot.cards,
            discussions: snapshot.discussions,
            top3Markers: snapshot.top3Markers,
            top3Discussions: snapshot.top3Discussions,
            top3State: snapshot.top3State,
            sourceImages: snapshot.cardImages,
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
        bundle.snapshot = snapshot
        bundle.layoutSize = size
        bundle.styleRevision = styleRevision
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
    func promotePagedChapter(chapter: Int, localPage: Int, paragraph: Int, pageCount: Int = 0, pageCharOffset: Int = 0, atChapterEnd: Bool, isBoundaryLanding: Bool = false) {
        guard pagedSeamlessActive, chapter != index,
              sections.contains(where: { $0.chapterIndex == chapter && $0.state == .ready })
        else { return }
        // 跨章方向晋升前记：晋升后 index 已是新章。
        let forward = chapter > index
        promoteSection(chapter: chapter, paragraph: paragraph)
        guard index == chapter else { return }
        // 问题4 跨章落点写死：页流边界落邻章不认旧页表
        // localPage/paragraph——下一章锚点=首段首字（第一
        // 页），上一章锚点=本章说末页哨兵段（段号=段数、
        // 距末 0）。意图与 curlAnchor 双写，之后任何重排
        // （解冻回填/卡图替换/尺寸外观）都按写死锚点落
        // 新表首/末页，有评论书热评卡/本章说卡/气泡入流
        // 改分页也不漂。点按晋升（气泡/卡/Top3）落被点段，
        // 不走边界写死。
        let landed: Int
        if isBoundaryLanding {
            landed = forward ? 0 : max(0, pageCount - 1)
        } else {
            landed = pageCount > 0
                ? min(max(0, localPage), pageCount - 1)
                : max(0, localPage)
        }
        curlPageIndex = landed
        chapterPage = landed + 1
        if pageCount > 0 { chapterPageCount = pageCount }
        visibleChapterIndex = chapter
        if isBoundaryLanding && forward {
            noteCurlLanding(chapter: chapter, page: 0,
                            pageCount: pageCount, paragraph: 0,
                            charOffset: 0)
            landingIntent = ReaderLandingIntent(
                chapter: chapter, kind: .first)
        } else if isBoundaryLanding || atChapterEnd {
            // 本章说末页哨兵段：Top3 点按传 paragraph=0 也
            // 在此纠正，不再重排跳回首屏。
            noteCurlLanding(chapter: chapter, page: landed,
                            pageCount: pageCount,
                            paragraph: paragraphs.count,
                            charOffset: 0)
            landingIntent = ReaderLandingIntent(
                chapter: chapter, kind: .last)
        } else if landed == 0 {
            noteCurlLanding(chapter: chapter, page: landed,
                            pageCount: pageCount, paragraph: paragraph,
                            charOffset: pageCharOffset)
            landingIntent = ReaderLandingIntent(
                chapter: chapter, kind: .first)
        } else {
            noteCurlLanding(chapter: chapter, page: landed,
                            pageCount: pageCount, paragraph: paragraph,
                            charOffset: pageCharOffset)
            landingIntent = ReaderLandingIntent(
                chapter: chapter,
                kind: .anchor(ChapterAnchor(
                    chapter: chapter, paragraph: paragraph,
                    charOffset: pageCharOffset,
                    page: landed, pageCount: pageCount)))
        }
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
    func handleSectionOffsetsThrottled(_ values: [ChapterAnchor: CGFloat]) {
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

    func handleSectionOffsets(_ values: [ChapterAnchor: CGFloat]) {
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
        // 无缝滚动恢复带段内偏移：锚点段布局后按段内
        // UTF-16 比例一次定位（与非无缝旋转锚点同口径），
        // 长段恢复不偏到段首；2 秒过期退回段首。
        if let pending = pendingRestoreTarget,
           rotationAnchorParagraph == pending {
            if Date().timeIntervalSince(pendingRestoreTargetArmedAt) > 2 {
                pendingRestoreTarget = nil
                rotationAnchorParagraph = nil
            } else {
                let key = ChapterAnchor(chapter: index, paragraph: pending)
                if let anchorTop = values[key],
                   let nextTop = values.filter({
                       $0.key.chapter == index
                           && $0.key.paragraph > pending
                   }).values.min(),
                   nextTop > anchorTop,
                   paragraphs.indices.contains(pending),
                   let point = scrollPosition.point {
                    let paragraphLength = max(
                        1, (paragraphs[pending] as NSString).length)
                    let yInto = CGFloat(rotationAnchorUTF16Offset)
                        / CGFloat(paragraphLength) * (nextTop - anchorTop)
                    if yInto > 0.5 {
                        scrollPosition = ScrollPosition(point: CGPoint(
                            x: point.x, y: point.y + anchorTop + yInto))
                    }
                    pendingRestoreTarget = nil
                    rotationAnchorParagraph = nil
                    rotationAppliedParagraph = pending
                    rotationAppliedAt = Date()
                }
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
            curlAnchorChapter = index
            curlAnchorParagraph = candidate.paragraph
            curlAnchorPageCount = 0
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

    func openSectionBubble(anchor: ChapterAnchor, marker: DpMarker, quote: String) {
        lastDPTap = Date()
        // 面板按当前章取数：邻章气泡先晋升该章再开面板，不串章。
        if anchor.chapter != index {
            promoteSection(chapter: anchor.chapter, paragraph: max(0, anchor.paragraph))
        }
        dpPanelQuote = quote
        dpPanelTarget = marker
    }

    func openSectionHot(anchor: ChapterAnchor, marker: DpMarker) {
        if anchor.chapter != index {
            promoteSection(chapter: anchor.chapter, paragraph: max(0, anchor.paragraph))
        }
        openDpPanel(marker)
    }

    /// 无缝流 section 显示门控：关气泡只清 cards 并靠
    /// showBubbles 隐藏气泡按钮，markers 保留供本章说组
    /// （旧口径清 markers 会连带让章末本章说消失）；
    /// 神评/本章说都关才清 discussions。
    func gatedSection(_ section: ReaderSection, live: ReaderSection) -> ReaderSection {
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
    var seamlessContent: some View {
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
                            showBubbles: interactionMarkers,
                            onBack: {
                                cancelDeliveryWaiting()
                                if let readerOnClose { readerOnClose() }
                                else { dismiss() }
                            },
                            onPrevChapter: section.chapterIndex > 0 ? {
                                let prev = section.chapterIndex - 1
                                if prev == index {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        proxy.scrollTo(
                                            ChapterAnchor.titleID(chapter: index),
                                            anchor: .top)
                                    }
                                } else {
                                    Task { await loadChapter(prev, startAtEnd: true) }
                                }
                            } : nil,
                            onShowTextEarly: sectionEarlySnapshots[section.chapterIndex] == nil
                                || section.state != .loading ? nil : {
                                    // 先看正文：发布早期快照正文
                                    // 先上，装配任务继续后台补齐
                                    // 评论后合并，不整轮重拉。
                                    if let snapshot = sectionEarlySnapshots[section.chapterIndex] {
                                        _ = publishSectionMaterial(snapshot)
                                    }
                                }
                        )
                        // 作者说（无缝滚动）：section bundle 为主、
                        // bundle 单一真相兜底，在该章 section 后显示。
                        // 1.9.181 作者说评论与正文解耦（同滚动模式）。
                        if interactionAuthor,
                           ((section.authorNote
                               ?? commentBundlesByChapter[section.chapterIndex]?.authorNote)
                               .map { !$0.isEmpty } ?? false)
                               || !(section.authorNoteComments.isEmpty
                                   ? (commentBundlesByChapter[section.chapterIndex]?
                                       .authorNoteComments ?? [])
                                   : section.authorNoteComments).isEmpty {
                            AuthorNoteSection(
                                note: section.authorNote
                                    ?? commentBundlesByChapter[section.chapterIndex]?.authorNote
                                    ?? AuthorNote(),
                                comments: section.authorNoteComments.isEmpty
                                    ? (commentBundlesByChapter[section.chapterIndex]?
                                        .authorNoteComments ?? [])
                                    : section.authorNoteComments,
                                theme: theme, palette: palette,
                                mediaURL: { provider?.mediaURL($0) },
                                provider: provider,
                                chapterIndex: section.chapterIndex,
                                css: cssResolved, cssDark: cssDark,
                                cssPageMode: turnMode
                            )
                            .padding(.top, 10)
                        } else if interactionAuthor,
                                  let authorError = authorFetchErrorsByChapter[section.chapterIndex] {
                            AuthorNoteFailureCard(
                                message: authorError, theme: theme,
                                palette: palette,
                                retrying: authorRetryingChapters
                                    .contains(section.chapterIndex),
                                css: cssResolved, cssDark: cssDark,
                                cssPageMode: turnMode
                            ) { retryAuthorNote(chapter: section.chapterIndex) }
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

    func pageForwardSeamless(proxy: ScrollViewProxy) {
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

    func pageBackwardSeamless(proxy: ScrollViewProxy) {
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

    var scrollHUDReservedBottom: CGFloat {
        guard turnMode == "scroll", showPercentHUD || showPageHUD, !showChrome else { return 0 }
        return 24
    }

    /// 1.9.129：恢复 1.9.95 的浮层标题（1.9.96 标题进流时删掉）。
    /// 小章节名恒显——第 1 页也显示，和其他页一致。
    /// 旧实现卷页按 chapterPage > 1、滚动按 titleScrolledOut，标题的
    /// 有无全系在页码/滚动状态上；重排、同步、开屏初值任一环节页码
    /// 没跟上，标题就时有时无（1.9.93 录屏 f_032/f_036/f_040/f_050/
    /// f_100/f_110）。标题只跟章节走，不跟页码走。
    var smallChapterTitleVisible: Bool {
        true
    }

    /// 跨章卷页触发时（问题 2-1/2-3）：把显示标题钉在旧章上，翻页动画完成前
    /// 不跟随新 index；落点确认后由 settleDisplayedTitle() 切到新章。
    /// 触发时 index 仍是旧章，chapterTitle 就是旧章标题，直接钉住即可。
    /// 同时把显示标题先淡出（turnMode == "none" 时跨章是瞬切，无动画可配合，不淡出）。
    func beginBoundaryTitleTransition() {
        displayedChapterTitle = chapterTitle
        guard turnMode != "none" else { return }
        withAnimation(.easeInOut(duration: 0.2)) { displayedTitleOpacity = 0 }
    }

    /// 以实际落点页结算显示标题（问题 2-1）：onPageChanged 在翻页动画完成后
    /// 才调到，此时 index 已是落点章节；章内翻页时标题不变，这行是空操作。
    /// 落点确认后把淡出的标题淡回（问题 2-3）；未淡出时不产生多余动画事务。
    func settleDisplayedTitle() {
        displayedChapterTitle = chapterTitle
        guard displayedTitleOpacity < 1 else { return }
        withAnimation(.easeInOut(duration: 0.2)) { displayedTitleOpacity = 1 }
    }

    /// 跨章加载失败/取消（问题 2-1）：显示标题回到跟随当前章节，
    /// 不残留新章标题；若触发时已淡出，一并淡回（问题 2-3）。
    func restoreDisplayedTitleAfterCancelledBoundary() {
        displayedChapterTitle = nil
        guard displayedTitleOpacity < 1 else { return }
        withAnimation(.easeInOut(duration: 0.2)) { displayedTitleOpacity = 1 }
    }

    /// 滚动标题收起/展开的双阈值回滞（问题 2-4）：向下越过
    /// -bigTitleReserve - 6 才收起，向上回到 -bigTitleReserve + 6 才展开，
    /// 阈值附近来回晃不再反复横跳。2-5 的恢复期结算也复用它。
    func applyTitleScrollHysteresis(y: CGFloat) {
        if titleScrolledOut {
            if y > -bigTitleReserve + 6 { titleScrolledOut = false }
        } else if y < -bigTitleReserve - 6 {
            titleScrolledOut = true
        }
    }

    /// 暂缓标题切换（问题 2-5）：恢复/旋转引发的滚动复位期间，标题不跟随
    /// 中间位置反复横跳；0.35s 后按抑制期内最后一次 y 结算一次。
    /// 只暂缓标题，控制条自动收起/展开不受影响。
    func suppressTitleSwitch() {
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
    func settleTitleSwitch() {
        guard let y = titleSettlePendingY else { return }
        titleSettlePendingY = nil
        applyTitleScrollHysteresis(y: y)
    }

    /// 左上角标题行当前是否有标题可显示：大标题优先，其次小章节名 HUD；
    /// 两者都没有时标题行只剩返回箭头。
    var chapterTitleRowHasTitle: Bool {
        bigChapterTitleVisible || (showChapterHUD && smallChapterTitleVisible)
    }

    /// 标题行在 body 浮层块里的对齐：有标题时跟随 chapterHUDAlign（与此前标题浮层一致）；
    /// 只有箭头时固定左上（与旧返回按钮一致）。
    var chapterTitleRowAlignment: Alignment {
        chapterTitleRowHasTitle ? hudAlignment(chapterHUDAlign) : .topLeading
    }

    /// 浮层标题的留白统一按它算，保证分页预留、滚动占位与实际绘制的标题同高。
    var bigTitleLineHeight: CGFloat {
        let size = CGFloat(fontSize * titleScale)
        let font = fontName.isEmpty
            ? UIFont.boldSystemFont(ofSize: size)
            : (UIFont(name: fontName, size: size) ?? UIFont.boldSystemFont(ofSize: size))
        return font.lineHeight
    }

    /// 大标题预留高度（单点定义）：标题行高 + 浮层上下内边距 4 + 与正文的间隔 6。
    /// 分页预留、滚动占位、滚动收起阈值三处共用，改一处即三处一致；
    /// 以前滚动用行高 + 6、分页用 ceil(行高) + 10，两端差约 4pt（RC-L6）。
    var bigTitleReserve: CGFloat {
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
    var bigChapterTitleVisible: Bool {
        guard !chapterTitle.isEmpty else { return false }
        if turnMode == "scroll" { return !seamlessActive && !titleScrolledOut }
        // 首帧未同步：chapterPage 还是初值 1 / 旧章页码，不按它判断，
        // 先不显示大标题，等 onPageChanged / syncCurlPage 刷新后再定。
        guard titlePageSynced else { return false }
        return chapterPage == 1
    }

    func hudAlignment(_ value: String) -> Alignment {
        switch value {
        case "center": return .top
        case "trailing": return .topTrailing
        default: return .topLeading
        }
    }

    var pageHUDText: String {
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
    var scrollCharPositionText: String {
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
    var chapterProgressFraction: Double {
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
    var progressPercentText: String {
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

    func hudBottomAlignment(_ value: String) -> Alignment {
        switch value {
        case "center": return .bottom
        case "trailing": return .bottomTrailing
        default: return .bottomLeading
        }
    }

    var displayedPage: Int {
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
    func refreshPageStats() {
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
        // 分页模式页码统计与当前章排版准备是同一份 layout：
        // 不再另起 stats 任务抢 utility 队列占掉优先通道，
        // prepareCurrentChapterLayout 算完写 pageStarts/页数。
        if turnMode != "scroll" {
            scheduleCurlLayoutPrepare()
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
    func refreshSourceLines(manual: Bool = false) async {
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

    func lineTitle(_ line: SourceLine) -> String {
        let latency = line.ok ? "\(line.latency)ms" : "超时"
        let mark = line.url == currentLineURL ? " ✓" : ""
        return "\(line.name) · \(latency)\(mark)"
    }

    func switchLine(_ line: SourceLine) async {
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
    func reloadAfterLocalLineChange() async {
        guard let provider, provider.kind == .local else { return }
        cancelPreloadPipeline()
        pendingChapter = nil
        loadGeneration += 1
        loadedBookUrl = ""
        loadedIndex = nil
        let position = currentProgressPosition()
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

    func handleTap(at point: CGPoint) {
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
    func performTapAction(_ action: String) {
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
    func exitReaderBySwipeUp() {
        guard !showTOC, !showSettings, !showAppearance, !showDpSheet,
              !showDiscussSheet, !showAllCommentsSheet, dpPanelTarget == nil,
              boundaryLoadTarget == nil else { return }
        if let readerOnClose { readerOnClose() } else { dismiss() }
    }

    /// 按页翻动：把视口下方最近的段落顶到顶部，约等于翻一页。
    func bodyFont(size: Double) -> Font {
        fontName.isEmpty ? .system(size: size) : .custom(fontName, size: size)
    }

    func indented(_ paragraph: String) -> String {
        let count = max(0, min(2, Int(firstLineIndent.rounded())))
        return String(repeating: "　", count: count) + paragraph
    }

    func pageForward() {
        Haptics.tap()
        let viewport = UIScreen.main.bounds.height
        let candidates = offsetsBox.values
            .filter { $0.value > viewport * 0.72 }
            .sorted { $0.value < $1.value }
        if let next = candidates.first?.key, next != topParagraph {
            jumpToParagraphAnchor(next)
        } else if index + 1 < chapters.count {
            Task { await loadChapter(index + 1) }
        }
    }

    func pageBackward() {
        Haptics.tap()
        let viewport = UIScreen.main.bounds.height
        let candidates = offsetsBox.values
            .filter { $0.value < -viewport * 0.35 }
            .sorted { $0.value > $1.value }
        if let previous = candidates.first?.key {
            jumpToParagraphAnchor(previous)
        } else if index > 0 {
            // 1.9.133 13b：回翻落上一章最后一页（卷页由 landingIntent .last 接手）。
            Task { await loadChapter(index - 1, startAtEnd: true) }
        }
    }

    /// 滚动时段落位置偏好的节流入口（PF-36）：offsetsBox 立即写（不参与渲染，
    /// 无 body 求值）；顶段计算与 @State 写入 100ms 合批——窗口内只记最新值，
    /// 窗口结束时补处理一次，避免滚动每帧都触发 body 求值与全章扫描。
    func updateTopParagraphThrottled(_ values: [Int: CGFloat]) {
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

    func updateTopParagraph(_ values: [Int: CGFloat], receivedAt: Date = Date()) {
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
        // 程序化落章末会先到末段；用户随后滚离末段才清粘性意图。
        if turnMode == "scroll", landingIntent?.chapter == index,
           landingIntent?.kind == .last,
           candidate < max(0, paragraphs.count - 1) {
            landingIntent = nil
            endArrivalAt = nil
        }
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
            curlAnchorChapter = index
            curlAnchorParagraph = candidate
            // 滚动保存带段内偏移（旋转同公式）：顶段已滚
            // 比例换算段内 UTF-16，长段中部位置不丢。
            if let anchorTop = values[candidate],
               let nextTop = values.filter({ $0.key > candidate })
                   .values.min(),
               nextTop > anchorTop,
               paragraphs.indices.contains(candidate) {
                let fraction = min(1, max(0, -anchorTop)
                    / (nextTop - anchorTop))
                curlAnchorCharOffset = Int(fraction * Double(
                    (paragraphs[candidate] as NSString).length))
            } else {
                curlAnchorCharOffset = 0
            }
            curlAnchorPageCount = 0
        }
        scheduleSave()
    }

    /// 旋转恢复：把锚点段按段内 UTF-16 偏移一次定位（PF-37）。
    /// 段内点数 =（段内偏移 / 段长）× 新布局下的段高；目标内容坐标 =
    /// 锚点段顶（当前滚动偏移 + 视口相对位置）+ 段内点数。
    /// 锚点段未布局、段高算不出或锚点过期时返回 false，调用方等下一次
    /// 偏好更新再试；过期时清掉锚点，待恢复分支退回段首定位。
    func applyRotationAnchor() -> Bool {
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

    func scheduleSave() {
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
    var remoteProgressWatermarkMs: Int {
        max(book.durChapterTime, lastLocalSaveAtMs, lastAcceptedAtMs)
    }

    /// force = 立即保存（切后台/退出时用）：取消 1.2 秒防抖等待，马上发出去，
    /// 并用后台任务兜底——切后台后系统随时可能挂起进程，裸 Task 的网络保存
    /// 可能没发出去就被中断。普通防抖保存不需要后台任务。
    func saveProgress(force: Bool = false) {
        // 开章远程进度后台复核未结算时抑制自动保存，防旧
        // 位置顶水位吞掉迟到的更新进度；force（退出/切章
        // 落点）照常保存并清 pending。
        if openProgressPending, !force { return }
        if force { openProgressPending = false }
        guard let provider,
              !chapters.isEmpty,
              !paragraphs.isEmpty,
              loadedBookUrl == book.bookUrl,
              loadedIndex == index else { return }
        if force {
            saveTask?.cancel()
            saveTask = nil
        }
        let position = currentProgressPosition()
        // 捕获当前章节：异步 Task 真正执行时 index 可能已经被翻页改掉。
        let chapterIndex = index
        let title = chapterTitle
        let bookUrl = book.bookUrl
        // 手机本地先落一份快照再发服务端：App 被杀、断网、服务端拒写时，
        // 下次打开仍能回到这章；服务端更新时再以服务端为准。
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        // 四级锚点随本地快照落盘：章+段+段内偏移+页。
        // 卷页锚点同章同段时认 curlAnchor；滚动/其他按
        // position 派生段锚点。服务端进度仍只存 position
        // （/reader3 契约不变），锚点为本机恢复增强。
        let derived = paragraphAnchor(for: position)
        // 卷页原始锚点归一化：卡页（段内偏移超段长）记
        // 段后哨兵段长+1、本章说页记段号=段数，恢复能
        // 选中卡页/末页，不被 topParagraph 钳制丢掉。
        let anchorParagraph: Int
        let anchorCharOffset: Int
        if curlAnchorChapter == chapterIndex, turnMode != "scroll" {
            anchorParagraph = min(max(0, curlAnchorParagraph),
                                  paragraphs.count)
            if anchorParagraph >= paragraphs.count {
                anchorCharOffset = 0
            } else {
                let paragraphLength =
                    (paragraphs[anchorParagraph] as NSString).length
                anchorCharOffset = curlAnchorCharOffset > paragraphLength
                    ? paragraphLength + 1
                    : max(0, curlAnchorCharOffset)
            }
        } else {
            anchorParagraph = min(max(0, topParagraph), paragraphs.count)
            anchorCharOffset = (curlAnchorChapter == chapterIndex
                && curlAnchorParagraph == anchorParagraph)
                ? curlAnchorCharOffset : derived.charOffset
        }
        ReaderCache.saveLocalProgress(
            bookUrl: bookUrl, index: chapterIndex, position: position,
            chapterTitle: title, updatedAt: nowMs,
            anchorParagraph: anchorParagraph,
            anchorCharOffset: anchorCharOffset,
            anchorPage: curlAnchorChapter == chapterIndex
                ? curlAnchorPage : max(0, chapterPage - 1),
            anchorPageCount: curlAnchorChapter == chapterIndex
                ? curlAnchorPageCount : chapterPageCount)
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

    var windowSafeAreaInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?.safeAreaInsets ?? .zero
    }

    var readerBackgroundImage: UIImage? {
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
    func downsampledBackground(_ image: UIImage, identity: String) -> UIImage {
        let target = UIScreen.main.bounds.size
        if let cached = ReaderBackgroundBitmapCache.bitmap(for: image, identity: identity, targetPoints: target) {
            return cached
        }
        ReaderBackgroundBitmapCache.warmBitmap(for: image, identity: identity, targetPoints: target)
        return image
    }

    /// 后台预热当前背景的下采样位图（PF-35）：出现/切换时即预热，
    /// 后续排版直接取位图；首帧仍用原图，不等解码。
    func warmCurrentBackgroundBitmap() {
        _ = readerBackgroundImage
    }

    var backgroundSampleMode: ReaderBackgroundStore.SampleMode {
        if customBackground, customBackgrounds.image != nil { return .aspectFill }
        // 1.9.100：自定义主题没有背景图，恒按纯色走 stretch 分支。
        if customTheme != nil { return .stretch }
        if theme == .kraft { return .tile }
        if theme == .landscape || UIScreen.main.bounds.width > UIScreen.main.bounds.height {
            return .aspectFill
        }
        return .stretch
    }

    var paletteSampleKey: String {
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
    var palette: ReaderPalette {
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
    func applyingCSS(to palette: ReaderPalette) -> ReaderPalette {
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

    var readerBackgroundDim: Double {
        palette.scrimOpacity
    }

    var readerBackgroundKey: String {
        if customBackground, customBackgrounds.image != nil {
            return customBackgrounds.stableKey
        }
        // 1.9.100：自定义主题的 key 不能再用来源成品主题的 "color-<rawValue>"，
        // 否则与成品主题共用同一份取样缓存；按自定义主题 id 区分。
        if let custom = customTheme { return "color-custom-\(custom.id)" }
        if let name = effectiveBackgroundImageName { return "theme-\(name)" }
        return "color-\(theme.rawValue)"
    }

    var glassTint: Color {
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
    /// 注意：这不是纯正文偏移——plainOffset 与 page.start 同为
    /// body 坐标；纯正文（进度）换算另走
    /// paragraphIndex(for:) / cachedTotalChars。
    func plainOffset(ofParagraph paragraph: Int) -> Int {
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
    func onReaderSizeChange(from oldSize: CGSize, to newSize: CGSize) {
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

    /// 外观面板里所有会影响排版的值拼成的 key：打开面板时存快照，
    /// 关闭时比较，没变就说明这次开/关不该触发任何重排。
    var appearanceLayoutKey: String {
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
    func applyAppearanceIfChanged() {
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
            curlReflowRevision += 1
        }
    }

    func paragraphIndex(for offset: Int) -> Int {
        paragraphAnchor(for: offset).paragraph
    }

    /// 进度偏移（字素数口径）→ 段 + 段内 UTF-16 偏移锚点。
    /// 长段中部恢复不再丢段内位置、落到该段最后一页。
    func paragraphAnchor(for offset: Int) -> (paragraph: Int, charOffset: Int) {
        guard offset > 0, !paragraphs.isEmpty else { return (0, 0) }
        var accumulated = 0
        for (i, paragraph) in paragraphs.enumerated() {
            let length = paragraph.count
            // 严格大于：偏移量正好落在段首时归属本段，而不是上一段。
            if accumulated + length > offset {
                let intraGraphemes = offset - accumulated
                let prefix = paragraph.prefix(intraGraphemes)
                return (i, (String(prefix) as NSString).length)
            }
            accumulated += length
        }
        let last = max(0, paragraphs.count - 1)
        return (last, (paragraphs[last] as NSString).length)
    }

    /// 当前进度位置（字素数口径）：页首段之前各段 + 段内
    /// 偏移转字素数。锚点段为章末哨兵时取全文长。
    func currentProgressPosition() -> Int {
        let paragraph = min(max(0, topParagraph), paragraphs.count)
        var position = paragraphs.prefix(paragraph).reduce(0) { $0 + $1.count }
        if paragraph < paragraphs.count, curlAnchorChapter == index,
           curlAnchorParagraph == paragraph, curlAnchorCharOffset > 0 {
            let text = paragraphs[paragraph]
            let utf16 = min(curlAnchorCharOffset, (text as NSString).length)
            let prefix = (text as NSString).substring(to: utf16)
            position += prefix.count
        }
        return position
    }

    /// PF-05：等进度回包最多 300ms；超时返回 nil，但进度任务继续在后台跑，
    /// 调用方随后用它的回包做静默纠偏。
    func raceProgress(_ task: Task<Progress?, Never>) async -> Progress? {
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
    func localBaseProgress() -> (index: Int, position: Int, updatedAt: Int, anchor: ChapterAnchor?) {
        let fallback: (index: Int, position: Int, updatedAt: Int, anchor: ChapterAnchor?) = (
            index: min(max(0, book.durChapterIndex), max(0, chapters.count - 1)),
            position: book.durChapterPos,
            updatedAt: book.durChapterTime,
            anchor: nil
        )
        guard let snap = ReaderCache.loadLocalProgress(bookUrl: book.bookUrl),
              snap.updatedAt >= book.durChapterTime else { return fallback }
        let chapter = min(max(0, snap.index), max(0, chapters.count - 1))
        // 旧格式无锚点字段：anchor=nil，恢复按 position
        // 派生段锚点迁移；新格式四级锚点直接恢复找页。
        let anchor = snap.anchorParagraph.map {
            ChapterAnchor(
                chapter: chapter, paragraph: $0,
                charOffset: snap.anchorCharOffset ?? 0,
                page: snap.anchorPage ?? -1,
                pageCount: snap.anchorPageCount ?? 0)
        }
        return (
            index: chapter,
            position: snap.position,
            updatedAt: snap.updatedAt,
            anchor: anchor
        )
    }

    func loadChapters() async {
        guard let provider else { return }
        loading = true
        loadingTarget = nil
        error = nil
        // 开章无时间上限：目录/正文/评论组等各自结算（成功或
        // 彻底失败），不再 5 秒兜底正文先上后补；缓存目录/
        // 正文命中零等待直接上屏。等待期中间占位明确。
        deliveryState.beginWaiting(
            chapter: -1, title: book.name, status: "正在加载目录…")
        var usedCachedTOC = false
        do {
            // 目录缓存优先（后端与本地书源同口径）：有缓存先开章，
            // 新目录后台复核（refreshServerTOCIfNeeded 前缀保护），
            // 不再每次打开先等目录网络、失败再退缓存叠加阻塞。
            if let cached = ReaderCache.loadTOC(bookUrl: book.bookUrl), !cached.isEmpty {
                chapters = cached
                usedCachedTOC = true
            } else {
                chapters = try await provider.chapters()
                guard !chapters.isEmpty else {
                    self.error = "这本书的目录是空的，书源可能暂时不可用"
                    deliveryState.finishWaiting(chapter: -1)
                    loading = false
                    return
                }
                ReaderCache.saveTOCAuthoritative(bookUrl: book.bookUrl, chapters: chapters)
            }
            var target = min(max(0, startChapter ?? book.durChapterIndex), max(0, chapters.count - 1))
            if startChapter != nil {
                await loadChapter(target, restorePosition: startPosition ?? 0, restoring: false)
            } else {
                // PF-05：进度与正文并行竞速——进度 300ms 内回包仍按远端进度定位；
                // 超时则先按本地进度开章，远端进度随后在后台静默纠偏。
                // 本地进度是书架快照与手机本地快照里较新的那个。
                let base = localBaseProgress()
                let localTarget = base.index
                let localPosition = base.position
                let openStartedAt = Date()
                // 问题1 恢复决策日志：三路进度（书架/本地快照/
                // 基准选中）一次记清，真机复现跳章可直接定
                // 哪一路，不再靠猜。远端回包另记（见下）。
                let snapForLog = ReaderCache.loadLocalProgress(
                    bookUrl: book.bookUrl)
                Diagnostics.shared.record(
                    "RESTORE",
                    "书架 index=\(book.durChapterIndex) time=\(book.durChapterTime)；快照 index=\(snapForLog?.index ?? -1) time=\(snapForLog?.updatedAt ?? 0)；基准 index=\(base.index) pos=\(base.position) time=\(base.updatedAt)")
                // 本地快照的时间也进水位：比它旧的服务端进度不再把人拉回去。
                lastLocalSaveAtMs = max(lastLocalSaveAtMs, base.updatedAt)
                let localBookUrl = book.bookUrl
                let progressTask = Task { await provider.progress() }
                // 继续阅读首帧读盘直上（整章交付工单）：本地
                // 章正文在缓存就不竞速进度等 300ms，先按本地
                // 进度开章，远程进度后台复核纠偏；无缓存才
                // 竞速，避免冷加载错章再跳。
                let cachedTextReady = localFileBook != nil
                    || ReaderCache.loadChapter(
                        bookUrl: book.bookUrl, index: localTarget,
                        convert: convertMode) != nil
                let latest = cachedTextReady
                    ? nil : await raceProgress(progressTask)
                if cachedTextReady { openProgressPending = true }
                // 双向同步新进度为准：回包不比本地基准新就不跟随
                // （本地更新的那份已由 provider.progress 推回后端）。
                if let latest, latest.updatedAt > base.updatedAt,
                   latest.index != localTarget || latest.position != localPosition {
                    Diagnostics.shared.record(
                        "RESTORE",
                        "远端更新跟随 index=\(latest.index) pos=\(latest.position) time=\(latest.updatedAt) device=\(latest.device)（基准 index=\(base.index) time=\(base.updatedAt)）")
                    // 打开时先以最新进度为准（另一台设备可能刚读过）
                    lastAcceptedAtMs = latest.updatedAt
                    target = lowestPaced(latest.index, chapters.count)
                    await loadChapter(target, restorePosition: latest.position, restoring: true)
                    if latest.index != book.durChapterIndex {
                        showSyncBanner("已跟随最新进度：第 \(target + 1) 章")
                    }
                } else {
                    await loadChapter(localTarget, restorePosition: localPosition, restoring: true, restoreAnchor: base.anchor)
                    // 进度随后回包：只在位置确实不同、且用户停手 3 秒以上时才静默纠偏。
                    // 跨章用 loadChapter 跳变，同章只改 restoreTarget、不重载正文；
                    // 还要过远程进度水位，避免一份比本地还旧的进度把人拉回去。
                    openProgressTask?.cancel()
                    openProgressTask = Task {
                        defer { openProgressPending = false }
                        guard let latest = await progressTask.value else { return }
                        guard !Task.isCancelled else { return }
                        guard book.bookUrl == localBookUrl, !chapters.isEmpty else { return }
                        // 用户已翻到别的章：不再纠偏，跨设备同步交给轮询/SSE。
                        guard index == localTarget else { return }
                        guard latest.index != localTarget || latest.position != localPosition else { return }
                        guard latest.updatedAt > base.updatedAt else { return }
                        guard latest.updatedAt > remoteProgressWatermarkMs else { return }
                        // 问题1：用户已手动翻页开始读，不再静默
                        // 纠偏拽走（旧守卫 lastScrollAt 初值
                        // distantPast，开章回包即跳）；没翻过
                        // 才跟随远端最新进度。
                        guard lastUserPageTurnAt <= openStartedAt else {
                            Diagnostics.shared.record(
                                "RESTORE",
                                "远端 index=\(latest.index) time=\(latest.updatedAt) 未纠偏：用户已手动翻页")
                            return
                        }
                        guard Date().timeIntervalSince(lastScrollAt) > 3 else { return }
                        Diagnostics.shared.record(
                            "RESTORE",
                            "后台纠偏跟随远端 index=\(latest.index) pos=\(latest.position) time=\(latest.updatedAt) device=\(latest.device)（基准 index=\(base.index) time=\(base.updatedAt)）")
                        lastAcceptedAtMs = latest.updatedAt
                        if latest.index != index {
                            let newTarget = lowestPaced(latest.index, chapters.count)
                            showSyncBanner("已跟随最新进度：第 \(newTarget + 1) 章")
                            await loadChapter(newTarget, restorePosition: latest.position, restoring: true)
                        } else {
                            let anchor = paragraphAnchor(for: latest.position)
                            guard anchor.paragraph != topParagraph
                                || anchor.charOffset != curlAnchorCharOffset
                            else { return }
                            showSyncBanner("已同步最新阅读位置")
                            landingIntent = ReaderLandingIntent(
                                chapter: index,
                                kind: .anchor(ChapterAnchor(
                                    chapter: index,
                                    paragraph: anchor.paragraph,
                                    charOffset: anchor.charOffset)))
                            if turnMode == "scroll" {
                                restoreTarget = anchor.paragraph
                            }
                            curlReflowRevision += 1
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
                await loadChapter(base.index, restorePosition: base.position, restoring: true, restoreAnchor: base.anchor)
                startPolling()
                Task { await refreshServerTOCIfNeeded() }
            } else {
                self.error = error.localizedDescription
                deliveryState.finishWaiting(chapter: -1)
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
    func refreshServerTOCIfNeeded(announceIfUnchanged: Bool = false) async {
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
                let position = currentProgressPosition()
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

    /// 目录页下拉刷新：两模式都本地直连现拉目录（后端模式书源
    /// 已同步到本地），走同一套前缀保护/重定位逻辑。
    func refreshTOCUserInitiated() async {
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

    func lowestPaced(_ value: Int, _ count: Int) -> Int {
        min(max(0, value), max(0, count - 1))
    }

    /// 评论是否已展开到可见（气泡/卡片按段落逐个淡入的开关）。
    func isCommentRevealed(_ paragraph: Int) -> Bool {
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
    func revealNewCommentsAnimated() {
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

    func applyContent(_ text: String) {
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
        // 本章失败登记（交付前已登记）不抹掉，否则 markers 失败
        // 又伪装成真空；旧章登记随换章清。
        if discussionsFetchFailedChapter != index {
            discussionsFetchFailedChapter = -1
        }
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
        // 热评快速重试档位随换章清零重跑。
        resetHotRetry()
        scrollCommentAnchorParagraph = nil
        // 1.9.133 13b：回翻落章末的补滚标记随换章失效。
        endArrivalAt = nil
        // 1.9.96：开章先拼排版快照（同步读盘上缓存），再算页码统计——
        // refreshPageStats / curlLayoutBody 用的评论材料只来自这份快照，
        // live 态已清掉，排版不读 live 态。快照只在开章时刷新一次。
        layoutExtrasSnapshot = takeLayoutExtrasSnapshot(chapter: index)
        // 驻留 section 与交付种子材料并入快照（只增不减，一处
        // merge 口径）：来回切章不因读盘时序/identity 把已
        // 显示的卡清掉；冷章等齐材料还没落盘也同帧进排版，
        // 不等回填写回快照重排。
        if let section = sections.first(where: { $0.chapterIndex == index && $0.state == .ready }) {
            layoutExtrasSnapshot.merge(
                bundle: section.bundle,
                markersOn: interactionMarkers, hotOn: interactionHot,
                chapterOn: interactionChapter, authorOn: interactionAuthor,
                markersSettled: markersSettledChapters.contains(index))
        }
        if let seed = deliveryState.seed, seed.chapter == index {
            deliveryState.seed = nil
            layoutExtrasSnapshot.merge(
                bundle: seed,
                markersOn: interactionMarkers, hotOn: interactionHot,
                chapterOn: interactionChapter, authorOn: interactionAuthor,
                markersSettled: markersSettledChapters.contains(index))
            // 冷章等齐备好的卡片原图随种子进快照，首帧分页
            // 即带图卡，不等图后到再重排。
            layoutExtrasSnapshot.cardImages.merge(
                deliveryState.seedCardImages) { _, new in new }
            deliveryState.seedCardImages = [:]
            // 作者说进 bundle 单一真相：滚动/sheet 同读一份。
            if interactionAuthor,
               seed.authorNote != nil || !seed.authorNoteComments.isEmpty {
                storeAuthorResult(
                    ChapterInteractionResult(
                        authorNote: seed.authorNote,
                        authorNoteComments: seed.authorNoteComments.isEmpty
                            ? nil
                            : ChapterCommentsPage(comments: seed.authorNoteComments)),
                    chapter: index)
            }
        }
        // 卡图按 src 合并保留，回切邻章不重下、不闪没。
        dpCardImages.merge(layoutExtrasSnapshot.cardImages) { _, new in new }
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
        // 完整性一处表达：与交付判定同一 bundle 口径。
        let liveCompleteness = completeness(
            chapter: index, markers: hotMarkers,
            discussions: discussions,
            completeFlag: discussionsCompleteChapter == index)
        // markers 未知空不算整包齐：必须回填段评，不能零回填定稿。
        let markersUnknown = needsMarkers && hotMarkers.isEmpty
            && !markersSettledChapters.contains(index)
            && localFileBook == nil
        // 交付冻结（整包齐/失败留空结算）零回填：后台材料
        // 只更新缓存，重进章整包上屏；失败卡手动重试是
        // 当章唯一更新入口。提前交付章（缓存首帧/超时）
        // 不冻结：下面回填差集后台补齐合并。
        if deliveryState.snapshotSettledChapter == index {
            discussionsFetchedChapter = index
        } else if wholeDeliveredChapter != index || !liveCompleteness.all {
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

    func openDpPanel(_ marker: DpMarker) {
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
    func supportsChapterDiscussions(_ provider: any ReaderDataProvider) -> Bool {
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
    /// 本地书源书优化1起走 chapterHotComments 的 qget
    /// /qddp/api?sort=1 精确取全段最热；无 qget 通道才回退
    /// 本逐段面板 HTML（首屏内最热）；绝不调后端接口。
    struct HotFirstsResult {
        let discussions: [ParagraphDiscussion]
        let failedParagraphs: [Int]
        var complete: Bool { failedParagraphs.isEmpty }
    }

    /// 精确版 Top-3 取数：全部段（含标题段 -1）各拉 sort:"hot", limit:1，
    /// 传 marker.url 作 panelURLHint；纯图片/纯音频/空正文保留。
    /// 单段失败、html-only、不支持、过期缓存都记入 failedParagraphs，
    /// 与“真无评论”区分，部分结果不得冒充完整精确结果。
    func fetchHotFirsts(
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
                            // 单段等请求自身结算（底层超时/失败
                            // 记失败段走重试），不设外层秒数上限
                            // 截断慢段，慢组等齐再交付。
                            panel = try await dedupedCommentRequest(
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

    // 1.9.143 A：buildChapterExtras/refreshChapterExtrasSilently 已删——进章只走
    // refreshParagraphComments 一条回填路，消除双路竞态互盖。

    /// 后台静默刷新正文：盘上正文种子过期（chapterTTL 7 天，
    /// chapterFreshness 统一判定）才拉一次，只写盘、不碰正在
    /// 读的正文，下次打开用新文；拉不到或密钥占位保留旧缓存。
    func refreshChapterTextSilentlyIfStale(chapter: Int, provider: any ReaderDataProvider, bookUrl: String) {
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
    func fetchDPData(chapter: Int, provider: any ReaderDataProvider, bookUrl: String, skipEmptyRetry: Bool = false, priority: CommentFetchPriority = .current) async -> (markers: [DpMarker], cards: [DpCard]) {
        guard needsMarkers else { return ([], []) }
        let identity = provider.commentCacheIdentity
        let cached = await ReaderCache.loadDPAsync(bookUrl: bookUrl, index: chapter, identity: identity)
        if let cached, cached.isUsableAsSeed {
            let seedMarkers = DpMarker.normalized(cached.markers)
            let seedCards = DpCard.normalized(cached.cards)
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
            // 等段评组自身结算，不设秒数上限截断慢组。
            result = (try? await task.value) ?? nil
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
                        DpCard.normalized(cached.cards))
            }
            return ([], [])
        }
        noteMarkersResult(chapter: chapter, markers: result.markers)
        let markers = DpMarker.normalized((cached?.markers ?? []) + result.markers)
        let cards = DpCard.normalized((cached?.cards ?? []) + result.cards)
        if !markers.isEmpty || !cards.isEmpty {
            if result.cacheSavedAt == nil {
                // 整章直拉成功：权威写（先于热评权威写），
                // 只写本次结果、删除/变少如实反映，不并种子。
                ReaderCache.saveDPAuthoritative(
                    bookUrl: bookUrl, index: chapter,
                    markers: DpMarker.normalized(result.markers),
                    cards: DpCard.normalized(result.cards),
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
        let retryCards = DpCard.normalized(retry.cards)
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
    func fetchHotData(markers rawMarkers: [DpMarker], chapter: Int, provider: any ReaderDataProvider, bookUrl: String, priority: CommentFetchPriority = .current) async -> (discussions: [ParagraphDiscussion], complete: Bool, failedParagraphs: [Int]) {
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
        // 孤岛结算：失败段算已结算，差集只补从未拉到且
        // 未记失败的段，二次打开不重试等待失败段。
        let cachedParagraphs = ParagraphDiscussion.hotCoveredParagraphs(cached?.discussions ?? [])
        let targets = markers.filter {
            !cachedParagraphs.contains($0.paragraph)
                && !retryParagraphs.contains($0.paragraph)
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
        let merged = ParagraphDiscussion.normalized(
            (cached?.discussions ?? []) + result.discussions)
        if merged.isEmpty, let cached, !cached.discussions.isEmpty {
            if chapter == index {
                scheduleHotRetry(chapter: chapter, markers: markers)
            }
            return (cached.discussions, false, markers.map(\.paragraph))
        }
        // 孤岛结算：覆盖∪失败登记全段即 complete，单段
        // 失败留空不拖整章未齐。
        let covered = ParagraphDiscussion.hotCoveredParagraphs(merged)
        let missing = markers.map(\.paragraph).filter { !covered.contains($0) }
        let failedAll = Array(Set(
            result.failedParagraphs + missing + retryParagraphs)).sorted()
        let settledAll = covered.union(failedAll)
        let complete = markers.allSatisfy {
            settledAll.contains($0.paragraph)
        }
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
    func fetchHotFirstsBatch(markers rawMarkers: [DpMarker], chapter: Int, provider: any ReaderDataProvider, priority: CommentFetchPriority = .current, onBatch: (@MainActor ([ParagraphDiscussion], [Int]) -> Void)? = nil) async -> HotFirstsResult {
        let markers = DpMarker.normalized(rawMarkers)
        // 1.9.167 阶段0：恢复后端整章批量为第一路（删逐段直拉短路，
        // 批量代码不再是死代码）。本地书源优化1起批量走 qget
        // 精确取数，无 qget 通道才抛 unsupported 落到下方逐段
        // 面板 HTML 回退；逐段回退经 onBatch 流式交付。
        // 优化1：本地书源批量 qget 能带标题段 -1，一并进批量
        // 精确取数；后端批量接口不收 -1，仍单独逐段拉。
        let isLocal = provider.kind == .local
        let batchable = isLocal ? markers : markers.filter { $0.paragraph >= 0 }
        let others = isLocal ? [] : markers.filter { $0.paragraph < 0 }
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
                let batchCovered = ParagraphDiscussion.hotCoveredParagraphs(collected)
                let batchMissing = batchable.filter { !batchCovered.contains($0.paragraph) }
                // 优化1：本地 qget 通道已通时缺段是单段失败，
                // 留空记 failedParagraphs 待重试，不用面板首屏
                // HTML 补位冒充全段最热；无 qget 时批量已抛
                // unsupported 走下方整批逐段回退，不到这里。
                if !batchMissing.isEmpty, !isLocal, !Task.isCancelled {
                    let fill = await fetchHotFirsts(
                        markers: batchMissing, chapter: chapter, provider: provider, limit: 1,
                        stopWhenChapterChanges: false, priority: priority, onBatch: onBatch)
                    collected.append(contentsOf: fill.discussions)
                    let fillCovered = ParagraphDiscussion.hotCoveredParagraphs(collected)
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
    func fetchCardImages(cards: [DpCard], provider: any ReaderDataProvider) async -> (images: [String: UIImage], failed: Set<String>) {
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

    /// 只读已清洗的缓存图（不下载）：预热与种子拼装共用。
    func fetchCardImagesFromStoreOnly(cards: [DpCard], provider: any ReaderDataProvider) async -> (images: [String: UIImage], failed: Set<String>) {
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
    func scrollToChapterEndIfArrived() {
        // 问题5+7：不支持且无材料无本章说卡/锚点，不补滚
        // 章末，停在末段；有材料按支持补滚。
        guard turnMode == "scroll", let arrivedAt = endArrivalAt,
              !paragraphs.isEmpty,
              provider?.commentCapabilityState != .unsupported
                || !dpMarkers.isEmpty || !discussions.isEmpty else { return }
        // 落点意图粘性：章末卡后到/重排后仍补滚到本章说；
        // 用户手动滚动（lastScrollAt 明显晚于到达）才放弃。
        if lastScrollAt > arrivedAt.addingTimeInterval(1) {
            endArrivalAt = nil
            if landingIntent?.chapter == index,
               landingIntent?.kind == .last {
                landingIntent = nil
            }
            return
        }
        restoreTarget = paragraphs.count // 哨兵：onChange 见 >= count 即 scrollTo("chapter-end")
    }

    func fetchChapterComments(_ rawMarkers: [DpMarker], force: Bool = false) {
        // 问题7 解冻例外：冻结章确有标记但热评未覆盖时
        // 解冻补拉合并，不停在有气泡无热评/本章说。
        if !force,
           wholeDeliveredChapter == index
            || deliveryState.snapshotSettledChapter == index,
           !rawMarkers.isEmpty,
           !hotCoverageComplete(markers: DpMarker.normalized(rawMarkers),
                                discussions: discussions) {
            wholeDeliveredChapter = -1
            deliveryState.snapshotSettledChapter = -1
            deliveryState.backfillChapter = index
        }
        // 已交付冻结章后台回填不改 live 显示；提前交付章
        // （backfillChapter）照常补齐合并。点失败卡的
        // force 重试是显式新一轮，下面会解冻。
        if !force, wholeDeliveredChapter == index
            || deliveryState.snapshotSettledChapter == index {
            scrollToChapterEndIfArrived()
            return
        }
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
        // 手动重试（点 Top-3/重试入口）快速档位清零重跑，
        // 并开启新一轮快照结算（旧彻底失败结算不挡补齐）。
        if force {
            resetHotRetry()
            wholeDeliveredChapter = -1
            deliveryState.snapshotSettledChapter = -1
        }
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
                    && ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity)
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
                // 等热评组自身结算再认领落盘结果，不设秒数上限。
                await hotTask.value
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
            let baseParagraphs = ParagraphDiscussion.hotCoveredParagraphs(base)
            // 1.9.171 差集含从未拉到的后段，不只失败段。
            // 非 force：失败段算结算不重拉；force（手动
            // 重试/显式刷新）才重拉失败段。
            let targets: [DpMarker] = force && retryParagraphs.isEmpty
                ? markers
                : markers.filter {
                    (force && retryParagraphs.contains($0.paragraph))
                        || (!baseParagraphs.contains($0.paragraph)
                            && !retryParagraphs.contains($0.paragraph))
                }
            if targets.isEmpty {
                discussionsLoadedChapter = chapter
                if hotCoverageComplete(markers: markers, discussions: base) {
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
                    let mergedBatch = ParagraphDiscussion.normalized(base + batchDiscussions)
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
                let markerParagraphs = Set(markers.map(\.paragraph))
                let kept = base.filter {
                    markerParagraphs.contains($0.marker.paragraph)
                }
                merged = ParagraphDiscussion.normalized(kept + result.discussions)
            }
            if discussions != merged { discussions = merged }
            discussionsLoadedChapter = chapter
            // 孤岛结算：覆盖∪失败登记全段即定稿，单段
            // 失败留空不判未齐反复重试。
            let mergedCovered = ParagraphDiscussion.hotCoveredParagraphs(merged)
            let mergedMissing = markers.map(\.paragraph).filter {
                !mergedCovered.contains($0)
            }
            let hotFailed = Array(Set(
                result.failedParagraphs + mergedMissing
                    + retryParagraphs)).sorted()
            let settledAll = mergedCovered.union(hotFailed)
            let hotComplete = markers.allSatisfy {
                settledAll.contains($0.paragraph)
            }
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
    func handleScroll(_ y: CGFloat) {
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

    func refreshParagraphComments(forceRefresh: Bool = false) {
        // 气泡/神评/本章说任一组开都要 markers；全关不回填。
        guard needsMarkers else { return }
        if forceRefresh {
            wholeDeliveredChapter = -1
            deliveryState.snapshotSettledChapter = -1
        }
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
                    && ReaderCache.sameCommentSource(provider.commentCacheIdentity, identity)
            }
            let cached = await ReaderCache.loadDPAsync(
                bookUrl: currentBook.bookUrl, index: chapter, identity: identity
            )
            guard isCurrent() else { return }
            var seedMarkers: [DpMarker] = []
            var seedCards: [DpCard] = []
            if let cached {
                seedMarkers = DpMarker.normalized(cached.markers)
                seedCards = DpCard.normalized(cached.cards)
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
                result = (try? await task.value) ?? nil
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
                // 统一重试补拉；有种子保持种子上屏。无种子时登记
                // 失败，段评页/章末/顶栏显式失败+重试，不伪装真空。
                discussionsCompleteChapter = -1
                if currentHotMarkers.isEmpty, seedMarkers.isEmpty {
                    discussionsFetchFailedChapter = chapter
                    scheduleLayoutExtrasSnapshotRefresh(chapter: chapter)
                }
                scheduleHotRetry(chapter: chapter, markers: currentHotMarkers,
                                 forceMarkers: true)
                return
            }
            noteMarkersResult(chapter: chapter, markers: result.markers)
            let mergedMarkers = DpMarker.normalized(
                currentHotMarkers + seedMarkers + result.markers)
            let mergedCards = DpCard.normalized(dpCards + seedCards + result.cards)
            let authoritative = result.cacheSavedAt == nil
                && (!result.markers.isEmpty || !result.cards.isEmpty
                    || markersSettledChapters.contains(chapter))
            if authoritative {
                // 段评权威写先于随后热评权威写。
                ReaderCache.saveDPAuthoritative(
                    bookUrl: currentBook.bookUrl, index: chapter,
                    markers: DpMarker.normalized(result.markers),
                    cards: DpCard.normalized(result.cards),
                    identity: identity)
            }
            mergeCommentMaterialIntoCurrent(
                chapter: chapter,
                markers: authoritative
                    ? DpMarker.normalized(result.markers) : mergedMarkers,
                cards: authoritative
                    ? (DpCard.normalized(result.cards))
                    : mergedCards,
                discussions: [], discussionsComplete: false,
                failedParagraphs: discussionsFailedParagraphs,
                authoritativeMarkers: authoritative)
            let effectiveMarkers = authoritative
                ? DpMarker.normalized(result.markers) : mergedMarkers
            if !effectiveMarkers.isEmpty, discussionsFetchFailedChapter == chapter {
                discussionsFetchFailedChapter = -1
            }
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

    func startPolling() {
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
    func startProgressStream() {
        guard provider?.supportsRemoteProgress == true, let base = session.baseURL else { return }
        stream.start(baseURL: base, token: session.token) { progress in
            handleRemote(progress)
        }
    }

    func handleRemote(_ progress: Progress) {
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
        jumpToParagraphAnchor(target)
    }

    /// 服务端拒写了本次进度（本机时钟比服务端慢、或别处已有更新进度）：
    /// 直接采用回包里的服务端权威位置。同一章且位置没变时不做任何事，避免反复重载。
    func applyRejectedProgress(_ progress: Progress) {
        // 问题1：已接受过更新/同等进度时拒写回包不再跳章；
        // 决策记日志，与开章恢复日志同口径可核对。
        guard progress.updatedAt > lastAcceptedAtMs else {
            Diagnostics.shared.record(
                "RESTORE",
                "拒写回包 index=\(progress.index) time=\(progress.updatedAt) 未跟随：不比已接受进度 \(lastAcceptedAtMs) 新")
            return
        }
        Diagnostics.shared.record(
            "RESTORE",
            "拒写回包跟随服务端 index=\(progress.index) pos=\(progress.position) time=\(progress.updatedAt)")
        lastAcceptedAtMs = progress.updatedAt
        if progress.index == index {
            let target = paragraphIndex(for: progress.position)
            guard target != topParagraph else { return }
            showSyncBanner("服务端已有更新的进度，已同步阅读位置")
            jumpToParagraphAnchor(target)
            return
        }
        showSyncBanner("服务端已有更新的进度，已同步到第 \(progress.index + 1) 章")
        Task { await loadChapter(progress.index, restorePosition: progress.position, restoring: true) }
    }

    func showSyncBanner(_ text: String) {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { syncBanner = text }
        bannerTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { syncBanner = nil }
        }
    }

    func flushReadingTime() {
        guard let provider, readSeconds >= 60, !chapters.isEmpty else { return }
        let seconds = readSeconds
        let chaptersRead = pendingChapters
        readSeconds = 0
        pendingChapters = 0
        Task {
            await provider.saveReadingTime(seconds: seconds, chapters: chaptersRead)
        }
    }

    func startTTS() {
        let remaining = Array(paragraphs.dropFirst(max(0, topParagraph)))
        guard !remaining.isEmpty else { return }
        // startingAt 传绝对段号，跟读高亮靠它对齐本章段落。
        tts.start(texts: remaining, startingAt: topParagraph)
        showTTS = true
    }

    func addBookmark() async {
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
    func openWebReader() {
        guard let provider, let url = provider.readerWebURL() else { return }
        openURL(url)
    }

    func findSources() async {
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

    func switchTo(_ candidate: SwitchCandidate) async {
        guard let provider else { return }
        // 换源前先把当前进度强制落盘（本地快照同步写），
        // 防抖未落盘的最新进度不丢，provider 迁移时能读到。
        saveProgress(force: true)
        sourceLoading = true
        cancelPreloadPipeline()
        commentBundlesByChapter = [:]
        authorFetchErrorsByChapter = [:]
        authorSettledChapters = []
        authorRetryingChapters = []
        deliveryState = ReaderDeliveryState()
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

    func toggleConvert() {
        let position = currentProgressPosition()
        convertMode = convertMode == "tw" ? "cn" : "tw"
        Task { await loadChapter(index, restorePosition: position, restoring: false) }
    }
}
