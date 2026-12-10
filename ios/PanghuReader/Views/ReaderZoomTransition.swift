import SwiftUI
import UIKit

/// 1.9.136：开屏/关屏自定义转场（UIKit UIViewControllerAnimatedTransitioning），
/// 一比一复刻孤岛系统 zoom 的观感。左缘拖拽退出默认没有——不提供任何
/// interactionController，也不挂任何手势；退出只走左上角箭头的 dismiss()。
///
/// 参数来源（三路印证，见 NOTES.md“1.9.136 动画参数量测”）：
/// - 时长 0.35s：模板视频开屏约 350/352ms、关屏约 340–380ms；系统 zoom 默认约 0.35s；三路一致。
/// - 缓动 easeOutCubic：视频逐帧拟合 p=1−(1−u)³，偏差 ≤0.04；无超调、无弹簧。
///   IPA 里无弹簧/缓动数值，不编弹簧参数。
/// - 轨迹：开屏四边同进度矩形插值（中心直线移向屏中心）；关屏用反向矩形插值。
///   视频关屏前 35ms 的向右甩是手势跟手特征（无法确认触发方式），程序关屏不复制。
/// - 封面图在开屏前约 120ms 内淡出；缩放期间卡片内只有淡底 + 中央三点；
///   正文按自身加载淡入（约 220–234ms，缩放结束后才开始），不在转场里。
/// - 书架变暗约 15–19%，与进度成正比 → 黑罩 alpha 0↔0.17。
/// 量不到的：时长默认值、弹簧 response/damping、sourceID、圆角精确轨迹（见 NOTES）。
enum ReaderZoomTransition {
    /// 开屏/关屏时长（视频实测约 350ms；系统 zoom 默认约 0.35s）。
    static let duration: TimeInterval = 0.35
    /// easeOutCubic 的三次贝塞尔控制点（CSS ease-out cubic）。
    static let timingParameters = UICubicTimingParameters(
        controlPoint1: CGPoint(x: 0.215, y: 0.61),
        controlPoint2: CGPoint(x: 0.355, y: 1.0)
    )
    /// 开屏前段封面图淡出的时长（视频：约 110–150ms）。
    static let coverFadeDuration: TimeInterval = 0.12
    /// 书架最大变暗（视频：末段 −35~−43 亮度级，约 15–19%）。
    static let shelfDimAlpha: CGFloat = 0.17
    /// 封面卡片圆角（胖虎现有封面圆角 24pt）。
    static let coverCornerRadius: CGFloat = 24
}

/// 自定义转场的 transitioningDelegate：开/关都走 zoom 动画，
/// 不提供 interactionController——左缘拖拽退出默认就没有。
/// 注意：UIViewController.transitioningDelegate 是弱引用，
/// 调用方（容器）必须强持有本对象，否则动画中途会丢 delegate。
final class ReaderZoomTransitioningDelegate: NSObject, UIViewControllerTransitioningDelegate {
    let sourceFrame: CGRect
    let coverImage: UIImage?
    /// 阅读页关屏动画播完后调用（容器用它关掉外层 fullScreenCover）。
    var onReaderDismissed: (() -> Void)?

    init(sourceFrame: CGRect, coverImage: UIImage?, onReaderDismissed: (() -> Void)? = nil) {
        self.sourceFrame = sourceFrame
        self.coverImage = coverImage
        self.onReaderDismissed = onReaderDismissed
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        if let coverImage {
            return ReaderZoomInAnimator(sourceFrame: sourceFrame, coverImage: coverImage)
        }
        // 无封面：直接淡入（旧的无封面行为）。
        return ReaderZoomFadeAnimator(isPresenting: true)
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        if let coverImage {
            return ReaderZoomOutAnimator(sourceFrame: sourceFrame, coverImage: coverImage, onCompleted: { [weak self] in self?.onReaderDismissed?() })
        }
        return ReaderZoomFadeAnimator(isPresenting: false, onCompleted: { [weak self] in self?.onReaderDismissed?() })
    }
}

