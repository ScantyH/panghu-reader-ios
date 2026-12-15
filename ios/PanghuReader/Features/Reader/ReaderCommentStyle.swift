import SwiftUI
import UIKit

/// 大改版一期【菜单落位】：段评气泡样式 + 热评卡模板 + 面板行为的共用模型。
/// 设置全部走 @AppStorage 同风格 key（reader.bubble.* / reader.hotTemplate.* /
/// reader.panel.*），不建配置中心。尺寸指纹（sizeKey）只含会改变气泡/卡片
/// 几何的字段，进排版失效键；颜色字段只进 colorKey，走 recolor 原地换色，
/// 不重排（与阶段 D 排版/颜色解耦同一口径）。
/// 注意：新 struct 一律 internal，跨文件引用勿加 private（1.9.142 教训）。

// MARK: - 段评气泡样式

struct BubbleStyleConfig: Equatable {
    /// dialogue 对话气泡（带尾巴，默认）/ capsule 胶囊 / plain 纯数字。
    var style: String = "dialogue"
    /// capped 99+ 封顶（默认）/ exact 完整数字 / compact 万位缩写。
    var numberMode: String = "capped"
    /// off 不变（默认）/ color 热度达阈值换色 / style 达阈值换样式+换色。
    var heatMode: String = "off"
    /// 热度阈值（条数），10...500。
    var heatThreshold: Int = 50
    /// 颜色跟随阅读主题；关 = 固定中性灰，不随主题变。
    var followTheme: Bool = true

    static let styleOptions: [(id: String, title: String)] = [
        ("dialogue", "对话气泡"), ("capsule", "胶囊"), ("plain", "纯数字"),
    ]
    static let numberModeOptions: [(id: String, title: String)] = [
        ("capped", "99+ 封顶"), ("exact", "完整数字"), ("compact", "万位缩写"),
    ]
    static let heatModeOptions: [(id: String, title: String)] = [
        ("off", "不变"), ("color", "换色"), ("style", "换样式"),
    ]

    /// 从 UserDefaults 读当前值（排版/预热等非 View 上下文用）。
    /// 缺失或非法值一律回落默认值，不让坏数据把气泡画没。
    static func current(defaults: UserDefaults = .standard) -> BubbleStyleConfig {
        var config = BubbleStyleConfig()
        if let value = defaults.string(forKey: "reader.bubble.style"),
           styleOptions.contains(where: { $0.id == value }) {
            config.style = value
        }
        if let value = defaults.string(forKey: "reader.bubble.numberMode"),
           numberModeOptions.contains(where: { $0.id == value }) {
            config.numberMode = value
        }
        if let value = defaults.string(forKey: "reader.bubble.heatMode"),
           heatModeOptions.contains(where: { $0.id == value }) {
            config.heatMode = value
        }
        if defaults.object(forKey: "reader.bubble.heatThreshold") != nil {
            config.heatThreshold = min(500, max(10, defaults.integer(forKey: "reader.bubble.heatThreshold")))
        }
        if defaults.object(forKey: "reader.bubble.followTheme") != nil {
            config.followTheme = defaults.bool(forKey: "reader.bubble.followTheme")
        }
        return config
    }

    func isHot(count: Int) -> Bool {
        heatMode != "off" && count >= heatThreshold
    }

    /// 实际绘制样式：热度换样式时，达阈值的气泡换成另一种形态
    /// （对话↔胶囊，纯数字→胶囊），尺寸随之变化，所以 heatMode=style
    /// 与阈值都进 sizeKey。
    func effectiveStyle(count: Int) -> String {
        guard heatMode == "style", count >= heatThreshold else { return style }
        switch style {
        case "dialogue": return "capsule"
        case "capsule": return "dialogue"
        default: return "capsule"
        }
    }

    /// 气泡上显示的数字文本（链接/marker 里的原始 count 不变）。
    func label(count: Int) -> String {
        switch numberMode {
        case "exact":
            return "\(count)"
        case "compact":
            if count >= 10000 {
                let wan = Double(count) / 10000
                return wan >= 10 ? "\(Int(wan.rounded()))万"
                    : String(format: "%.1f万", wan)
            }
            return "\(count)"
        default:
            return count > 99 ? "99+" : "\(count)"
        }
    }

