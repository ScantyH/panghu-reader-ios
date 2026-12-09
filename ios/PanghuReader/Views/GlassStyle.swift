import SwiftUI
import UIKit

extension View {
    /// iOS 26 的系统 Liquid Glass 材质。自定义悬浮控件用它，
    /// 标准导航栏/标签栏/Sheet 由系统自动加玻璃，不需要手写。
    /// tint 跟随当前阅读背景（ReaderTheme.glassTint / ReaderView.glassTint
    /// 统一派生，任何卡片都不写死颜色）；nil 时用无 tint 的 .regular，
    /// 深色主题靠系统自适应变暗。
    /// iOS 18–25 没有玻璃：用 ultraThinMaterial（iOS 15+）+ tint 盖色兜底，
    /// 外观是磨砂不是真玻璃，但可读、不缺功能。
    @ViewBuilder
    func panghuGlass(cornerRadius: CGFloat = 22, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(.regular.tint(tint), in: .rect(cornerRadius: cornerRadius))
            } else {
                self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay {
                    if let tint {
                        RoundedRectangle(cornerRadius: cornerRadius).fill(tint)
                    }
                }
        }
    }

    /// 胶囊形玻璃（段评气泡用），tint 语义同 panghuGlass。
    /// iOS 18–25 兜底同上。
    @ViewBuilder
    func panghuGlassCapsule(tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(.regular.tint(tint), in: Capsule())
            } else {
                self.glassEffect(.regular, in: Capsule())
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    if let tint { Capsule().fill(tint) }
                }
        }
    }

    /// 任意形状的玻璃（段评气泡用 DpBubbleShape），tint 语义同 panghuGlass。
    /// iOS 18–25 兜底同上。
    @ViewBuilder
    func panghuGlass<S: Shape>(shape: S, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(.regular.tint(tint), in: shape)
            } else {
                self.glassEffect(.regular, in: shape)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    if let tint { shape.fill(tint) }
                }
        }
    }
}

/// 玻璃容器：iOS 26 把子视图的玻璃效果编组（多个玻璃连成一片时才需要）；
/// iOS 18–25 直接放子视图，子视图的 panghuGlass 各自走磨砂兜底。
struct PanghuGlassContainer<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer { content }
        } else {
            content
        }
    }
}

/// 整面玻璃底（sheet / 搜索列表的底）：iOS 26 用真玻璃；
/// iOS 18–25 用 ultraThinMaterial（iOS 15+），保证底色不透字、可读。
struct PanghuGlassBackground: View {
    var body: some View {
        if #available(iOS 26.0, *) {
            Rectangle().fill(.clear)
                .glassEffect(.regular, in: .rect(cornerRadius: 0))
                .ignoresSafeArea()
        } else {
            Rectangle().fill(.ultraThinMaterial)
                .ignoresSafeArea()
        }
    }
}