/// 开屏：封面卡片从点按处矩形插值放大到全屏（0.35s，easeOutCubic），
/// 封面图前 120ms 淡出，阅读页从封面帧缩放淡入，书架随进度变暗。
/// 目标内容用 transform 缩放（不重排）；圆角和矩形插值走封面卡片。
final class ReaderZoomInAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let sourceFrame: CGRect
    let coverImage: UIImage
    /// 卡片里的中央三点：转场期间 animator 强持有，播完释放。
    private var pulseHost: UIHostingController<AnyView>?

    init(sourceFrame: CGRect, coverImage: UIImage) {
        self.sourceFrame = sourceFrame
        self.coverImage = coverImage
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        ReaderZoomTransition.duration
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        guard let toView = transitionContext.view(forKey: .to) else {
            transitionContext.completeTransition(false)
            return
        }
        let container = transitionContext.containerView
        let bounds = container.bounds
        let duration = transitionDuration(using: transitionContext)

        // 目标阅读页：从封面帧缩放淡入（transform，不重排内容）。
        toView.frame = bounds
        let scaleX = sourceFrame.width / bounds.width
        let scaleY = sourceFrame.height / bounds.height
        toView.center = CGPoint(x: sourceFrame.midX, y: sourceFrame.midY)
        toView.transform = CGAffineTransform(scaleX: scaleX, y: scaleY)
        toView.alpha = 0
        container.addSubview(toView)

        // 书架变暗罩（盖在 fromView 上，随进度变暗）。
        let dimView = UIView(frame: bounds)
        dimView.backgroundColor = .black
        dimView.alpha = 0
        if let fromView = transitionContext.view(forKey: .from) {
            container.insertSubview(dimView, aboveSubview: fromView)
        } else {
            container.insertSubview(dimView, at: 0)
        }
        container.bringSubviewToFront(toView)

        // 封面卡片：封面图 + 中央三点，随矩形插值放大；封面图前 120ms 淡出。
        let card = UIView(frame: sourceFrame)
        card.backgroundColor = .systemBackground
        card.layer.cornerRadius = ReaderZoomTransition.coverCornerRadius
        card.clipsToBounds = true
        let coverImageView = UIImageView(image: coverImage)
        coverImageView.contentMode = .scaleAspectFill
        coverImageView.clipsToBounds = true
        coverImageView.frame = card.bounds
        coverImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        card.addSubview(coverImageView)

        // 中央三点：复用 ThreeDotPulse（与阅读器加载脉冲同一实现），
        // 放在卡片里随卡片放大，全程可见。
        let pulseHost = UIHostingController(rootView: AnyView(
            ZStack {
                Color.clear
                ThreeDotPulse(tint: .primary.opacity(0.7), size: 0.9)
            }
        ))
        self.pulseHost = pulseHost
        pulseHost.view.backgroundColor = .clear
        pulseHost.view.isUserInteractionEnabled = false
        pulseHost.view.frame = card.bounds
        pulseHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        card.addSubview(pulseHost.view)

        container.addSubview(card)

        let animator = UIViewPropertyAnimator(duration: duration, timingParameters: ReaderZoomTransition.timingParameters)
        animator.addAnimations {
            card.frame = bounds
            card.layer.cornerRadius = 0
            dimView.alpha = ReaderZoomTransition.shelfDimAlpha
            toView.center = CGPoint(x: bounds.midX, y: bounds.midY)
            toView.transform = .identity
        }
        // 阅读页从 30% 进度开始淡入；卡片在末段淡出，露出阅读页。
        // UIViewPropertyAnimator 没有 addKeyframe：用 delayFactor 排布，
        // 动画在剩余时长内跑完，与原关键帧起止一致。
        animator.addAnimations({
            toView.alpha = 1
        }, delayFactor: 0.3)
        animator.addAnimations({
            card.alpha = 0
        }, delayFactor: 0.7)
        // 封面图前 120ms 淡出（视频：约 110–150ms）。
        // delayFactor 只能定开始时间、跑满剩余时长，定不出 120ms，
        // 所以单独开一个同缓动的短 animator，与主 animator 同时起跑。
        let coverFadeAnimator = UIViewPropertyAnimator(duration: ReaderZoomTransition.coverFadeDuration, timingParameters: ReaderZoomTransition.timingParameters)
        coverFadeAnimator.addAnimations {
            coverImageView.alpha = 0
        }
        animator.addCompletion { [weak self] position in
            card.removeFromSuperview()
            dimView.removeFromSuperview()
            toView.transform = .identity
            toView.alpha = 1
            self?.pulseHost = nil
            transitionContext.completeTransition(position == .end)
        }
        animator.startAnimation()
        coverFadeAnimator.startAnimation()
    }
}