    /// 尺寸指纹：样式/数字模式改变气泡宽高；热度换样式时阈值决定
    /// 哪些气泡换形态，同样改变几何。进排版失效键（palette.signature 同级）。
    var sizeKey: String {
        var parts = ["bubble", style, numberMode]
        if heatMode == "style" { parts += ["heatStyle", String(heatThreshold)] }
        return parts.joined(separator: "|")
    }

    /// 颜色指纹：跟随主题/热度换色只改颜色，不改几何，走 recolor。
    var colorKey: String {
        var parts = ["bubbleColor", followTheme ? "follow" : "fixed"]
        if heatMode != "off" { parts += [heatMode, String(heatThreshold)] }
        return parts.joined(separator: "|")
    }

    /// 卷页位图气泡的填充/描边/文字色（UIColor 版）。
    /// 热度达阈值（换色或换样式）一律 accent 实色填充 + onAccent 文字；
    /// 不跟随主题时固定中性灰，深浅主题都可读。
    func uiColors(count: Int, palette: ReaderPalette?, accent: UIColor,
                  fill: UIColor, stroke: UIColor, isDark: Bool)
        -> (text: UIColor, fill: UIColor, stroke: UIColor) {
        if isHot(count: count) {
            let hotFill = followTheme ? accent : UIColor.systemOrange
            let text = palette.map { UIColor($0.onAccent) } ?? .white
            return (followTheme ? text : .white, hotFill, hotFill)
        }
        if !followTheme {
            let gray = isDark ? UIColor(white: 0.32, alpha: 1) : UIColor(white: 0.92, alpha: 1)
            let text = isDark ? UIColor(white: 0.85, alpha: 1) : UIColor(white: 0.35, alpha: 1)
            return (text, gray, text.withAlphaComponent(0.45))
        }
        return (accent, fill, stroke)
    }
}

/// 滚动模式/标题行/面板预览共用的气泡标签（SwiftUI 版，与卷页位图同口径）。
struct DpBubbleLabel: View {
    let count: Int
    let palette: ReaderPalette
    var config: BubbleStyleConfig = .current()
    /// content.bubble 求值结果（滚动版与卷页位图同口径）：
    /// color=填充色、-cay-bubble-number-color=数字色、
    /// background/background-color 作填充别名、border-radius
    /// 形状半径、font-size 缩放、-cay-bubble 形态/图片、
    /// -cay-bubble-text 文案、display:none 隐藏。nil=预览无 CSS。
    var cssStyle: ReaderCSSStyle? = nil
    var cssOverall: ReaderCSSStyle? = nil

