import SwiftUI
import UIKit

/// 1.9.139：开屏/关屏统一走淡入淡出（0.25s 交叉淡入淡出，
/// UIView.animate，无 UIViewPropertyAnimator、无 transform、无快照）。
/// 1.9.136 的 zoom 动画器已删：它是“继续阅读”闪退的头号嫌疑（静态看不出
/// 崩溃点，见 NOTES.md“1.9.138 还是闪退调查”），先换成最简单的淡入淡出；
/// 若崩溃点在容器 present 逻辑本身而不在动画器里，这版修不好，届时要么
/// 拿崩溃日志、要么全回退到 1.9.134 的打开方式。
/// 容器保留：左缘拖拽退出默认没有——不提供任何 interactionController，
/// 也不挂任何手势；退出只走左上角箭头的 dismiss()。

/// 自定义转场的 transitioningDelegate：开/关都走淡入淡出，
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
        // 1.9.139：开屏统一淡入淡出（有封面/无封面都一样），zoom 动画器已删。
        return ReaderZoomFadeAnimator(isPresenting: true)
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        // 1.9.139：关屏统一淡出（有封面/无封面都一样），zoom 动画器已删。
        // onCompleted 播完后容器关掉外层 fullScreenCover（无动画）。
        return ReaderZoomFadeAnimator(isPresenting: false, onCompleted: { [weak self] in self?.onReaderDismissed?() })
    }
}

/// 淡入淡出（1.9.139 起开/关屏统一走这里）：0.25s 交叉淡入淡出。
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
/// 不能走系统下滑，那会把刚播完的淡出动画盖掉。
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
        // 阅读页已淡出完毕；关掉外层 fullScreenCover，不带动画。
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