/// 关屏：阅读页快照整页一起缩放回封面（0.35s，easeOutCubic，反向矩形插值），
/// 末段快照淡出、落点封面图淡入，书架变暗回升到 0。
/// 视频关屏前 35ms 的向右甩是手势跟手特征，程序关屏不复制。
final class ReaderZoomOutAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let sourceFrame: CGRect
    let coverImage: UIImage
    let onCompleted: (() -> Void)?

    init(sourceFrame: CGRect, coverImage: UIImage, onCompleted: (() -> Void)? = nil) {
        self.sourceFrame = sourceFrame
        self.coverImage = coverImage
        self.onCompleted = onCompleted
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        ReaderZoomTransition.duration
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        guard let fromView = transitionContext.view(forKey: .from),
              let toView = transitionContext.view(forKey: .to) else {
            transitionContext.completeTransition(false)
            return
        }
        let container = transitionContext.containerView
        let bounds = container.bounds
        let duration = transitionDuration(using: transitionContext)
        let targetFrame = sourceFrame

        // 目标（书架封面页）放回容器底部，先盖一层变暗，动画中回升到 0。
        toView.frame = bounds
        container.addSubview(toView)
        let dimView = UIView(frame: bounds)
        dimView.backgroundColor = .black
        dimView.alpha = ReaderZoomTransition.shelfDimAlpha
        container.addSubview(dimView)

        // 落点封面图（在快照之下、书架之上）：末段淡入，保证落点处有封面。
        let coverImageView = UIImageView(image: coverImage)
        coverImageView.contentMode = .scaleAspectFill
        coverImageView.clipsToBounds = true
        coverImageView.frame = targetFrame
        coverImageView.layer.cornerRadius = ReaderZoomTransition.coverCornerRadius
        coverImageView.alpha = 0
        container.addSubview(coverImageView)

        // 阅读页快照：整页一起缩放回封面（快照式，内容不重排）。
        let snapshot: UIView
        if let shot = fromView.snapshotView(afterScreenUpdates: false) {
            snapshot = shot
        } else if let image = Self.renderedImage(of: fromView) {
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            snapshot = imageView
        } else {
            // 兜底：快照失败时直接淡出阅读页。
            let animator = UIViewPropertyAnimator(duration: duration, timingParameters: ReaderZoomTransition.timingParameters)
            animator.addAnimations {
                fromView.alpha = 0
                dimView.alpha = 0
                coverImageView.alpha = 1
            }
            animator.addCompletion { [weak self] position in
                dimView.removeFromSuperview()
                coverImageView.removeFromSuperview()
                transitionContext.completeTransition(position == .end)
                if position == .end { self?.onCompleted?() }
            }
            animator.startAnimation()
            return
        }
        snapshot.frame = bounds
        snapshot.layer.cornerRadius = 0
        snapshot.clipsToBounds = true
        container.addSubview(snapshot)

        let animator = UIViewPropertyAnimator(duration: duration, timingParameters: ReaderZoomTransition.timingParameters)
        animator.addAnimations {
            snapshot.frame = targetFrame
            snapshot.layer.cornerRadius = ReaderZoomTransition.coverCornerRadius
            dimView.alpha = 0
        }
        // 末段快照淡出、落点封面图淡入（与原关键帧起止一致：0.7 起，跑满剩余 0.3）。
        animator.addAnimations({
            snapshot.alpha = 0
            coverImageView.alpha = 1
        }, delayFactor: 0.7)
        animator.addCompletion { [weak self] position in
            snapshot.removeFromSuperview()
            dimView.removeFromSuperview()
            coverImageView.removeFromSuperview()
            transitionContext.completeTransition(position == .end)
            if position == .end { self?.onCompleted?() }
        }
        animator.startAnimation()
    }

    /// 快照失败时的兜底渲染（drawHierarchy，比 snapshotView 慢，只走一次）。
    private static func renderedImage(of view: UIView) -> UIImage? {
        guard view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        let renderer = UIGraphicsImageRenderer(size: view.bounds.size)
        return renderer.image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
    }
}

