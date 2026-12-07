import SwiftUI
import UIKit

extension View {
    /// iOS 26 的系统 Liquid Glass 材质。自定义悬浮控件用它，
    /// 标准导航栏/标签栏/Sheet 由系统自动加玻璃，不需要手写。
    /// tint 跟随当前阅读背景（ReaderTheme.glassTint / ReaderView.glassTint
    /// 统一派生，任何卡片都不写死颜色）；nil 时用无 tint 的 .regular，
    /// 深色主题靠系统自适应变暗。
    @ViewBuilder
    func panghuGlass(cornerRadius: CGFloat = 22, tint: Color? = nil) -> some View {
        if let tint {
            self.glassEffect(.regular.tint(tint), in: .rect(cornerRadius: cornerRadius))
        } else {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        }
    }

    /// 胶囊形玻璃（段评气泡用），tint 语义同 panghuGlass。
    @ViewBuilder
    func panghuGlassCapsule(tint: Color? = nil) -> some View {
        if let tint {
            self.glassEffect(.regular.tint(tint), in: Capsule())
        } else {
            self.glassEffect(.regular, in: Capsule())
        }
    }

    /// 任意形状的玻璃（段评气泡用 DpBubbleShape），tint 语义同 panghuGlass。
    @ViewBuilder
    func panghuGlass<S: Shape>(shape: S, tint: Color? = nil) -> some View {
        if let tint {
            self.glassEffect(.regular.tint(tint), in: shape)
        } else {
            self.glassEffect(.regular, in: shape)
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

/// 玻璃 tint / 位图卡片取样色的缓存：背景图平均色只在后台算一次，
/// 按背景身份（theme-…/custom-…）缓存；未算好前调用方用 theme.background
/// 兜底，绝不在主线程逐卡片采样。
enum GlassTintCache {
    private static let lock = NSLock()
    private static var cache: [String: Color] = [:]
    private static var warming = Set<String>()

    static func averageColor(forKey key: String) -> Color? {
        lock.lock()
        defer { lock.unlock() }
        return cache[key]
    }

    /// 后台算好平均色进缓存，算好后在主线程调 onReady（调用方据此刷新一次）；
    /// 同一 key 只起一个后台任务。
    static func warmAverageColor(for image: UIImage, key: String, onReady: @escaping @MainActor () -> Void = {}) {
        lock.lock()
        if cache[key] != nil || warming.contains(key) {
            lock.unlock()
            return
        }
        warming.insert(key)
        lock.unlock()
        Task.detached(priority: .utility) {
            let color = Color(ReaderBackgroundStore.averageColor(of: image))
            lock.lock()
            cache[key] = color
            warming.remove(key)
            lock.unlock()
            await MainActor.run { onReady() }
        }
    }
}
