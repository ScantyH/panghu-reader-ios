import Foundation
import SwiftUI
import UIKit

/// 六期 CSS-4 区域消费层：把 ReaderCSSSheet 求值结果套到任意
/// SwiftUI 视图上（书架/发现/搜索/评论/楼中楼/播放/有声/听书）。
/// 独立 struct，不进各页 body 类型链深处（防栈溢出前科）。
/// 硬口径：空 CSS 完全透传（逐字不变）；解析/脚本/联网出错的
/// 声明在求值期已被丢弃，这里再解析不出就回退底座，绝不白屏；
/// display:none 移除、visibility:hidden 占位透明。
/// 阅读区读 reader.theme、应用区读 app.theme，指定边为空回退
/// 另一边（ReaderCSSRegionResolver.sheet 旧签名内实现）。
/// 模式条件靠 extra 进 ctx（如 mode=search/layout=grid），
/// 属性条件选择器与 :js/@if 同源求值。

/// 一处区域样式的类型化取值（order 等非视觉属性也从这里读，
/// 调用方需要真排序时按 order 自行排，modifier 只做
/// layoutPriority 近似）。
struct ReaderCSSRegionValues {
    let style: ReaderCSSStyle
    var baseFontSize: Double = 16
    var viewport: CGSize = UIScreen.main.bounds.size

    /// 无可消费声明（只剩 ::match/::before 载荷键等）= 透传。
    var isEmpty: Bool {
        style.values.keys.allSatisfy { $0.hasPrefix("-panghu-") }
    }
    var isHidden: Bool { style.isHidden }
    var isInvisible: Bool { style.isInvisible }

    func raw(_ name: String) -> String? {
        style.values[name]?.trimmingCharacters(in: .whitespaces)
    }
    func length(_ name: String, percentBase: Double? = nil) -> CGFloat? {
        style.length(name, baseFontSize: baseFontSize,
                     percentBase: percentBase, viewport: viewport)
            .map { CGFloat($0) }
    }
    func color(_ names: [String]) -> Color? {
        for name in names {
            if let value = raw(name)?.lowercased(),
               value == "currentcolor" || value == "inherit" { continue }
            if let color = style.swiftUIColor(name) { return color }
        }
        return nil
    }
    func number(_ name: String) -> Double? { style.number(name) }

    var foreground: Color? { color(["color"]) }
    var backgroundColor: Color? {
        color(["background-color", "background"])
    }
    var backgroundImageURL: String? { style.backgroundImageURL }
    var backgroundOpacity: Double {
        let value = number("-cay-background-opacity")
            ?? number("background-opacity") ?? 1
        return min(1, max(0, value))
    }
    var isGlass: Bool {
        if let value = raw("background-glass")?.lowercased() {
            return !(value == "0" || value == "false" || value == "none")
        }
        if raw("-cay-glass-variant") != nil
            || raw("-cay-glass-tint") != nil { return true }
        let background = raw("background")?.lowercased() ?? ""
        return background == "glass" || background == "liquid-glass"
    }
    var glassTint: Color? {
        color(["-cay-glass-tint", "background-color", "background"])
    }
    var glassVariant: String {
        (raw("-cay-glass-variant") ?? "regular").lowercased()
    }

    /// 形状：capsule 属性 / -cay-shape / border-radius: capsule|50%
    /// → 胶囊；circle → 圆；其余圆角矩形（半径取 border-radius 首值）。
    var isCapsule: Bool {
        for name in ["capsule", "-cay-capsule"] {
            if let value = raw(name)?.lowercased() {
                return !(value == "0" || value == "false" || value == "none")
            }
        }
        if (raw("-cay-shape")?.lowercased() ?? "") == "capsule"
            || (raw("-cay-shape")?.lowercased() ?? "") == "pill" {
            return true
        }
        let radius = (raw("border-radius") ?? "").lowercased()
        return radius == "capsule" || radius == "pill" || radius == "50%"
    }
    var isCircle: Bool {
        (raw("-cay-shape")?.lowercased() ?? "") == "circle"
    }
    var cornerRadius: CGFloat {
        if isCapsule || isCircle { return 999 }
        guard let value = raw("border-radius") else { return 0 }
        let first = value.split(separator: " ").first.map(String.init) ?? value
        if first.hasSuffix("%") {
            // 非 50% 的百分比半径按视口宽近似（无元素尺寸可参照）。
            return (Double(first.dropLast()) ?? 0) / 100
                * viewport.width / 4
        }
        return ReaderCSSValue.length(
            first, baseFontSize: baseFontSize,
            percentBase: baseFontSize, viewport: viewport)
            .map { CGFloat(max(0, $0)) } ?? 0
    }
    var hasShape: Bool {
        raw("border-radius") != nil || raw("-cay-shape") != nil
            || raw("capsule") != nil || raw("-cay-capsule") != nil
    }