/// 段评气泡形状：胶囊 + 左下小尾巴（需求 4，对齐截图）。
/// 尾巴占 shape 底部 tailHeight，调用方给内容加等量 bottom padding，
/// 让文字居中在胶囊体内；tailTipX 是尾巴尖的横坐标。
struct DpBubbleShape: InsettableShape {
    var tailHeight: CGFloat = 6
    var tailWidth: CGFloat = 12
    var tailTipX: CGFloat = 26
    private var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> DpBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in inputRect: CGRect) -> Path {
        // strokeBorder 会先 inset(by: lineWidth / 2) 再描边；这里真正把
        // 轮廓向内收，描边才不会被玻璃形状边缘裁掉一半。
        let rect = inputRect.insetBy(dx: insetAmount, dy: insetAmount)
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let bodyHeight = max(0, rect.height - tailHeight)
        let r = max(0, min(bodyHeight, rect.width) / 2)
        let w = rect.width
        // 太窄时尾巴放不下，退化成普通胶囊，不画坏形状。
        guard w > 2 * r + tailWidth + 2, bodyHeight > 0 else {
            var fallback = Path()
            fallback.addRoundedRect(in: rect, cornerSize: CGSize(width: r, height: r))
            return fallback
        }
        let tipX = min(max(tailTipX, r + tailWidth / 2 + 1), w - r - tailWidth / 2 - 1)
        // 与卷页 dpAttachment 同一条轮廓：单条闭合路径（含尾巴），描边
        // 不会在尾巴根部多一条横线；用 UIBezierPath 构造，clockwise 语义
        // 与 UIKit 一致（y 向下、角度递增即顺时针），不依赖 SwiftUI addArc
        // 的方向约定。
        let bezier = UIBezierPath()
        bezier.move(to: CGPoint(x: r, y: 0))
        bezier.addLine(to: CGPoint(x: w - r, y: 0))
        bezier.addArc(withCenter: CGPoint(x: w - r, y: r), radius: r, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        bezier.addLine(to: CGPoint(x: w, y: bodyHeight - r))
        bezier.addArc(withCenter: CGPoint(x: w - r, y: bodyHeight - r), radius: r, startAngle: 0, endAngle: .pi / 2, clockwise: true)
        bezier.addLine(to: CGPoint(x: tipX + tailWidth / 2, y: bodyHeight))
        bezier.addLine(to: CGPoint(x: tipX, y: rect.height))
        bezier.addLine(to: CGPoint(x: tipX - tailWidth / 2, y: bodyHeight))
        bezier.addLine(to: CGPoint(x: r, y: bodyHeight))
        bezier.addArc(withCenter: CGPoint(x: r, y: bodyHeight - r), radius: r, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        bezier.addLine(to: CGPoint(x: 0, y: r))
        bezier.addArc(withCenter: CGPoint(x: r, y: r), radius: r, startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
        bezier.close()
        return Path(bezier.cgPath).offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

extension Color {
    /// 朝目标色混合 amount（0…1）：把底色加深/提亮 3–5% 用，
    /// 只做颜色值换算，不触碰视图、不进分页几何。
    func mixed(toward target: Color, amount: CGFloat) -> Color {
        let from = UIColor(self)
        let to = UIColor(target)
        var fr: CGFloat = 0, fg: CGFloat = 0, fb: CGFloat = 0, fa: CGFloat = 0
        var tr: CGFloat = 0, tg: CGFloat = 0, tb: CGFloat = 0, ta: CGFloat = 0
        guard from.getRed(&fr, green: &fg, blue: &fb, alpha: &fa),
              to.getRed(&tr, green: &tg, blue: &tb, alpha: &ta) else { return self }
        let a = min(1, max(0, amount))
        return Color(
            red: fr + (tr - fr) * a,
            green: fg + (tg - fg) * a,
            blue: fb + (tb - fb) * a,
            opacity: fa + (ta - fa) * a
        )
    }
}

extension Color {
    var rgbaComponents: (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return (0, 0, 0, 1)
        }
        return (r, g, b, a)
    }

    var relativeLuminance: Double {
        func linear(_ value: CGFloat) -> Double {
            let v = Double(value)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let c = rgbaComponents
        return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
    }

    func contrastRatio(with other: Color) -> Double {
        let a = relativeLuminance
        let b = other.relativeLuminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    var hexString: String {
        let c = rgbaComponents
        return String(
            format: "#%02X%02X%02X",
            Int((min(1, max(0, c.red)) * 255).rounded()),
            Int((min(1, max(0, c.green)) * 255).rounded()),
            Int((min(1, max(0, c.blue)) * 255).rounded())
        )
    }

    var quantizedSignature: String {
        let c = rgbaComponents
        return [c.red, c.green, c.blue, c.alpha]
            .map { String(Int(($0 * 255).rounded())) }
            .joined(separator: ",")
    }
}

/// 当前阅读背景派生的统一调色板：滚动真玻璃、卷页位图、sheet、面板、
/// 顶/底栏共用同一份 base/text/accent/artFill/sheetFill，不再各处写死紫色。
/// 1.9.100（第 15 条第一刀）：自定义主题的六个颜色也经这里分发——
/// 正文/背景仍是 base/text 本身；标题/热评卡/气泡/页脚是独立字段，
/// 没自定义主题时默认等于今天的派生值（titleText = text、
/// hotCardFill/bubbleFill = artFill、bubbleTint = glassTint、
/// footerText = text），19 套成品主题的外观一分钱不差。
struct ReaderPalette: Equatable {
    let base: Color
    let text: Color
    let secondaryText: Color
    let accent: Color
    let onAccent: Color
    let glassTint: Color
    let artFill: Color
    let sheetFill: Color
    let scrimOpacity: Double
    let isDark: Bool
    let titleText: Color
    let hotCardFill: Color
    let bubbleFill: Color
    let bubbleTint: Color
    let footerText: Color

    var signature: String {
        [
            base.quantizedSignature, text.quantizedSignature,
            accent.quantizedSignature, artFill.quantizedSignature,
            sheetFill.quantizedSignature, String(Int(scrimOpacity * 100)),
            isDark ? "dark" : "light",
            titleText.quantizedSignature, hotCardFill.quantizedSignature,
            bubbleFill.quantizedSignature, footerText.quantizedSignature,
        ].joined(separator: "|")
    }

    /// 强调色一律从当前阅读背景派生（见 derivedAccent：取背景主色色相，
    /// 近无色底才 fallback 到紫色相）；绝不在任何主题写死紫色——淡紫主题
    /// 的 accent 本来就是紫色系，因为 lilac 背景色相本身约 0.78。
    static func make(base: Color, text: Color, isDark: Bool,
                     scrimOpacity: Double,
                     custom: CustomReaderTheme? = nil) -> ReaderPalette {
        let dimmedBase = scrimOpacity > 0
            ? base.mixed(toward: .black, amount: CGFloat(scrimOpacity))
            : base
        let artFill = dimmedBase.mixed(toward: text, amount: isDark ? 0.10 : 0.06)
        let sheetFill = dimmedBase.mixed(
            toward: isDark ? .black : .white, amount: isDark ? 0.18 : 0.10
        )
        let accent = Self.derivedAccent(
            base: dimmedBase, artFill: artFill, isDark: isDark
        )
        let onAccent = accent.contrastRatio(with: .white) >= accent.contrastRatio(with: .black)
            ? Color.white : Color.black
        let glassTint = dimmedBase.opacity(isDark ? 0.50 : 0.35)
        return ReaderPalette(
            base: dimmedBase,
            text: text,
            secondaryText: text.opacity(0.62),
            accent: accent,
            onAccent: onAccent,
            glassTint: glassTint,
            artFill: artFill,
            sheetFill: sheetFill,
            scrimOpacity: scrimOpacity,
            isDark: isDark,
            titleText: custom?.titleColor ?? text,
            hotCardFill: custom?.hotCardColor ?? artFill,
            bubbleFill: custom?.bubbleColor ?? artFill,
            bubbleTint: custom.map { $0.bubbleColor.opacity(isDark ? 0.50 : 0.35) } ?? glassTint,
            footerText: custom?.footerColor ?? text
        )
    }

    private static func derivedAccent(base: Color, artFill: Color,
                                      isDark: Bool) -> Color {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        _ = UIColor(base).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        if saturation < 0.08 {
            hue = 0.75
            saturation = 0.45
        } else {
            saturation = min(0.78, max(0.48, saturation * 1.9))
        }
        var value: CGFloat = isDark ? 0.82 : 0.58
        var color = Color(UIColor(hue: hue, saturation: saturation, brightness: value, alpha: 1))
        // 按 artFill 对比度迭代调亮/调暗，小字目标至少 4.5。
        for _ in 0..<14 where color.contrastRatio(with: artFill) < 4.5 {
            value += isDark ? 0.04 : -0.04
            if value < 0.18 || value > 0.98 { break }
            color = Color(UIColor(hue: hue, saturation: saturation, brightness: value, alpha: 1))
        }
        return color
    }
}

extension View {
    func readerSheet(palette: ReaderPalette) -> some View {
        self
            .presentationBackground(palette.sheetFill)
            .preferredColorScheme(palette.isDark ? .dark : .light)
            .tint(palette.accent)
    }
}

/// 玻璃 tint / 位图卡片取样色的缓存：背景图平均色只在后台算一次，
/// 按背景身份（theme-…/custom-…）缓存；未算好前调用方用 theme.background
/// 兜底，绝不在主线程逐卡片采样。
enum GlassTintCache {
    private static let lock = NSLock()
    private static var samples: [String: ReaderBackgroundStore.BackgroundSample] = [:]
    private static var warming = Set<String>()
    private static var callbacks: [String: [@MainActor () -> Void]] = [:]

    static func sample(forKey key: String) -> ReaderBackgroundStore.BackgroundSample? {
        lock.lock()
        defer { lock.unlock() }
        return samples[key]
    }

    static func averageColor(forKey key: String) -> Color? {
        sample(forKey: key).map { Color($0.average) }
    }

    /// 后台按实际显示方式采样；同一 key 合并，等待中的 onReady 全部回调，
    /// 不再因 warming 中就丢弃后续刷新通知。
    static func warmSample(
        for image: UIImage, key: String, fallback: UIColor,
        mode: ReaderBackgroundStore.SampleMode, viewportAspect: CGFloat,
        onReady: @escaping @MainActor () -> Void = {}
    ) {
        lock.lock()
        if samples[key] != nil {
            lock.unlock()
            Task { @MainActor in onReady() }
            return
        }
        callbacks[key, default: []].append(onReady)
        let shouldStart = warming.insert(key).inserted
        lock.unlock()
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            let sample = ReaderBackgroundStore.sample(
                of: image, fallback: fallback, mode: mode, viewportAspect: viewportAspect
            )
            lock.lock()
            samples[key] = sample
            warming.remove(key)
            let pending = callbacks.removeValue(forKey: key) ?? []
            lock.unlock()
            await MainActor.run {
                for callback in pending { callback() }
            }
        }
    }

    static func warmAverageColor(for image: UIImage, key: String,
                                 onReady: @escaping @MainActor () -> Void = {}) {
        warmSample(
            for: image, key: key, fallback: .white,
            mode: .aspectFill, viewportAspect: 0.5, onReady: onReady
        )
    }
}
