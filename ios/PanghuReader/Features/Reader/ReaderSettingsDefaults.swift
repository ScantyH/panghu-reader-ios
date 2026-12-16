import Foundation

// MARK: - 设置默认值单一真相
//
// 阅读器全部 @AppStorage 默认值只在这里写一份：ReaderView、
// ReaderSheets、ReaderDisplaySettingsViews、ChapterListView 等
// 调用点一律引用本枚举，不再各写字面量（曾出现预载默认 2/5、
// 严格交付默认开/关、字号/边距多处各写一份并存）。
// 改默认值只改这里；已存量用户的值在 UserDefaults 里，不受影响，
// 需要强制迁移的走各 Version 键的一次性迁移（见 ReaderView）。
// 副本外文件若另有同 key 字面量默认值，合并时须同步改引此处，
// 否则仍是多份真相（本次副本 32 文件内已全量收敛）。
enum ReaderSettingsDefaults {
    // 交付 / 预载（原 ReaderDeliveryDefaults，合并至此一处）
    /// 日常预载向后章数默认与封顶（另加上一章常驻）；
    /// 手动「缓存后 20 章」显式传 count，不受封顶。
    static let preloadCount = 2
    static let preloadCountCap = 2
    /// 读到本章该比例前备齐下一章整包；封顶 75%，
    /// 存量 90% 一律按 75% 执行并在设置页回写。
    static let preloadThreshold = 0.75
    static let preloadThresholdCap = 0.75
    /// 整章交付固定口径，无等齐总开关。
    /// 冷章等待总预算（秒）：正文与四组评论并行拉取，从
    /// loadChapter 发起计时，整章照孤岛三五秒完毕；预算内
    /// 组齐一次交付定型分页，超时/用户点「先看正文」正文
    /// 先上、未齐组留空显式提示、后台补齐合并（锚点对齐
    /// 不跳页），不再无上限等齐、不再整组重拉三轮。
    /// 正文缓存命中不占预算：首帧上屏，评论后台补齐。
    static let deliveryWaitBudgetSeconds = 5.0
    /// 整章加载总预算（秒，问题3/4）：从发起加载起算的
    /// 硬上限，覆盖正文等待与无缝邻章装配两条路。预算内
    /// 整章并行交付；到点正文已到手则正文先上、未齐评论
    /// 组留空后台补齐，正文未到手则真取消在途请求并转
    /// 失败占位（重试/返回书架/上一章），不再无限加载。
    /// 评论组等待预算（上，5 秒）含在本总预算之内。
    static let chapterLoadBudgetSeconds = 8.0

    // 四组互动开关（默认全开；关=不拉/不显示/不等待）
    static let interactionMarkers = true
    static let interactionHot = true
    static let interactionChapter = true
    static let interactionAuthor = true

    // 无缝接章 / 保留已读
    static let seamlessReading = true
    static let keepReadSections = true

    // 排版
    static let fontSize = 19.0
    static let lineHeight = 1.9
    static let themeRaw = ReaderTheme.lilac.rawValue
    static let firstLineIndent = 2.0
    static let textAlignment = "leading"
    static let titleScale = 1.3
    static let fontName = "Songti SC"
    static let convertMode = ""
    static let paragraphSpacing = 0.85
    static let letterSpacing = 0.0
    static let leftPadding = 8.0
    static let rightPadding = 8.0
    static let topPadding = 0.0
    static let bottomPadding = 0.0
    static let turnMode = "curl"
    static let customBackground = false

    // HUD
    static let showChapterHUD = true
    static let chapterHUDAlign = "leading"
    static let showPageHUD = true
    static let pageHUDAlign = "leading"
    static let showPercentHUD = true
    static let percentHUDAlign = "trailing"

    // 加载三点
    static let loadingStyle = "pulse"
    static let loadingSize = 1.0
    static let loadingSpeed = 1.0

    // 菜单 / 点按 / 手势
    static let menuShowPrevChapter = true
    static let menuShowTOC = true
    static let menuShowAppearance = true
    static let menuShowSettings = true
    static let menuShowNextChapter = true
    static let menuProgressMode = "book"
    static let tapLeftAction = "prev"
    static let tapCenterAction = "menu"
    static let tapRightAction = "next"
    static let swipeUpExit = false

    // 气泡 / 热评模板
    static let bubbleStyle = "dialogue"
    static let bubbleNumberMode = "capped"
    static let bubbleHeatMode = "off"
    static let bubbleHeatThreshold = 50
    static let bubbleFollowTheme = true
    static let hotTemplatePreset = "default"
    static let hotTemplateCustomJSON = ""

    // 屏幕
    static let screenOrientationRaw = ReaderOrientation.system.rawValue
    static let screenKeepAwake = false
    static let screenHideHomeIndicator = false
    static let screenHideStatusBar = false
    static let screenShowBrightnessControl = true
    static let screenFollowSystemBrightness = true
    static let readerBrightness = 0.65

    // 面板 / 目录
    static let panelSwipeLeftCloseComments = false
    static let panelHeightMode = "medium"
    static let tocReversed = false

    // App 级（阅读器内引用到的）
    static let appAppearanceRaw = "system"
    static let nightModeForReader = false
}

/// 兼容别名：交付默认值已并入 ReaderSettingsDefaults，
/// 旧引用名保留指向同一份，不再单独维护数值。
typealias ReaderDeliveryDefaults = ReaderSettingsDefaults