    private var hot: Bool { config.isHot(count: count) }
    private var cssShape: String? {
        guard let value = cssStyle?["-cay-bubble"]
            ?? cssOverall?["-cay-bubble"] else { return nil }
        if value.contains("对话气泡") { return "dialogue" }
        if value.contains("胶囊") { return "capsule" }
        if value.contains("纯数字") { return "plain" }
        return nil
    }
    private var shapeStyle: String {
        cssShape ?? config.effectiveStyle(count: count)
    }
    private var cssLabel: String? {
        guard let value = cssStyle?["-cay-bubble-text"]
            ?? cssOverall?["-cay-bubble-text"] else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased() == "none" { return "" }
        return trimmed.trimmingCharacters(
            in: CharacterSet(charactersIn: "\"'"))
            .replacingOccurrences(of: "{{count}}", with: String(count))
    }
    private var cssImageURL: String? {
        let bubbleValue = cssStyle?["-cay-bubble"]
            ?? cssOverall?["-cay-bubble"]
        return ReaderCSSContent.urlInner(bubbleValue)
            ?? ReaderCSSContent.urlInner(
                cssStyle?["-cay-bubble-image"]
                ?? cssOverall?["-cay-bubble-image"]
                ?? cssStyle?["background-image"]
                ?? cssOverall?["background-image"])
    }
    private var cssFontScale: CGFloat {
        guard let size = cssStyle?.length(
            "font-size", baseFontSize: 16,
            viewport: UIScreen.main.bounds.size) else { return 1 }
        return CGFloat(min(2, max(0.5, size / 12)))
    }
    private var cssCornerRadius: CGFloat? {
        guard let style = cssStyle else { return nil }
        let values = ReaderCSSRegionValues(style: style, baseFontSize: 12)
        return values.hasShape ? values.cornerRadius : nil
    }
    private var cssHidden: Bool {
        if cssStyle?.isHidden == true { return true }
        let value = (cssStyle?["-cay-bubble"]
            ?? cssOverall?["-cay-bubble"] ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        return value == "none"
    }

    private var textColor: Color {
        if let color = cssStyle?.swiftUIColor("-cay-bubble-number-color") {
            return color
        }
        if hot { return config.followTheme ? palette.onAccent : .white }
        return config.followTheme ? palette.accent
            : (palette.isDark ? Color(white: 0.85) : Color(white: 0.35))
    }
    private var tintColor: Color {
        if let color = cssStyle?.swiftUIColor("color")
            ?? cssStyle?.swiftUIColor("background-color")
            ?? cssStyle?.swiftUIColor("background") {
            return color
        }
        if hot { return config.followTheme ? palette.accent : .orange }
        return config.followTheme ? palette.bubbleTint
            : (palette.isDark ? Color(white: 0.32) : Color(white: 0.92))
    }
    private var strokeColor: Color {
        if hot { return tintColor }
        return config.followTheme ? palette.accent.opacity(0.55)
            : textColor.opacity(0.45)
    }

    var body: some View {
        if cssHidden {
            EmptyView()
        } else if let cssImageURL {
            // 图片气泡：图作底、数字居中叠（与卷页位图同口径）。
            ZStack {
                Image(uiImage: ReaderCSSImageLoader.shared.image(
                    for: cssImageURL, count: count,
                    colorHex: UIColor(textColor).cssHexString))
                    .resizable()
                    .scaledToFit()
                    .frame(height: 26 * cssFontScale)
                Text(cssLabel ?? config.label(count: count))
                    .font(.system(size: 12 * cssFontScale,
                                  weight: .semibold))
                    .foregroundStyle(textColor)
            }
        } else {
            bubbleBody
        }
    }

    @ViewBuilder
    private var bubbleBody: some View {
        let text = Text(cssLabel ?? config.label(count: count))
            .font(.system(size: 12 * cssFontScale, weight: .semibold))
            .foregroundStyle(textColor)
        if let radius = cssCornerRadius, radius < 999 {
            // border-radius 显式半径：圆角矩形（两边都接）。
            text
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(tintColor, in: RoundedRectangle(
                    cornerRadius: radius, style: .continuous))
                .overlay(RoundedRectangle(
                    cornerRadius: radius, style: .continuous)
                    .strokeBorder(strokeColor))
        } else {
            switch shapeStyle {
            case "capsule":
                text
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(tintColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(strokeColor))
            case "plain":
                text
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            default:
                // 对话气泡：尾巴占底部 6pt，下 padding 补 6pt（与原气泡一致）。
                text
                    .padding(.horizontal, 10)
                    .padding(.top, 5)
                    .padding(.bottom, 11)
                    .background(tintColor, in: DpBubbleShape())
                    .overlay(DpBubbleShape().strokeBorder(strokeColor))
            }
        }
    }
}

// MARK: - 热评卡模板

/// 热评卡模板参数（胖虎自定 JSON，与孤岛模板不互通）。
/// 尺寸字段：圆角/边框/内边距/头像/标签/显示用户——改了进 sizeKey；
/// 颜色字段（hex，空 = 跟随主题 palette）只进 fullKey，换色走 recolor。
struct HotCardTemplate: Codable, Equatable {
    var name: String = "默认"
    var label: String = "热评"
    var cornerRadius: Double = 18
    var borderWidth: Double = 1
    var paddingH: Double = 12
    var paddingV: Double = 6
    var showAvatar: Bool = true
    var showUser: Bool = false
    var showLabel: Bool = true
    /// 背景色 hex（如 #FFF3E0），空 = 跟随主题 hotCardFill。
    var backgroundHex: String = ""
    /// 正文色 hex，空 = 跟随主题 text。
    var textHex: String = ""
    /// 边框色 hex，空 = 跟随主题 accent 55%。
    var borderHex: String = ""

    /// 钳制到安全范围：导入的 JSON 数值再离谱也不把卡片撑爆/画没。
    var clamped: HotCardTemplate {
        var copy = self
        copy.name = String(name.prefix(24)).isEmpty ? "自定" : String(name.prefix(24))
        copy.label = String(label.prefix(6))
        copy.cornerRadius = min(32, max(0, cornerRadius))
        copy.borderWidth = min(4, max(0, borderWidth))
        copy.paddingH = min(28, max(4, paddingH))
        copy.paddingV = min(24, max(2, paddingV))
        for keyPath in [\HotCardTemplate.backgroundHex, \.textHex, \.borderHex] {
            let value = copy[keyPath: keyPath].trimmingCharacters(in: .whitespaces)
            copy[keyPath: keyPath] = Color(hex: value) != nil ? value : ""
        }
        return copy
    }

