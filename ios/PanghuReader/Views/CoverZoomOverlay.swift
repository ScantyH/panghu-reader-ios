import SwiftUI
import UIKit

/// 1.9.142：封面放大点开动画（主人定版效果：像 iOS 点 App 图标打开
/// 变整屏、退出整屏缩回图标；封面即图标——点封面或点「继续阅读」字，
/// 封面从原位细腻放大至全屏后淡出露阅读页，关闭反之缩回原位）。
///
/// 实现：纯 UIKit 动画层挂独立 UIWindow 最上层（背景层 + 封面
/// UIImageView），UIViewPropertyAnimator 驱动 frame/圆角/阴影/透明度。
/// 与 SwiftUI 视图树完全脱钩，ReaderView 不进任何深容器求值路径——
/// 1.9.136 容器爆栈（36 层嵌套类型递归解析）在结构上不会重演。
/// 阅读页仍 fullScreenCover 无动画直呈，只是呈现时机挪到封面开始
/// 放大的同一帧、被动画层盖住预热；删掉 NavigationStack 后没有
/// 左缘滑回，禁左滑退出天然成立。
/// 参数（主人拍板默认）：放大 0.45s 贝塞尔 (0.32,0.72,0,1) 无回弹，
/// 淡化 0.25s 与放大末段重叠、直接交叉淡化不全屏停留；封面缓存图
/// 只有 420px，动画中异步换高清原图（上限 1400px）。
/// 3:4 等比（反馈 5 修）：容器不再拉到 window.bounds（9:19.5 长条
/// 会让 aspectFill 越放大越裁左右），目标矩形宽=屏宽、高=宽×4/3
/// 居中（横屏改按屏高约束），全程只等比缩放+平移不裁切；矩形外
/// backdrop 用封面模糊放大图+主题色罩同步淡入填满，淡出露阅读页
/// 时 backdrop 与封面一起淡。打开/关闭/反打共用 expandedCoverRect。

/// 阅读器关闭动作注入：BookOpeningView 提供（走封面缩小动画），
/// 返回箭头/关闭按钮调它；没注入时（非 BookOpeningView 路径）回落
/// 环境 dismiss，行为不变。
struct ReaderCloseActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var readerOnClose: (() -> Void)? {
        get { self[ReaderCloseActionKey.self] }
        set { self[ReaderCloseActionKey.self] = newValue }
    }
}

/// 封面 frame 注册表：各入口封面 onGeometryChange 时按书标识实时写入，
/// 关闭时查最新 frame 缩回原位（阅读期间书架刷新/卡片移位也对得上）。
/// 只存 frame + 圆角，几十条量级，按标识覆盖即可，不清理。
@MainActor
final class CoverFrameRegistry {
    static let shared = CoverFrameRegistry()
    private var frames: [String: (frame: CGRect, cornerRadius: CGFloat)] = [:]

    private init() {}

    func register(key: String, frame: CGRect, cornerRadius: CGFloat) {
        guard frame.width > 1, frame.height > 1 else { return }
        frames[key] = (frame, cornerRadius)
    }

    func entry(for key: String?) -> (frame: CGRect, cornerRadius: CGFloat)? {
        guard let key else { return nil }
        return frames[key]
    }
}

/// 一次打开的动画输入：入口点按瞬间同步备齐。
struct CoverZoomRequest {
    /// 书标识（bookUrl/bookID），关闭回位查注册表用；MCP 等无标识传 nil。
    var key: String? = nil
    var title: String
    var coverURL: URL? = nil
    /// 点按时已缓存的封面图；nil 时按 coverURL 查内存缓存，再没有生成占位位图。
    var image: UIImage? = nil
    /// 封面当前屏幕坐标（global）；nil = 降级淡入淡出（MCP 程序触发）。
    var sourceFrame: CGRect? = nil
    var cornerRadius: CGFloat = 8
    /// 背景衔接色：放大时书架被渐渐盖成此色，封面淡出时与阅读页衔接。
    var backdropColor: UIColor = .systemBackground
}