    var fontSize: CGFloat? { length("font-size") }
    var font: Font? {
        let family = raw("font-family")?
            .split(separator: ",").first
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")) }
        let weight = Self.fontWeight(raw("font-weight"))
        let italic = ["italic", "oblique"].contains(
            (raw("font-style") ?? "").lowercased())
        guard fontSize != nil || family != nil || weight != nil || italic
        else { return nil }
        let size = fontSize ?? CGFloat(baseFontSize)
        var font: Font
        switch (family ?? "").lowercased() {
        case "", "sans-serif", "system", "-apple-system":
            font = .system(size: size, weight: weight ?? .regular)
        case "serif", "songti", "songti sc":
            font = .system(size: size, weight: weight ?? .regular,
                           design: .serif)
        case "monospace", "mono":
            font = .system(size: size, weight: weight ?? .regular,
                           design: .monospaced)
        case "rounded":
            font = .system(size: size, weight: weight ?? .regular,
                           design: .rounded)
        default:
            if let name = family, UIFont(name: name, size: size) != nil {
                font = .custom(name, size: size)
                if let weight { font = font.weight(weight) }
            } else {
                // 字体不存在回退系统字，不白屏不丢字。
                font = .system(size: size, weight: weight ?? .regular)
            }
        }
        if italic { font = font.italic() }
        return font
    }
    static func fontWeight(_ raw: String?) -> Font.Weight? {
        guard let value = raw?.lowercased() else { return nil }
        switch value {
        case "normal", "regular": return .regular
        case "bold": return .bold
        case "semibold", "semi-bold", "demi-bold": return .semibold
        case "medium": return .medium
        case "light": return .light
        case "thin": return .thin
        case "ultralight", "extra-light": return .ultraLight
        case "heavy", "extra-bold", "extrabold": return .heavy
        case "black": return .black
        default:
            guard let number = Double(value) else { return nil }
            switch number {
            case ..<250: return .thin
            case ..<350: return .light
            case ..<450: return .regular
            case ..<550: return .medium
            case ..<650: return .semibold
            case ..<750: return .bold
            case ..<850: return .heavy
            default: return .black
            }
        }
    }

    var letterSpacing: CGFloat? { length("letter-spacing") }
    /// line-height：无单位 ≤4 按倍数，其余按长度；转 SwiftUI
    /// lineSpacing（行高 - 字号，下限 0）。
    var lineSpacing: CGFloat? {
        guard let value = raw("line-height")?.lowercased(),
              value != "normal" else { return nil }
        let size = Double(fontSize ?? CGFloat(baseFontSize))
        if let multiplier = Double(value), multiplier <= 4 {
            return CGFloat(max(0, multiplier * size - size))
        }
        return length("line-height").map {
            CGFloat(max(0, Double($0) - size))
        }
    }
    var textAlignment: TextAlignment? {
        switch (raw("text-align") ?? "").lowercased() {
        case "center": return .center
        case "right", "end": return .trailing
        case "left", "start", "justify": return .leading
        default: return nil
        }
    }
    var frameAlignment: Alignment? {
        switch textAlignment {
        case .center: return .center
        case .trailing: return .trailing
        case .leading: return .leading
        case nil: return nil
        }
    }
    var lineLimit: Int? {
        for name in ["line-clamp", "-webkit-line-clamp", "max-lines"] {
            if let value = raw(name)?.lowercased() {
                if value == "none" { return nil }
                if let count = Int(value), count > 0 { return count }
            }
        }
        return nil
    }

    func insets(_ prefix: String) -> EdgeInsets? {
        let top = length("\(prefix)-top")
        let right = length("\(prefix)-right")
        let bottom = length("\(prefix)-bottom")
        let left = length("\(prefix)-left")
        guard top != nil || right != nil || bottom != nil || left != nil
        else { return nil }
        return EdgeInsets(top: top ?? 0, leading: left ?? 0,
                          bottom: bottom ?? 0, trailing: right ?? 0)
    }
    var padding: EdgeInsets? { insets("padding") }
    var margin: EdgeInsets? { insets("margin") }