/// 无封面时的淡入淡出（旧的无封面行为）：0.25s 交叉淡入淡出。
final class ReaderZoomFadeAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let isPresenting: Bool
    let onCompleted: (() -> Void)?

    init(isPresenting: Bool, onCompleted: (() -> Void)? = nil) {
        self.isPresenting = isPresenting
        self.onCompleted = onCompleted
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        0.25
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        let container = transitionContext.containerView
        let duration = transitionDuration(using: transitionContext)
        if isPresenting {
            guard let toView = transitionContext.view(forKey: .to) else {
                transitionContext.completeTransition(false)
                return
            }
            toView.frame = container.bounds
            toView.alpha = 0
            container.addSubview(toView)
            UIView.animate(withDuration: duration, animations: {
                toView.alpha = 1
            }, completion: { _ in
                transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
            })
        } else {
            guard let fromView = transitionContext.view(forKey: .from),
                  let toView = transitionContext.view(forKey: .to) else {
                transitionContext.completeTransition(false)
                return
            }
            toView.frame = container.bounds
            container.insertSubview(toView, belowSubview: fromView)
            UIView.animate(withDuration: duration, animations: {
                fromView.alpha = 0
            }, completion: { _ in
                let cancelled = transitionContext.transitionWasCancelled
                transitionContext.completeTransition(!cancelled)
                if !cancelled { self.onCompleted?() }
            })
        }
    }
}

/// 封面占位：点按处封面 + 中央三点脉冲。自定义转场的“from”视图；
/// 开屏动画由此放大；无封面时只剩底色（脉冲不显示）。
struct BookOpeningCoverView: View {
    let image: UIImage?
    let sourceFrame: CGRect?

    var body: some View {
        let screen = UIScreen.main.bounds
        let source = sourceFrame ?? CGRect(
            x: (screen.width - 120) / 2,
            y: (screen.height - 160) / 2,
            width: 120,
            height: 160
        )
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: source.width, height: source.height)
                    .position(x: source.midX, y: source.midY)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                // 1.9.133 14C：脉冲骨架从首帧就叠在封面占位上，不等内容。
                ThreeDotPulse(tint: .primary.opacity(0.7), size: 0.9)
                    .position(x: source.midX, y: source.midY)
            }
        }
    }
}

/// 打开书籍的容器：全屏盖住书架后，先显示封面占位（BookOpeningCoverView），
/// 50ms 后用自定义转场把阅读页 present 上来。阅读页退出时（箭头 dismiss），
/// 自定义收起动画播完后容器再把自己（外层 fullScreenCover）无动画关掉——
/// 不能走系统下滑，那会把刚播完的缩小动画盖掉。
/// 容器里没有任何手势：没有 NavigationStack，没有 interactivePopGestureRecognizer，
/// 也没有 zoom 转场自带的拖拽退出；退出只走左上角箭头。
final class BookOpeningContainerViewController<Content: View>: UIViewController {
    private let image: UIImage?
    private let sourceFrame: CGRect?
    private let content: Content
    private let onReaderDismissed: () -> Void
    /// 1.9.138：从调用链传进来的 Session 与 appPalette——容器程序化新建的
    /// UIHostingController 环境是空的，不补这里 ReaderView 开屏读 session.client
    /// 就直接 fatal（1.9.137 点“继续阅读”闪退）；appPalette 有 defaultValue
    /// 不会崩，但不补的话容器内 TTS 面板等会回落到默认丁香紫主题。
    private let session: Session
    private let palette: AppPalette