@MainActor
final class CoverZoomOverlay {
    static let shared = CoverZoomOverlay()

    private enum Phase {
        case idle
        case opening
        case open
        case closing
    }

    private var phase: Phase = .idle
    private var request: CoverZoomRequest?
    private var coverImage: UIImage?
    /// 1.9.144 A：本次 coverImage 是否为灰字占位（真无图才占位，
    /// 占位期间异步补图，图到交叉淡化换上；高清失败不降级占位）。
    private var coverIsPlaceholder = false
    /// 本次打开是否走了封面放大（false = 降级淡入，关闭也淡出）。
    private var zoomed = false
    /// 阅读页是否已呈现（关闭反打时判断要不要重新呈现）。
    private var readerPresented = false

    private var overlayWindow: UIWindow?
    private var backdropView: UIView?
    /// backdrop 里的封面模糊放大图（高清换图时同步换，避免糊图色块对不上）。
    private var backdropImageView: UIImageView?
    private var coverContainer: UIView?
    private var coverView: UIImageView?
    private var hiResView: UIImageView?
    private var animators: [UIViewPropertyAnimator] = []
    private var generation = 0
    private var watchdog: DispatchWorkItem?

    private init() {}

    // MARK: - 打开

    /// 入口点按时调用：先挂动画层盖住原封面，再 present 阅读页
    /// （present 闭包只改呈现状态，不要再包 presentWithoutSlide——
    /// 它关 UIView 动画会撞掉本动画；fullScreenCover 的
    /// .transaction disablesAnimations 已保证呈现无上滑）。
    func open(_ request: CoverZoomRequest, present: @escaping () -> Void) {
        if phase == .opening || phase == .open {
            // 连点：动画层期间吃触摸，正常点不到这里；真到了也不重复 present。
            return
        }
        if phase == .closing {
            // 关闭动画中途再点封面：反打回 3:4 目标矩形淡出（阅读页若已 dismiss 需重呈）。
            reverseToOpen(request: request, present: present)
            return
        }
        beginOpen(request: request, present: present)
    }

    /// BookOpeningView 出现时兜底：入口没走 open()（MCP 程序触发等）
    /// 时在这里补动画——有 sourceFrame 照常放大（阅读页已在底下），
    /// 没有就降级淡入。已在动画/已打开时不重复。
    func beginIfNeeded(_ request: CoverZoomRequest) {
        guard phase == .idle else { return }
        beginOpen(request: request, present: nil)
    }