    var borderWidth: CGFloat? {
        if (raw("border-style") ?? "").lowercased() == "none" { return 0 }
        let widths = ["border-width", "border-top-width",
                      "border-right-width", "border-bottom-width",
                      "border-left-width"].compactMap { length($0) }
        // 四边不等宽时 SwiftUI 无单边描边，取最大边近似（汇报列明）。
        return widths.max()
    }
    var borderColor: Color? {
        color(["border-color", "border-top-color", "border-right-color",
               "border-bottom-color", "border-left-color", "color"])
    }
    var borderDashed: Bool {
        ["dashed", "dotted"].contains(
            (raw("border-style") ?? "").lowercased())
    }

    var opacity: Double? {
        number("opacity").map { min(1, max(0, $0)) }
    }
    var zIndex: Double? { number("z-index") }
    /// order：modifier 用 layoutPriority(-order) 近似；真排序
    /// 调用方读本值自行排（Values 入口）。
    var order: Double? { number("order") }
    var pointerEventsNone: Bool {
        (raw("pointer-events") ?? "").lowercased() == "none"
    }

    var width: CGFloat? { length("width", percentBase: Double(viewport.width)) }
    var height: CGFloat? { length("height", percentBase: Double(viewport.height)) }
    var minWidth: CGFloat? { length("min-width", percentBase: Double(viewport.width)) }
    var maxWidth: CGFloat? { length("max-width", percentBase: Double(viewport.width)) }
    var minHeight: CGFloat? { length("min-height", percentBase: Double(viewport.height)) }
    var maxHeight: CGFloat? { length("max-height", percentBase: Double(viewport.height)) }
    var hasFrame: Bool {
        width != nil || height != nil || minWidth != nil
            || maxWidth != nil || minHeight != nil || maxHeight != nil
    }

    /// transform + 独立 scale/rotate/translate 属性合并。
    var scaleX: CGFloat {
        var value: CGFloat = 1
        if let rawScale = raw("scale") {
            let parts = rawScale.split(separator: " ").map(String.init)
            if let first = parts.first, let number = Double(first) {
                value *= CGFloat(number)
            }
        }
        for (name, args) in Self.functions(raw("transform")) {
            if name == "scale", let first = args.first,
               let number = Double(first) { value *= CGFloat(number) }
            if name == "scalex", let first = args.first,
               let number = Double(first) { value *= CGFloat(number) }
        }
        return value
    }
    var scaleY: CGFloat {
        var value: CGFloat = 1
        if let rawScale = raw("scale") {
            let parts = rawScale.split(separator: " ").map(String.init)
            let picked = parts.count > 1 ? parts[1] : parts.first
            if let picked, let number = Double(picked) {
                value *= CGFloat(number)
            }
        }
        for (name, args) in Self.functions(raw("transform")) {
            if name == "scale" {
                let picked = args.count > 1 ? args[1] : args.first
                if let picked, let number = Double(picked) {
                    value *= CGFloat(number)
                }
            }
            if name == "scaley", let first = args.first,
               let number = Double(first) { value *= CGFloat(number) }
        }
        return value
    }
    var rotationDegrees: Double {
        var value = Self.angle(raw("rotate")) ?? 0
        for (name, args) in Self.functions(raw("transform"))
        where name == "rotate" {
            value += Self.angle(args.first) ?? 0
        }
        return value
    }
    var translateX: CGFloat {
        var value = length("translate-x") ?? length("-cay-translate-x") ?? 0
        if let rawTranslate = raw("translate") {
            let parts = rawTranslate.split(separator: " ").map(String.init)
            if let first = parts.first {
                value += ReaderCSSValue.length(
                    first, baseFontSize: baseFontSize,
                    percentBase: Double(viewport.width),
                    viewport: viewport).map { CGFloat($0) } ?? 0
            }
        }
        for (name, args) in Self.functions(raw("transform")) {
            if name == "translate" || name == "translatex",
               let first = args.first {
                value += ReaderCSSValue.length(
                    first, baseFontSize: baseFontSize,
                    percentBase: Double(viewport.width),
                    viewport: viewport).map { CGFloat($0) } ?? 0
            }
        }
        return value
    }
    var translateY: CGFloat {
        var value = length("translate-y") ?? length("-cay-translate-y") ?? 0
        if let rawTranslate = raw("translate") {
            let parts = rawTranslate.split(separator: " ").map(String.init)
            if parts.count > 1 {
                value += ReaderCSSValue.length(
                    parts[1], baseFontSize: baseFontSize,
                    percentBase: Double(viewport.height),
                    viewport: viewport).map { CGFloat($0) } ?? 0
            }
        }
        for (name, args) in Self.functions(raw("transform")) {
            if name == "translate", args.count > 1 {
                value += ReaderCSSValue.length(
                    args[1], baseFontSize: baseFontSize,
                    percentBase: Double(viewport.height),
                    viewport: viewport).map { CGFloat($0) } ?? 0
            }
            if name == "translatey", let first = args.first {
                value += ReaderCSSValue.length(
                    first, baseFontSize: baseFontSize,
                    percentBase: Double(viewport.height),
                    viewport: viewport).map { CGFloat($0) } ?? 0
            }
        }
        return value
    }
    var hasTransform: Bool {
        raw("transform") != nil || raw("scale") != nil
            || raw("rotate") != nil || raw("translate") != nil
            || raw("translate-x") != nil || raw("translate-y") != nil
            || raw("-cay-translate-x") != nil
            || raw("-cay-translate-y") != nil
    }