    var sizeKey: String {
        ["hot", label, String(cornerRadius), String(borderWidth),
         String(paddingH), String(paddingV),
         showAvatar ? "avatar" : "noAvatar",
         showUser ? "user" : "noUser",
         showLabel ? "label" : "noLabel"].joined(separator: "|")
    }
    /// 全量指纹（含颜色）：卡片位图 identity 用，改色也重渲位图。
    var fullKey: String {
        sizeKey + "|" + [backgroundHex, textHex, borderHex].joined(separator: "|")
    }

    func backgroundColor(palette: ReaderPalette) -> Color {
        Color(hex: backgroundHex) ?? palette.hotCardFill
    }
    func textColor(palette: ReaderPalette) -> Color {
        Color(hex: textHex) ?? palette.text
    }
    func borderColor(palette: ReaderPalette) -> Color {
        Color(hex: borderHex) ?? palette.accent.opacity(0.55)
    }

    /// 导出 JSON（自定格式，注明与孤岛不互通见面板脚注）。
    func exportData() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(clamped)
    }

    /// 导入 JSON：字段缺失用默认值补齐（宽容解码），类型不对整份拒绝。
    static func importData(_ data: Data) -> Result<HotCardTemplate, HotTemplateImportError> {
        guard data.count <= 64 * 1024 else { return .failure(.tooLarge) }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return .failure(.notJSON)
        }
        // 只认已知字段，未知字段忽略；已知字段类型不对直接报错，不静默吞。
        var template = HotCardTemplate()
        template.name = "自定"
        func string(_ key: String) -> String? {
            guard let value = dict[key] else { return nil }
            return value as? String
        }
        func number(_ key: String) -> Double? {
            guard let value = dict[key] else { return nil }
            return (value as? NSNumber)?.doubleValue
        }
        func bool(_ key: String) -> Bool? {
            guard let value = dict[key] else { return nil }
            return value as? Bool
        }
        let stringKeys = ["name", "label", "backgroundHex", "textHex", "borderHex"]
        let numberKeys = ["cornerRadius", "borderWidth", "paddingH", "paddingV"]
        let boolKeys = ["showAvatar", "showUser", "showLabel"]
        for key in stringKeys where dict[key] != nil && string(key) == nil {
            return .failure(.badField(key))
        }
        for key in numberKeys where dict[key] != nil && number(key) == nil {
            return .failure(.badField(key))
        }
        for key in boolKeys where dict[key] != nil && bool(key) == nil {
            return .failure(.badField(key))
        }
        if let value = string("name") { template.name = value }
        if let value = string("label") { template.label = value }
        if let value = number("cornerRadius") { template.cornerRadius = value }
        if let value = number("borderWidth") { template.borderWidth = value }
        if let value = number("paddingH") { template.paddingH = value }
        if let value = number("paddingV") { template.paddingV = value }
        if let value = bool("showAvatar") { template.showAvatar = value }
        if let value = bool("showUser") { template.showUser = value }
        if let value = bool("showLabel") { template.showLabel = value }
        if let value = string("backgroundHex") { template.backgroundHex = value }
        if let value = string("textHex") { template.textHex = value }
        if let value = string("borderHex") { template.borderHex = value }
        return .success(template.clamped)
    }
}

enum HotTemplateImportError: Error, LocalizedError {
    case tooLarge
    case notJSON
    case badField(String)
    var errorDescription: String? {
        switch self {
        case .tooLarge: return "模板文件太大（上限 64KB）"
        case .notJSON: return "不是有效的模板 JSON"
        case .badField(let key): return "字段 \(key) 类型不对"
        }
    }
}

