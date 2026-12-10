import SwiftUI
import UIKit

/// 打开书籍的转场：系统 zoom（iOS 18+ NavigationTransition.zoom）——
/// 封面从点按处放大进阅读器，阅读器本身就是放大的卡片，加载脉冲在
/// 卡片里从第一帧就可见；点按立刻放大，不等网络。
/// 实现：6 个入口都走这里，内部包一层 NavigationStack——根视图是
/// 点按处的封面（matchedTransitionSource），出现后立刻 push 阅读器，
/// 目标带 .navigationTransition(.zoom(...))。入口的 fullScreenCover
/// 与 presentWithoutSlide 不动。
/// 1.9.94 门控的去向：旧门控防的是“淡出中的半透明封面盖在正文上”
/// （1.9.93 录屏 d_014 重影）；系统 zoom 里没有叠在正文上的封面层——
/// 阅读器本身就是从封面放大的卡片，重影在结构上不可能出现，门控随
/// 旧的手写动画一起退掉，不是回退，是被转场本身替代。大标题闪
/// （d_013）靠 1.9.94 在 ReaderView 里恒关大标题解决，不动。
/// 左缘滑回：push 自带左缘滑回手势，会和卷页横向拖动打架——
/// PopGestureGuard（模板 Cay 的 ReaderZoomDismissGuard 同款）在阅读器
/// 出现时关掉 interactivePopGestureRecognizer、消失时恢复，只影响本栈。
/// 无封面时不走 NavigationStack，直接显示内容（旧的淡入行为）。
struct BookOpeningView<Content: View>: View {
    let coverURL: URL?
    let title: String
    /// 点按时封面的屏幕坐标（global）；不传时从屏幕中心放大。
    let sourceFrame: CGRect?
    /// 点按时已缓存的封面图（同步取到才有放大动画）；不传时按 coverURL 查内存缓存。
    let coverImage: UIImage?
    let content: Content

    init(
        coverURL: URL?,
        title: String,
        sourceFrame: CGRect? = nil,
        coverImage: UIImage? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.coverURL = coverURL
        self.title = title
        self.sourceFrame = sourceFrame
        self.coverImage = coverImage
        self.content = content()
        // CoverCache.cached 只查内存、同步无 IO，init 里就能定有没有图：
        // 有图走系统 zoom，没图直接显示内容（旧的淡入行为），不闪一下。
        self._image = State(initialValue: coverImage ?? coverURL.flatMap { CoverCache.shared.cached($0) })
    }

    @Namespace private var zoomNamespace
    @State private var image: UIImage?
    @State private var readerPushed = false
    @State private var hasPushed = false
    @State private var coverDismissed = false
    @Environment(\.dismiss) private var dismissCover

    var body: some View {
        if let image {
            NavigationStack {
                zoomRoot(image: image)
                    .navigationDestination(isPresented: $readerPushed) {
                        content
                            .navigationTransition(.zoom(sourceID: "cover", in: zoomNamespace))
                            .navigationBarBackButtonHidden(true)
                            .toolbar(.hidden, for: .navigationBar)
                            .background(PopGestureGuard())
                    }
            }
            .onChange(of: readerPushed) { _, pushed in
                // 1.9.133 14C：阅读器里点返回 = pop 回根视图后立即关
                // fullScreenCover，不再固定睡 400ms；先 pop、再 dismiss
                // 的顺序不变。注意：dismiss 太早可能重现 1.9.93 的闪黑
                // （dismiss 盖住 pop 动画），需真机核对。
                guard !pushed, hasPushed, !coverDismissed else { return }
                coverDismissed = true
                dismissCover()
            }
        } else {
            // 1.9.129：无封面分支也挂守卫——本分支没有自己的
            // NavigationStack，但调用方（如书签 NavigationLink）把它
            // 推在外层栈里时，守卫照样能关掉外层栈的左缘滑回。
            content
                .background(PopGestureGuard())
        }
    }

    private func zoomRoot(image: UIImage) -> some View {
        let screen = UIScreen.main.bounds
        let source = sourceFrame ?? CGRect(
            x: (screen.width - 120) / 2,
            y: (screen.height - 160) / 2,
            width: 120,
            height: 160
        )
        return ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: source.width, height: source.height)
                .position(x: source.midX, y: source.midY)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .matchedTransitionSource(id: "cover", in: zoomNamespace)
            // 1.9.133 14C：脉冲骨架从首帧就叠在封面占位上，不等内容。
            ThreeDotPulse(tint: .primary.opacity(0.7), size: 0.9)
                .position(x: source.midX, y: source.midY)
        }
        .task {
            // presentWithoutSlide 在点按瞬间关了 UIView 动画、下一主线程
            // 轮次再恢复；等 50ms 再 push，zoom 动画不会被刚关掉的动画撞掉。
            // 50ms 人眼无感，点按仍是立刻放大。
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled else { return }
            hasPushed = true
            readerPushed = true
        }
    }
}

