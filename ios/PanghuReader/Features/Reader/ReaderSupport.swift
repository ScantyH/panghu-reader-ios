import SwiftUI
import UIKit

// MARK: - 阅读器支撑类型
//
// 从 ReaderView 拆出：缓存盒、偏好键、三点脉冲、成品主题、
// 预加载后台保活。签名与原定义一致，只搬移不改行为。

final class OffsetsBox {
    var values: [Int: CGFloat] = [:]
}

/// curlLayoutBody 的结果缓存（PF-06）：只在指纹变化时重算。
/// 三期 分页真页流邻章排版包缓存盒：按章号存指纹+包，窗口滑动
/// 只留当前章 ±1；指纹含材料计数/尺寸/样式，材料变了才重排邻章。
final class FlowLayoutBox {
    var bundles: [Int: (fingerprint: String, bundle: CurlFlowChapter)] = [:]
    /// 邻章备包在途登记（指纹去重 + 任务句柄，窗口外可取消）。
    var prepareKeys: [Int: String] = [:]
    var prepareTasks: [Int: Task<Void, Never>] = [:]
}

/// 当前章后台排版准备/页码统计的去重盒：body 求值只登记盒子，
/// 不写 @State，避免求值期改状态。
final class CurlLayoutPrepareBox {
    var inFlightKey: String?
    var attemptedKey: String?
    var task: Task<Void, Never>?
    var statsKey: String?
    var statsTask: Task<Void, Never>?
}

final class LayoutBodyCacheBox {
    var key: String?
    var body: (text: String, paragraphMap: [Int], cardImages: [Int: UIImage], cardWidth: CGFloat, cardIdentities: [Int: String], cardsPending: Bool, textHash: String)?
}

/// 占位卡图后台渲完待刷新登记（目标2）：当前章排版在途时
/// 先登记章号，scheduleCurlLayoutPrepare 收尾钩子补触发一次
/// 同高替换刷新；只在 MainActor 上读写。
final class CardArtRefreshBox {
    var pendingChapters: Set<Int> = []
    /// 同章占位刷新单飞：排版多路调用不重复登记/重排。
    var inFlightChapters: Set<Int> = []
}

/// sortedMarkers 的缓存盒子（PF-07）：重建逻辑与旧计算属性完全一致
///（去重计数 + 取每段第一个 marker 的 url + 按段号排序），只是重建时机
/// 从“每次访问”改为“dpMarkers 变化时”。
final class SortedMarkersBox {
    var source: [DpMarker] = []
    var result: [DpMarker] = []
    var valid = false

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

struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct ParagraphOffsetKey: PreferenceKey {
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

/// 1.9.156：预加载后台保活——退出阅读器/切后台/锁屏时申请系统
/// 后台运行时间，预加载整窗跑完后释放。App 被系统杀掉时下次进书
/// 由 reader.pendingPreload 记录续跑。
@MainActor
final class PreloadBackgroundKeeper {
    static let shared = PreloadBackgroundKeeper()
    var taskID: UIBackgroundTaskIdentifier = .invalid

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