enum HotCardTemplateStore {
    /// 内置预设（id, 模板）。默认 = 改版前热评卡原样。
    static let presets: [(id: String, template: HotCardTemplate)] = [
        ("default", HotCardTemplate()),
        ("compact", HotCardTemplate(
            name: "紧凑", label: "热评", cornerRadius: 12, borderWidth: 1,
            paddingH: 10, paddingV: 4, showAvatar: false, showUser: false,
            showLabel: true)),
        ("card", HotCardTemplate(
            name: "卡片", label: "神评", cornerRadius: 22, borderWidth: 1.5,
            paddingH: 16, paddingV: 12, showAvatar: true, showUser: true,
            showLabel: true)),
        ("minimal", HotCardTemplate(
            name: "极简", label: "", cornerRadius: 8, borderWidth: 0,
            paddingH: 8, paddingV: 4, showAvatar: false, showUser: false,
            showLabel: false)),
    ]

    /// 当前生效模板：preset=custom 时读自定 JSON，解不出来回落默认预设
    ///（坏数据不把热评卡画没）；未知 preset id 同样回落默认。
    static func current(defaults: UserDefaults = .standard) -> HotCardTemplate {
        let presetID = defaults.string(forKey: "reader.hotTemplate.preset") ?? "default"
        return effective(presetID: presetID,
                         customJSON: defaults.string(forKey: "reader.hotTemplate.customJSON") ?? "")
    }

    static func effective(presetID: String, customJSON: String) -> HotCardTemplate {
        if presetID == "custom" {
            if let data = customJSON.data(using: .utf8),
               case .success(let template) = HotCardTemplate.importData(data) {
                return template
            }
            return HotCardTemplate()
        }
        return presets.first(where: { $0.id == presetID })?.template ?? HotCardTemplate()
    }

    static func customJSON(for template: HotCardTemplate) -> String {
        guard let data = template.exportData(),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }
}

// MARK: - 面板打开高度 / 左滑关评论面板

/// 面板打开高度（设置→操作）：medium 中（默认）/ large 大 /
/// remember 记住上次（per-sheet 存 reader.panel.lastDetent.<id>）。
/// 只决定打开时落在哪档，用户仍可拖动切换；remember 时拖动结果落盘。
struct ReaderPanelDetentsModifier: ViewModifier {
    let sheetID: String
    @AppStorage("reader.panel.heightMode") private var heightMode = "medium"
    @State private var selection: PresentationDetent
    @State private var didInit = false

    init(sheetID: String) {
        self.sheetID = sheetID
        // 打开即落目标档，不先中档再跳大档。
        let defaults = UserDefaults.standard
        switch defaults.string(forKey: "reader.panel.heightMode") ?? "medium" {
        case "large":
            _selection = State(initialValue: .large)
        case "remember":
            let saved = defaults.string(forKey: "reader.panel.lastDetent.\(sheetID)")
            _selection = State(initialValue: saved == "large" ? .large : .medium)
        default:
            _selection = State(initialValue: .medium)
        }
    }

    func body(content: Content) -> some View {
        content
            .presentationDetents([.medium, .large], selection: $selection)
            .onAppear {
                guard !didInit else { return }
                didInit = true
                switch heightMode {
                case "large":
                    selection = .large
                case "remember":
                    let saved = UserDefaults.standard.string(
                        forKey: "reader.panel.lastDetent.\(sheetID)")
                    selection = saved == "large" ? .large : .medium
                default:
                    selection = .medium
                }
            }
            .onChange(of: selection) { _, newValue in
                guard heightMode == "remember" else { return }
                UserDefaults.standard.set(
                    newValue == .large ? "large" : "medium",
                    forKey: "reader.panel.lastDetent.\(sheetID)")
            }
    }
}

/// 左滑关评论面板（设置→操作，默认关）：作用于段评/热评/本章说 sheet。
/// simultaneous 手势不抢纵向滚动与下拉关闭；只认明显横向左滑
///（dx < -70 且横向占优），列表内横滑/楼中楼点按不受影响。
struct SwipeLeftCloseModifier: ViewModifier {
    let onClose: () -> Void
    @AppStorage("reader.panel.swipeLeftCloseComments") private var enabled = false

    func body(content: Content) -> some View {
        if enabled {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 30).onEnded { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard dx < -70, abs(dx) > abs(dy) * 1.5 else { return }
                    onClose()
                }
            )
        } else {
            content
        }
    }
}

extension View {
    func readerPanelDetents(id: String) -> some View {
        modifier(ReaderPanelDetentsModifier(sheetID: id))
    }
    func swipeLeftCloseComments(onClose: @escaping () -> Void) -> some View {
        modifier(SwipeLeftCloseModifier(onClose: onClose))
    }
}