    /// transitioningDelegate 是弱引用，容器必须强持有，否则动画中途会丢 delegate。
    private var transitionDelegate: ReaderZoomTransitioningDelegate?
    private var readerVC: UIViewController?
    private var hasPresented = false
    private var hasDismissedCover = false
    private var presentTask: Task<Void, Never>?

    init(image: UIImage?, sourceFrame: CGRect?, session: Session, palette: AppPalette, content: Content, onReaderDismissed: @escaping () -> Void) {
        self.image = image
        self.sourceFrame = sourceFrame
        self.session = session
        self.palette = palette
        self.content = content
        self.onReaderDismissed = onReaderDismissed
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let coverVC = UIHostingController(rootView: BookOpeningCoverView(image: image, sourceFrame: sourceFrame))
        addChild(coverVC)
        coverVC.view.frame = view.bounds
        coverVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(coverVC.view)
        coverVC.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasPresented else { return }
        hasPresented = true
        // presentWithoutSlide 在点按瞬间关了 UIView 动画、下一主线程轮次再恢复；
        // 等 50ms 再 present，自定义转场动画不会被刚关掉的动画撞掉（沿用旧 zoomRoot 的做法）。
        presentTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let self, !Task.isCancelled else { return }
            await MainActor.run { self.presentReader() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        presentTask?.cancel()
    }

    private func presentReader() {
        guard readerVC == nil, presentedViewController == nil, view.window != nil else { return }
        // 1.9.138：把 session 与 appPalette 补回根视图——裸 UIHostingController
        // 的环境是空的，不补 ReaderView 开屏读 session.client 直接 fatal。
        let reader = UIHostingController(rootView: content
            .environmentObject(session)
            .environment(\.appPalette, palette))
        reader.modalPresentationStyle = .fullScreen
        let source = sourceFrame ?? CGRect(
            x: (view.bounds.width - 120) / 2,
            y: (view.bounds.height - 160) / 2,
            width: 120,
            height: 160
        )
        let delegate = ReaderZoomTransitioningDelegate(
            sourceFrame: source,
            coverImage: image,
            onReaderDismissed: { [weak self] in self?.readerDidDismiss() }
        )
        transitionDelegate = delegate
        reader.transitioningDelegate = delegate
        readerVC = reader
        present(reader, animated: true)
    }

    private func readerDidDismiss() {
        guard !hasDismissedCover else { return }
        hasDismissedCover = true
        // 阅读页已缩回封面；关掉外层 fullScreenCover，不带动画。
        // parent 是 fullScreenCover 的 UIHostingController。
        if let parent {
            parent.dismiss(animated: false)
        } else {
            onReaderDismissed()
        }
    }
}

/// BookOpeningView 的 UIKit 宿主：把容器包成 UIViewControllerRepresentable，
/// 9 个入口的 fullScreenCover 调用点不用动。
struct BookOpeningContainerRepresentable<Content: View>: UIViewControllerRepresentable {
    let image: UIImage?
    let sourceFrame: CGRect?
    let session: Session
    let palette: AppPalette
    let content: Content
    let onReaderDismissed: () -> Void

    func makeUIViewController(context: Context) -> BookOpeningContainerViewController<Content> {
        BookOpeningContainerViewController(
            image: image,
            sourceFrame: sourceFrame,
            session: session,
            palette: palette,
            content: content,
            onReaderDismissed: onReaderDismissed
        )
    }

    func updateUIViewController(_ uiViewController: BookOpeningContainerViewController<Content>, context: Context) {}
}