/// 系统 zoom 的左缘滑回守卫：push 自带左缘滑回手势，卷页翻页也是横向
/// 拖动，左缘右滑会被系统认成退出阅读器。SwiftUI 没有原生开关（截至
/// iOS 17 仍无公开 API），用一个空 UIViewController 在出现时关掉
/// interactivePopGestureRecognizer、消失时恢复——只影响本栈，
/// 不动其他页面；阅读器返回仍走自己的返回按钮（pop 回封面再关 cover）。
/// 1.9.129：改 internal——ReaderView 自身也要挂这只守卫（阅读期间全程
/// 关掉系统左缘滑回），不再只靠 BookOpeningView 的 push 路径。
/// 1.9.133 13b：别只靠 viewWillAppear 一次——viewWillAppear/viewDidAppear
/// 两处都关，并加手势 delegate 否决（守卫活着 = 阅读器还在栈里，
/// gestureRecognizerShouldBegin 恒返回 false）。zoom 转场若自带另一只
/// 手势、静态无法证实，需真机钉死（见汇报）；程序化 pop（返回按钮）
/// 不走手势，不受否决影响。
struct PopGestureGuard: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PopGestureGuardController {
        PopGestureGuardController()
    }

    func updateUIViewController(_ uiViewController: PopGestureGuardController, context: Context) {}
}

final class PopGestureGuardController: UIViewController, UIGestureRecognizerDelegate {
    private weak var navController: UINavigationController?
    private weak var originalDelegate: (any UIGestureRecognizerDelegate)?

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        disablePopGesture()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 系统在转场完成后可能重开手势，出现后也再断言一次。
        disablePopGesture()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        restorePopGesture()
    }

    private func disablePopGesture() {
        guard let nav = navigationController else { return }
        navController = nav
        guard let gesture = nav.interactivePopGestureRecognizer else { return }
        gesture.isEnabled = false
        // 只在当前 delegate 不是另一只同款守卫时才记原 delegate，
        // 避免两只守卫互相把对方当“原值”记下来。
        if gesture.delegate == nil || !(gesture.delegate is PopGestureGuardController) {
            originalDelegate = gesture.delegate
        }
        gesture.delegate = self
    }

    private func restorePopGesture() {
        guard let nav = navController ?? navigationController,
              let gesture = nav.interactivePopGestureRecognizer else { return }
        // 只有 delegate 仍是自己时才动，避免把另一只守卫的设置盖掉；
        // 原 delegate 没记过（后挂的第二只守卫）时不置空，等它析构后
        // 弱引用自动失效，先挂的守卫会恢复。
        // 1.9.135 加固：isEnabled = true 也只在 delegate 仍是自己时才
        // 恢复——两只守卫同时挂着时，任一只 disappear 都无条件重开会把
        // 手势放回，盖掉另一只守卫的禁用。
        if (gesture.delegate as AnyObject?) === (self as AnyObject) {
            if let originalDelegate {
                gesture.delegate = originalDelegate
            }
            gesture.isEnabled = true
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // 守卫活着 = 阅读器还在栈里（宿主视图随阅读器一起进出栈）：
        // 任何左缘滑回都否决；守卫没了 delegate 也随之失效，不影响其他页。
        false
    }
}

/// 1.9.91：只留封面放大过渡，去掉底下那层上滑。fullScreenCover 默认带
/// 上滑动画，与内部的封面放大同时跑，就是 d_006 三层重叠的来源。
/// 调用方在置 showReader = true（或 opening = book）时用它：先关掉
/// UIKit 隐式动画再改状态，下一帧再恢复——封面放大本身的 withAnimation
/// 不受影响。配合 cover 上的 .transaction { $0.disablesAnimations = true }
/// 双保险；所有进阅读器的入口（书架、详情、本地书、书签、离线搜索）走同一套。
/// 注意：1.9.93 改成顶层函数——之前是 BookOpeningView extension 里的静态
/// 方法，但 BookOpeningView 是泛型 struct（BookOpeningView<Content: View>），
/// 方法本身没用到 Content，编译器推不出泛型参数，xcodebuild 报
/// generic parameter 'Content' could not be inferred（1.9.92 构建退出码 65）。
func presentWithoutSlide(_ present: @escaping () -> Void) {
    UIView.setAnimationsEnabled(false)
    present()
    Task { @MainActor in
        UIView.setAnimationsEnabled(true)
    }
}