    /// filter：blur(px)/brightness/contrast/saturate/grayscale，
    /// 百分比与小数两写法都认；drop-shadow/hue-rotate/invert/
    /// sepia/opacity() 未消费（汇报列明）。
    func filterValue(_ name: String) -> Double? {
        for (fn, args) in Self.functions(raw("filter")) where fn == name {
            guard let first = args.first else { return nil }
            if first.hasSuffix("%") {
                return Double(first.dropLast()).map { $0 / 100 }
            }
            if name == "blur" {
                return ReaderCSSValue.length(
                    first, baseFontSize: baseFontSize,
                    percentBase: baseFontSize, viewport: viewport)
            }
            return Double(first)
        }
        return nil
    }

    /// box-shadow: [inset] x y blur [spread] color（颜色可在前/后）。
    /// inset/spread 未消费（SwiftUI 无内阴影），取外阴影近似。
    var shadow: (color: Color, radius: CGFloat, x: CGFloat, y: CGFloat)? {
        guard let value = raw("box-shadow"),
              value.lowercased() != "none" else { return nil }
        let first = ReaderCSSValue.splitTopLevel(value, separator: ",").first ?? value
        var lengths: [CGFloat] = []
        var shadowColor: Color?
        for token in Self.tokens(first) {
            let lower = token.lowercased()
            if lower == "inset" { continue }
            if let color = ReaderCSSValue.color(token) {
                shadowColor = Color(color)
            } else if let length = ReaderCSSValue.length(
                token, baseFontSize: baseFontSize,
                percentBase: baseFontSize, viewport: viewport) {
                lengths.append(CGFloat(length))
            }
        }
        guard lengths.count >= 2 else { return nil }
        return (shadowColor ?? Color.black.opacity(0.25),
                lengths.count > 2 ? max(0, lengths[2] / 2) : 0,
                lengths[0], lengths[1])
    }

    static func angle(_ raw: String?) -> Double? {
        guard let value = raw?.lowercased()
            .trimmingCharacters(in: .whitespaces) else { return nil }
        if value.hasSuffix("deg") { return Double(value.dropLast(3)) }
        if value.hasSuffix("rad") {
            return Double(value.dropLast(3)).map { $0 * 180 / .pi }
        }
        if value.hasSuffix("turn") {
            return Double(value.dropLast(4)).map { $0 * 360 }
        }
        return Double(value)
    }

    /// 函数串解析：scale(1.2) rotate(3deg) → [(名, 参数)]。
    static func functions(_ raw: String?) -> [(String, [String])] {
        guard let value = raw else { return [] }
        var result: [(String, [String])] = []
        var rest = value[...]
        while let open = rest.firstIndex(of: "(") {
            let name = rest[..<open]
                .split(separator: " ").last.map(String.init)?
                .lowercased() ?? ""
            var depth = 0
            var close: String.Index?
            var i = open
            while i < rest.endIndex {
                if rest[i] == "(" { depth += 1 }
                if rest[i] == ")" {
                    depth -= 1
                    if depth == 0 { close = i; break }
                }
                i = rest.index(after: i)
            }
            guard let close else { break }
            let inner = String(rest[rest.index(after: open)..<close])
            let args = inner
                .split(whereSeparator: { $0 == "," || $0 == " " })
                .map(String.init).filter { !$0.isEmpty }
            if !name.isEmpty { result.append((name, args)) }
            rest = rest[rest.index(after: close)...]
        }
        return result
    }