    private func beginOpen(request: CoverZoomRequest, present: (() -> Void)?) {
        generation += 1
        let gen = generation
        self.request = request
        readerPresented = present == nil
        let image = resolvedImage(for: request)
        coverImage = image

        guard let source = validSourceFrame(request.sourceFrame),
              let window = makeOverlayWindow() else {
            // 降级淡入：背景色盖一层再淡掉，阅读页在底下露出来。
            zoomed = false
            phase = .opening
            if let window = makeOverlayWindow() {
                let backdrop = makeBackdrop(frame: window.bounds,
                                            color: request.backdropColor, image: nil)
                window.addSubview(backdrop)
                backdropView = backdrop
            }
            present?()
            readerPresented = true
            let fade = UIViewPropertyAnimator(duration: 0.28, curve: .easeOut) { [weak self] in
                self?.backdropView?.alpha = 0
            }
            fade.addCompletion { [weak self] _ in
                guard let self, self.generation == gen, self.phase == .opening else { return }
                self.teardownOverlay()
                self.phase = .open
            }
            animators = [fade]
            fade.startAnimation()
            armWatchdog(gen: gen)
            return
        }

        zoomed = true
        phase = .opening
        let bounds = window.bounds
        let backdrop = makeBackdrop(frame: bounds,
                                    color: request.backdropColor, image: image)
        backdrop.alpha = 0
        window.addSubview(backdrop)
        backdropView = backdrop

        // 源 frame 先归一化为 3:4（多数入口本就是 3:4，无跳变），
        // 全程容器比例恒定，只等比缩放+平移。
        let container = makeCoverContainer(image: image,
                                           frame: normalizedCoverRect(source),
                                           cornerRadius: request.cornerRadius)
        window.addSubview(container)
        coverContainer = container

        // 先挂动画层盖住原封面，再呈现阅读页（被盖住预热）。
        present?()
        readerPresented = true

        loadHiResIfNeeded(request: request, gen: gen)

        let timing = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.32, y: 0.72),
                                             controlPoint2: CGPoint(x: 0, y: 1))
        let expand = UIViewPropertyAnimator(duration: 0.45, timingParameters: timing)
        let expanded = expandedCoverRect(in: bounds)
        expand.addAnimations { [weak self] in
            guard let self else { return }
            self.coverContainer?.frame = expanded
            self.coverContainer?.layer.shadowOpacity = 0
            self.coverView?.layer.cornerRadius = 0
            self.hiResView?.layer.cornerRadius = 0
        }
        // backdrop 淡入单独一条 animator、0.35s 内结束：与后面的
        // 淡出 animator 不重叠动画同一 alpha，避免双 animator 抢属性跳变。
        let backdropIn = UIViewPropertyAnimator(duration: 0.35, curve: .easeOut)
        backdropIn.addAnimations { [weak self] in
            self?.backdropView?.alpha = 1
        }
        // 淡化与放大末段重叠：0.35s 起跑、0.25s 淡完，总约 0.6s，
        // 不停留，避免「停一下」的顿挫。backdrop 是模糊封面图而非
        // 阅读页底色，必须与封面一起淡，否则拆除瞬间跳变。
        let fade = UIViewPropertyAnimator(duration: 0.25, curve: .easeInOut)
        fade.addAnimations { [weak self] in
            self?.coverContainer?.alpha = 0
            self?.backdropView?.alpha = 0
        }
        fade.addCompletion { [weak self] position in
            guard let self, self.generation == gen, self.phase == .opening,
                  position == .end else { return }
            self.teardownOverlay()
            self.phase = .open
        }
        animators = [expand, backdropIn, fade]
        expand.startAnimation()
        backdropIn.startAnimation()
        fade.startAnimation(afterDelay: 0.35)
        armWatchdog(gen: gen)
    }

    // MARK: - 关闭

    /// 返回箭头/关闭按钮调用：封面在 3:4 目标矩形淡入盖住阅读页 → dismiss →
    /// 缩小回注册表里的当前封面位置。dismiss 闭包只改呈现状态。
    func close(dismiss: @escaping () -> Void) {
        switch phase {
        case .closing:
            return
        case .idle:
            // 没有动画上下文（异常路径）：直接关，不留残留。
            dismiss()
            return
        case .opening, .open:
            break
        }
        generation += 1
        let gen = generation
        let wasOpening = phase == .opening
        phase = .closing
        stopAnimatorsAtCurrent()

        guard zoomed, let request else {
            // 降级淡出：背景色淡入盖住 → dismiss → 淡出露入口页。
            let window = overlayWindow ?? makeOverlayWindow()
            if backdropView == nil, let window {
                let backdrop = makeBackdrop(frame: window.bounds,
                                            color: request?.backdropColor ?? .systemBackground,
                                            image: nil)
                backdrop.alpha = 0
                window.addSubview(backdrop)
                backdropView = backdrop
            }
            let fadeIn = UIViewPropertyAnimator(duration: 0.2, curve: .easeInOut) { [weak self] in
                self?.backdropView?.alpha = 1
            }
            fadeIn.addCompletion { [weak self] _ in
                guard let self, self.generation == gen, self.phase == .closing else { return }
                dismiss()
                self.readerPresented = false
                let fadeOut = UIViewPropertyAnimator(duration: 0.28, curve: .easeOut) { [weak self] in
                    self?.backdropView?.alpha = 0
                }
                fadeOut.addCompletion { [weak self] _ in
                    guard let self, self.generation == gen else { return }
                    self.finishClose()
                }
                self.animators = [fadeOut]
                fadeOut.startAnimation()
            }
            animators = [fadeIn]
            fadeIn.startAnimation()
            armWatchdog(gen: gen)
            return
        }

        // 封面放大路径：动画层不在（open 态已拆除）就重建，
        // 封面在 3:4 目标矩形透明起步；opening 中途反打则从当前帧接续。
        let window = overlayWindow ?? makeOverlayWindow()
        guard let window else {
            dismiss()
            finishClose()
            return
        }
        let bounds = window.bounds
        let expanded = expandedCoverRect(in: bounds)
        if backdropView == nil {
            let backdrop = makeBackdrop(frame: bounds,
                                        color: request.backdropColor,
                                        image: coverImage ?? resolvedImage(for: request))
            backdrop.alpha = 0
            window.addSubview(backdrop)
            backdropView = backdrop
        }
        if coverContainer == nil {
            let container = makeCoverContainer(image: coverImage ?? resolvedImage(for: request),
                                               frame: expanded, cornerRadius: 0)
            container.alpha = 0
            container.layer.shadowOpacity = 0
            window.addSubview(container)
            coverContainer = container
            loadHiResIfNeeded(request: request, gen: gen)
        }
        window.isHidden = false

        // 第一段：封面淡入到不透明（阅读页在底下被盖住）。
        // opening 中途反打时封面可能已半透明/未到位，一并拉回 3:4 目标矩形。
        let coverIn = UIViewPropertyAnimator(duration: wasOpening ? 0.18 : 0.22, curve: .easeInOut)
        coverIn.addAnimations { [weak self] in
            guard let self else { return }
            self.backdropView?.alpha = 1
            self.coverContainer?.frame = expanded
            self.coverContainer?.alpha = 1
            self.coverContainer?.layer.shadowOpacity = 0
            self.coverView?.layer.cornerRadius = 0
            self.hiResView?.layer.cornerRadius = 0
        }
        coverIn.addCompletion { [weak self] _ in
            guard let self, self.generation == gen, self.phase == .closing else { return }
            // 封面+backdrop 已不透明，此时 dismiss 用户看不见 cover 消失。
            dismiss()
            self.readerPresented = false
            // 等一帧让入口页布局/方向恢复、注册表 frame 更新后再定回位目标。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self, self.generation == gen, self.phase == .closing else { return }
                self.shrinkToSource(gen: gen)
            }
        }
        animators = [coverIn]
        coverIn.startAnimation()
        armWatchdog(gen: gen)
    }

    private func shrinkToSource(gen: Int) {
        guard let window = overlayWindow, let request else {
            finishClose()
            return
        }
        let bounds = window.bounds
        let entry = CoverFrameRegistry.shared.entry(for: request.key)
        let target: CGRect
        let targetRadius: CGFloat
        if let entry, entry.frame.intersects(bounds), entry.frame.width > 10 {
            // 原位非 3:4（如书签行推算矩形）先归一化再动画，
            // 落点与原位同中心、内切，微调不超数 pt。
            target = normalizedCoverRect(entry.frame)
            targetRadius = entry.cornerRadius
        } else if let source = validSourceFrame(request.sourceFrame) {
            target = normalizedCoverRect(source)
            targetRadius = request.cornerRadius
        } else {
            // 查不到/不在屏：缩小到屏幕中心 120×160 同时淡出，不硬飞错位。
            target = CGRect(x: (bounds.width - 120) / 2, y: (bounds.height - 160) / 2,
                            width: 120, height: 160)
            targetRadius = request.cornerRadius
        }
        let timing = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.32, y: 0.72),
                                             controlPoint2: CGPoint(x: 0, y: 1))
        let shrink = UIViewPropertyAnimator(duration: 0.42, timingParameters: timing)
        shrink.addAnimations { [weak self] in
            guard let self else { return }
            self.backdropView?.alpha = 0
            self.coverContainer?.frame = target
            self.coverContainer?.layer.shadowOpacity = 0.18
            self.coverView?.layer.cornerRadius = targetRadius
            self.hiResView?.layer.cornerRadius = targetRadius
        }
        shrink.addCompletion { [weak self] _ in
            guard let self, self.generation == gen else { return }
            self.finishClose()
        }
        animators = [shrink]
        shrink.startAnimation()
    }

    /// 关闭中途再点封面：从当前帧反打回 3:4 目标矩形再淡出露阅读页。
    private func reverseToOpen(request newRequest: CoverZoomRequest, present: @escaping () -> Void) {
        generation += 1
        let gen = generation
        phase = .opening
        request = newRequest
        stopAnimatorsAtCurrent()
        if !readerPresented {
            present()
            readerPresented = true
        }
        guard zoomed, let window = overlayWindow else {
            // 降级路径反打：直接淡掉背景层。
            let fade = UIViewPropertyAnimator(duration: 0.25, curve: .easeOut) { [weak self] in
                self?.backdropView?.alpha = 0
                self?.coverContainer?.alpha = 0
            }
            fade.addCompletion { [weak self] _ in
                guard let self, self.generation == gen, self.phase == .opening else { return }
                self.teardownOverlay()
                self.phase = .open
            }
            animators = [fade]
            fade.startAnimation()
            armWatchdog(gen: gen)
            return
        }
        let bounds = window.bounds
        if backdropView == nil {
            let backdrop = makeBackdrop(frame: bounds,
                                        color: newRequest.backdropColor,
                                        image: coverImage ?? resolvedImage(for: newRequest))
            backdrop.alpha = 0
            window.insertSubview(backdrop, at: 0)
            backdropView = backdrop
        } else if let image = newRequest.image {
            // 反打换了书时 backdrop 模糊图跟上（封面容器沿用当前帧，不跳图）。
            backdropImageView?.image = image
        }
        let expanded = expandedCoverRect(in: bounds)
        let timing = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.32, y: 0.72),
                                             controlPoint2: CGPoint(x: 0, y: 1))
        let expand = UIViewPropertyAnimator(duration: 0.4, timingParameters: timing)
        expand.addAnimations { [weak self] in
            guard let self else { return }
            self.coverContainer?.frame = expanded
            self.coverContainer?.layer.shadowOpacity = 0
            self.coverView?.layer.cornerRadius = 0
            self.hiResView?.layer.cornerRadius = 0
        }
        // alpha 拉回单独一条、0.3s 内结束，与 0.3s 起跑的淡出不抢同一属性。
        let alphaIn = UIViewPropertyAnimator(duration: 0.3, curve: .easeOut)
        alphaIn.addAnimations { [weak self] in
            self?.backdropView?.alpha = 1
            self?.coverContainer?.alpha = 1
        }
        let fade = UIViewPropertyAnimator(duration: 0.25, curve: .easeInOut)
        fade.addAnimations { [weak self] in
            self?.coverContainer?.alpha = 0
            self?.backdropView?.alpha = 0
        }
        fade.addCompletion { [weak self] position in
            guard let self, self.generation == gen, self.phase == .opening,
                  position == .end else { return }
            self.teardownOverlay()
            self.phase = .open
        }
        animators = [expand, alphaIn, fade]
        expand.startAnimation()
        alphaIn.startAnimation()
        fade.startAnimation(afterDelay: 0.3)
        armWatchdog(gen: gen)
    }

    /// 阅读页被程序化 dismiss（非返回箭头）时清状态，避免下次打开被旧状态挡。
    /// BookOpeningView.onDisappear 在 open 态调用；closing 态不调（正常关闭流程中）。
    func resetIfOpen() {
        guard phase == .open else { return }
        generation += 1
        finishClose()
    }

    // MARK: - 内部

    private func finishClose() {
        teardownOverlay()
        phase = .idle
        request = nil
        coverImage = nil
        zoomed = false
        readerPresented = false
    }

    private func teardownOverlay() {
        watchdog?.cancel()
        watchdog = nil
        animators = []
        overlayWindow?.isHidden = true
        overlayWindow = nil
        backdropView = nil
        backdropImageView = nil
        coverContainer = nil
        coverView = nil
        hiResView = nil
    }

    /// 动画异常/被打断时兜底拆除动画层，绝不残留盖住界面。
    private func armWatchdog(gen: Int) {
        watchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            if self.phase == .opening {
                self.teardownOverlay()
                self.phase = .open
            } else if self.phase == .closing {
                self.finishClose()
            }
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func stopAnimatorsAtCurrent() {
        for animator in animators where animator.state == .active {
            animator.pauseAnimation()
            animator.stopAnimation(false)
            animator.finishAnimation(at: .current)
        }
        animators = []
    }

    private func validSourceFrame(_ frame: CGRect?) -> CGRect? {
        guard let frame, frame.width > 10, frame.height > 10,
              frame.origin.x.isFinite, frame.origin.y.isFinite else { return nil }
        let screen = UIScreen.main.bounds
        guard frame.intersects(screen) else { return nil }
        return frame
    }

    private func makeOverlayWindow() -> UIWindow? {
        if let overlayWindow { return overlayWindow }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return nil }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear
        let root = UIViewController()
        root.view.backgroundColor = .clear
        window.rootViewController = root
        // 动画期间吃掉所有触摸，防连点穿透到入口重复 present。
        window.isUserInteractionEnabled = true
        window.isHidden = false
        overlayWindow = window
        return window
    }

    /// 3:4 目标矩形（打开/关闭/反打共用）：宽=屏宽、高=宽×4/3，
    /// 水平垂直居中；横屏/矮屏时改按屏高约束（高=屏高、宽=高×3/4），
    /// 保证矩形不溢出屏幕。容器全程恒 3:4，aspectFill 零裁切
    /// （源图本身非 3:4 时按 3:4 中心裁一次，与书架封面口径一致）。
    private func expandedCoverRect(in bounds: CGRect) -> CGRect {
        let width = min(bounds.width, bounds.height * 3 / 4)
        let height = width * 4 / 3
        return CGRect(x: bounds.midX - width / 2,
                      y: bounds.midY - height / 2,
                      width: width, height: height)
    }

    /// 任意 frame 归一化为同中心 3:4 内切矩形（不溢出原 frame）：
    /// 源/落点非 3:4 时先归一化，动画全程等比缩放+平移。
    private func normalizedCoverRect(_ frame: CGRect) -> CGRect {
        let width = min(frame.width, frame.height * 3 / 4)
        let height = width * 4 / 3
        return CGRect(x: frame.midX - width / 2,
                      y: frame.midY - height / 2,
                      width: width, height: height)
    }

    /// backdrop：主题底色 + 封面模糊放大图（aspectFill 铺满）+
    /// 主题色罩，填满 3:4 矩形外区域，避免上下黑边突兀；
    /// image=nil 时纯主题底色（降级淡入淡出路径）。
    /// 模糊用 UIVisualEffectView 实时毛玻璃，不同步算 CIFilter。
    private func makeBackdrop(frame: CGRect, color: UIColor, image: UIImage?) -> UIView {
        let backdrop = UIView(frame: frame)
        backdrop.backgroundColor = color
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 毛玻璃明暗跟主题底色走，不跟系统外观（夜间主题+浅色系统时不发白）。
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            let luminance = 0.299 * red + 0.587 * green + 0.114 * blue
            backdrop.overrideUserInterfaceStyle = luminance < 0.5 ? .dark : .light
        }
        backdropImageView = nil
        guard let image else { return backdrop }
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.frame = backdrop.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.addSubview(imageView)
        backdropImageView = imageView
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
        blur.frame = backdrop.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blur.isUserInteractionEnabled = false
        backdrop.addSubview(blur)
        // 主题色罩压住模糊图饱和度，与阅读页底色衔接。
        let tint = UIView(frame: backdrop.bounds)
        tint.backgroundColor = color.withAlphaComponent(0.45)
        tint.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tint.isUserInteractionEnabled = false
        backdrop.addSubview(tint)
        return backdrop
    }

    /// 封面容器：外层带阴影，内层 UIImageView 裁圆角（阴影与裁切分开，
    /// 否则 clipsToBounds 会把阴影裁掉）。容器恒 3:4，fill 与入口
    /// scaledToFill 口径一致且动画中不增裁切。
    private func makeCoverContainer(image: UIImage, frame: CGRect, cornerRadius: CGFloat) -> UIView {
        let container = UIView(frame: frame)
        container.backgroundColor = .clear
        container.layer.shadowColor = UIColor.black.cgColor
        container.layer.shadowOpacity = 0.18
        container.layer.shadowRadius = 10
        container.layer.shadowOffset = CGSize(width: 0, height: 6)

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = cornerRadius
        imageView.layer.cornerCurve = .continuous
        imageView.frame = container.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(imageView)
        coverView = imageView
        hiResView = nil
        return container
    }

    /// 同步取图：传入图 → 钉住/内存 → 磁盘缩略图 → 占位位图。
    /// 1.9.144 A：旧版只查内存，阅读器内存压力逐出缩略图后多点几次
    /// 必落灰字占位（盘上明明有图）；现磁盘兜底+钉住，占位只在
    /// 内存与磁盘都真无图时。
    private func resolvedImage(for request: CoverZoomRequest) -> UIImage {
        coverIsPlaceholder = false
        if let image = request.image {
            if let url = request.coverURL { CoverCache.shared.pin(url: url, thumb: image) }
            return image
        }
        if let url = request.coverURL, let cached = CoverCache.shared.cachedFromDisk(url) {
            return cached
        }
        coverIsPlaceholder = true
        return Self.placeholderImage(title: request.title)
    }

    private static func placeholderImage(title: String) -> UIImage {
        let size = CGSize(width: 360, height: 480)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor.secondarySystemFill.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let text = String(title.prefix(6)) as NSString
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 44, weight: .medium),
                .foregroundColor: UIColor.secondaryLabel,
                .paragraphStyle: paragraph,
            ]
            let textRect = CGRect(x: 24, y: size.height / 2 - 90,
                                  width: size.width - 48, height: 180)
            text.draw(in: textRect, withAttributes: attributes)
        }
    }

    /// 高清换图：缓存图最大边 420px 放大到屏宽必糊，动画中异步取原图
    /// （上限 1400px，独立内存缓存），取到且封面还显示着就交叉淡化换上；
    /// 淡出后才到的不换，宁可糊一瞬不闪图。离线/发现入口本就是原图，
    /// 入口传 coverURL=nil 即跳过。
    private func loadHiResIfNeeded(request: CoverZoomRequest, gen: Int) {
        guard let url = request.coverURL else { return }
        if let current = coverImage,
           max(current.size.width, current.size.height) * current.scale > 900 {
            return
        }
        Task { @MainActor [weak self] in
            // 1.9.144 A：高清失败不降级——占位时退而异步补缩略图换上，
            // 已有真图时保持原图（宁可糊一瞬不回灰字）。
            guard let hiRes = await CoverCache.shared.loadHiRes(url) else {
                guard let self, self.coverIsPlaceholder,
                      let thumb = await CoverCache.shared.load(url),
                      self.generation == gen else { return }
                self.coverImage = thumb
                self.coverIsPlaceholder = false
                self.coverView?.image = thumb
                self.backdropImageView?.image = thumb
                return
            }
            guard let self, self.generation == gen,
                  self.phase == .opening || self.phase == .closing,
                  let container = self.coverContainer,
                  container.alpha > 0.05 else {
                // 动画已结束：图已进高清缓存，下次打开/关闭直接用。
                if let self, self.generation == gen {
                    self.coverImage = hiRes
                }
                return
            }
            self.coverImage = hiRes
            self.coverIsPlaceholder = false
            self.backdropImageView?.image = hiRes
            let imageView = UIImageView(image: hiRes)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.layer.cornerRadius = self.coverView?.layer.cornerRadius ?? 0
            imageView.layer.cornerCurve = .continuous
            imageView.frame = container.bounds
            imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            imageView.alpha = 0
            container.addSubview(imageView)
            self.hiResView = imageView
            UIView.animate(withDuration: 0.15) {
                imageView.alpha = 1
            }
        }
    }
}
