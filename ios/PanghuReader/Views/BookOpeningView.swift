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
                // 阅读器里点返回 = pop 回根视图：等系统 zoom 收回动画播完
                // （约 0.35 秒）再关 fullScreenCover，封面回到点按处。
                // dismissCover 晚 0.4 秒才执行，期间根视图的封面可见，
                // 不会闪黑；cover 已关过时 dismiss 是空操作。
                guard !pushed, hasPushed, !coverDismissed else { return }
                coverDismissed = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    dismissCover()
                }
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
struct PopGestureGuard: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PopGestureGuardController {
        PopGestureGuardController()
    }

    func updateUIViewController(_ uiViewController: PopGestureGuardController, context: Context) {}
}

final class PopGestureGuardController: UIViewController {
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true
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