    /// 顶层空白分词（rgb()/url() 内空格不拆）。
    static func tokens(_ value: String) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        for character in value {
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if character.isWhitespace && depth == 0 {
                if !current.isEmpty { result.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Values 入口：不套 modifier、只读值（order 真排序、
    /// 调用方自绘时用）。dark 不传按 extra["dark"] / 系统深浅
    /// 由调用方给（本入口无 Environment）。
    @MainActor
    static func values(region: ReaderCSSRegion, part: String? = nil,
                       extra: [String: String] = [:],
                       baseFontSize: Double = 16,
                       dark: Bool = false) -> ReaderCSSRegionValues {
        let sheet = ReaderCSSRegionResolver.sheet(region: region, dark: dark)
        // extra 补 region/part（不覆盖调用方同名键），字段同步
        // 赋值：[part=item]/ctx.region 与 extra 口径一致。
        var mergedExtra = extra
        if mergedExtra["region"] == nil {
            mergedExtra["region"] = region.rawValue
        }
        if mergedExtra["part"] == nil {
            mergedExtra["part"] = part ?? ""
        }
        let context = ReaderCSSContext(
            text: extra["text"] ?? "",
            count: Int(extra["count"] ?? "") ?? 0,
            index: Int(extra["index"] ?? "") ?? 0,
            total: Int(extra["total"] ?? "") ?? 1,
            dark: dark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            // pageMode 中央注入：调用方没传时读真实翻页模式，
            // [pageMode=scroll] 不再恒假（此前恒 "curl"）。
            pageMode: extra["pageMode"]
                ?? UserDefaults.standard.string(forKey: "reader.turnMode")
                ?? "curl",
            extra: mergedExtra,
            region: region.rawValue,
            part: part ?? "")
        // part 原样传：.card/.main 不再折叠成整体 nil，
        // part="card" 独立求值（.card 规则在匹配层同时认
        // 整体与同名 part，旧主题不崩，见 ReaderCSS 兼容层）。
        return ReaderCSSRegionValues(
            style: sheet.resolve(part: part, context: context,
                                 baseFontSize: baseFontSize),
            baseFontSize: baseFontSize)
    }
}

/// 文字处直消费组件：modifier 套外层会被内层 Text 的显式
/// .font/.foregroundStyle 压掉（SwiftUI 环境值内层优先），
/// 凡文字自带样式的 part 改用本组件在 Text 处取值：
/// CSS 有声明用 CSS，没有用调用方兜底（字体/颜色/行数）。
/// baseFontSize 必须传该文字真实字号，否则只写 font-weight
/// 时会按默认 16 造字号撑大 caption 类小字。
struct ReaderCSSRegionText: View {
    let text: String
    let region: ReaderCSSRegion
    var part: String?
    var extra: [String: String] = [:]
    var baseFontSize: Double = 16
    var fallbackFont: Font
    var fallbackColor: Color
    var fallbackLineLimit: Int?
    /// 直 resolve 入口（阅读器内 css 已打包时传 sheet，
    /// 不读 Resolver 防串 app 主题）；nil 走区域求值。
    var sheet: ReaderCSSSheet?
    var dark: Bool = false
    var pageMode: String?

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("reader.turnMode") private var turnMode = "curl"
    @ObservedObject private var overlays = ReaderThemeOverlayStore.shared

    private var values: ReaderCSSRegionValues {
        _ = overlays.remoteRevision
        var merged = extra
        if merged["pageMode"] == nil {
            merged["pageMode"] = pageMode ?? turnMode
        }
        if let sheet {
            var context = ReaderCSSContext(
                text: merged["text"] ?? text,
                count: Int(merged["count"] ?? "") ?? 0,
                index: Int(merged["index"] ?? "") ?? 0,
                total: Int(merged["total"] ?? "") ?? 1,
                dark: dark,
                width: Double(UIScreen.main.bounds.width),
                height: Double(UIScreen.main.bounds.height),
                pageMode: merged["pageMode"] ?? "curl",
                extra: merged,
                region: region.rawValue,
                part: part ?? "")
            context.extra["region"] = region.rawValue
            context.extra["part"] = part ?? ""
            return ReaderCSSRegionValues(
                style: sheet.resolve(part: part, context: context,
                                     baseFontSize: baseFontSize),
                baseFontSize: baseFontSize)
        }
        let resolvedDark = merged["dark"].map {
            $0 == "1" || $0.lowercased() == "true"
        } ?? (colorScheme == .dark)
        return ReaderCSSRegionValues.values(
            region: region, part: part, extra: merged,
            baseFontSize: baseFontSize, dark: resolvedDark)
    }

    var body: some View {
        let values = values
        if values.isHidden {
            EmptyView()
        } else {
            Text(text)
                .font(values.font ?? fallbackFont)
                .foregroundStyle(values.foreground ?? fallbackColor)
                .lineLimit(values.lineLimit ?? fallbackLineLimit)
                .multilineTextAlignment(values.textAlignment ?? .leading)
                .tracking(values.letterSpacing ?? 0)
                .lineSpacing(values.lineSpacing ?? 0)
                .opacity(values.isInvisible ? 0 : (values.opacity ?? 1))
                .padding(values.padding ?? EdgeInsets())
                .background(values.backgroundColor?.opacity(
                    values.backgroundOpacity) ?? Color.clear)
        }
    }
}

struct ReaderCSSRegionModifier: ViewModifier {
    let region: ReaderCSSRegion
    var part: String?
    var extra: [String: String] = [:]
    var baseFontSize: Double = 16

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("reader.turnMode") private var turnMode = "curl"
    /// CSS 改动 / 远程样式到数时重算（空 CSS 时只是多一次观察）。
    @ObservedObject private var overlays = ReaderThemeOverlayStore.shared

    private var dark: Bool {
        if let value = extra["dark"]?.lowercased() {
            return value == "1" || value == "true"
        }
        return colorScheme == .dark
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        let values = currentValues
        if values.isEmpty {
            // 空 CSS 完全透传：不套任何 modifier，逐字不变。
            content
        } else if values.isHidden {
            EmptyView()
        } else {
            apply(values, to: AnyView(content))
        }
    }

    private var currentValues: ReaderCSSRegionValues {
        _ = overlays.remoteRevision
        var merged = extra
        if merged["pageMode"] == nil { merged["pageMode"] = turnMode }
        return ReaderCSSRegionValues.values(
            region: region, part: part, extra: merged,
            baseFontSize: baseFontSize, dark: dark)
    }

    private func apply(_ values: ReaderCSSRegionValues,
                       to input: AnyView) -> AnyView {
        var view = input
        if let font = values.font { view = AnyView(view.font(font)) }
        if let color = values.foreground {
            view = AnyView(view.foregroundStyle(color))
        }
        if let spacing = values.letterSpacing {
            view = AnyView(view.tracking(spacing))
        }
        if let spacing = values.lineSpacing {
            view = AnyView(view.lineSpacing(spacing))
        }
        if let alignment = values.textAlignment {
            view = AnyView(view.multilineTextAlignment(alignment))
        }
        if let limit = values.lineLimit {
            view = AnyView(view.lineLimit(limit))
        }
        if let padding = values.padding {
            view = AnyView(view.padding(padding))
        }
        if values.hasFrame {
            view = AnyView(view.frame(
                minWidth: values.minWidth, idealWidth: values.width,
                maxWidth: values.maxWidth ?? values.width,
                minHeight: values.minHeight, idealHeight: values.height,
                maxHeight: values.maxHeight ?? values.height,
                alignment: values.frameAlignment ?? .center))
        } else if let alignment = values.frameAlignment {
            view = AnyView(view.frame(maxWidth: .infinity,
                                      alignment: alignment))
        }
        view = background(values, to: view)
        if let margin = values.margin {
            view = AnyView(view.padding(margin))
        }
        if let opacity = values.opacity {
            view = AnyView(view.opacity(opacity))
        }
        if values.isInvisible {
            view = AnyView(view.opacity(0))
        }
        if values.hasTransform {
            view = AnyView(view
                .scaleEffect(x: values.scaleX, y: values.scaleY)
                .rotationEffect(.degrees(values.rotationDegrees))
                .offset(x: values.translateX, y: values.translateY))
        }
        if let blur = values.filterValue("blur"), blur > 0 {
            view = AnyView(view.blur(radius: CGFloat(blur)))
        }
        if let brightness = values.filterValue("brightness") {
            view = AnyView(view.brightness(brightness - 1))
        }
        if let contrast = values.filterValue("contrast") {
            view = AnyView(view.contrast(contrast))
        }
        if let saturate = values.filterValue("saturate") {
            view = AnyView(view.saturation(saturate))
        }
        if let grayscale = values.filterValue("grayscale") {
            view = AnyView(view.grayscale(min(1, max(0, grayscale))))
        }
        if let shadow = values.shadow {
            view = AnyView(view.shadow(color: shadow.color,
                                       radius: shadow.radius,
                                       x: shadow.x, y: shadow.y))
        }
        if let zIndex = values.zIndex {
            view = AnyView(view.zIndex(zIndex))
        }
        if let order = values.order {
            view = AnyView(view.layoutPriority(-order))
        }
        if values.pointerEventsNone {
            view = AnyView(view.allowsHitTesting(false))
        }
        return view
    }

    private func background(_ values: ReaderCSSRegionValues,
                            to input: AnyView) -> AnyView {
        var view = input
        let radius = values.cornerRadius
        if values.isGlass {
            var tint = values.glassTint
            if values.glassVariant == "clear" {
                tint = tint?.opacity(0.5)
            }
            if values.isCapsule {
                view = AnyView(view.panghuGlassCapsule(tint: tint))
            } else {
                view = AnyView(view.panghuGlass(
                    cornerRadius: values.hasShape ? radius : 16,
                    tint: tint))
            }
        } else if let urlString = values.backgroundImageURL {
            let contain = (values.raw("background-size") ?? "")
                .lowercased() == "contain"
            if let color = values.backgroundColor {
                view = AnyView(view.background(
                    color.opacity(values.backgroundOpacity)))
            }
            view = AnyView(view.background {
                ReaderCSSRegionBackgroundImage(
                    urlString: urlString, contain: contain)
                    .opacity(values.backgroundOpacity)
            })
        } else if let color = values.backgroundColor {
            view = AnyView(view.background(
                color.opacity(values.backgroundOpacity)))
        }
        if values.hasShape {
            if values.isCircle {
                view = AnyView(view.clipShape(Circle()))
            } else if values.isCapsule {
                view = AnyView(view.clipShape(Capsule()))
            } else {
                view = AnyView(view.clipShape(RoundedRectangle(
                    cornerRadius: radius, style: .continuous)))
            }
        }
        if let width = values.borderWidth, width > 0 {
            let color = values.borderColor ?? Color.primary.opacity(0.2)
            let style = StrokeStyle(
                lineWidth: width,
                dash: values.borderDashed ? [width * 3, width * 2] : [])
            if values.isCircle {
                view = AnyView(view.overlay {
                    Circle().strokeBorder(color, style: style)
                })
            } else if values.isCapsule {
                view = AnyView(view.overlay {
                    Capsule().strokeBorder(color, style: style)
                })
            } else {
                view = AnyView(view.overlay {
                    RoundedRectangle(cornerRadius: radius,
                                     style: .continuous)
                        .strokeBorder(color, style: style)
                })
            }
        }
        return view
    }
}

/// 背景图（asset:/data:/https:，远程未到先占位、到数通知重绘）。
private struct ReaderCSSRegionBackgroundImage: View {
    let urlString: String
    var contain: Bool = false
    @State private var revision = 0

    var body: some View {
        Image(uiImage: ReaderCSSImageLoader.shared.image(for: urlString))
            .resizable()
            .aspectRatio(contentMode: contain ? .fit : .fill)
            .clipped()
            .onReceive(NotificationCenter.default.publisher(
                for: .readerCSSRemoteDidUpdate)) { _ in
                revision += 1
            }
            .id(revision)
    }
}

extension View {
    /// 套区域 CSS（六期 CSS-4）：region 决定读哪边主题，
    /// part 为部分类名（body/header/menu/capsule/card…，
    /// nil = 整体），extra 进 ctx 做模式条件
    /// （如 ["mode": "search", "layout": "grid"]）。
    /// 空 CSS 完全透传。
    func readerCSSRegion(_ region: ReaderCSSRegion,
                         part: String? = nil,
                         extra: [String: String] = [:],
                         baseFontSize: Double = 16) -> some View {
        modifier(ReaderCSSRegionModifier(
            region: region, part: part, extra: extra,
            baseFontSize: baseFontSize))
    }
}
