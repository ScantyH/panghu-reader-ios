import SwiftUI
import UIKit

/// 1.9.142：封面放大点开动画（见 CoverZoomOverlay）——封面像 App 图标
/// 一样从原位放大至全屏、淡出露阅读页，关闭反之缩回原位。系统 zoom
/// （NavigationStack + matchedTransitionSource + 延迟 push）已删，不留
/// 双轨；本视图退化为「content 直呈 + 注入关闭回调」：入口点按时先调
/// CoverZoomOverlay.open 挂动画层再呈现本 cover，阅读页在动画层底下
/// 预热；返回箭头调注入的 onClose 走缩小动画。没有 NavigationStack
/// 就没有左缘滑回，禁左滑退出天然成立。入口没走 open() 的（MCP 程序
/// 触发）由 onAppear 兜底补动画/降级淡入。
struct BookOpeningView<Content: View>: View {
    let coverURL: URL?
    let title: String
    /// 书标识（bookUrl/bookID），关闭回位查 CoverFrameRegistry 用。
    let key: String?
    /// 点按时封面的屏幕坐标（global）；不传时降级淡入淡出。
    let sourceFrame: CGRect?
    /// 点按时已缓存的封面图；不传时按 coverURL 查内存缓存，再没有用占位位图。
    let coverImage: UIImage?
    /// 入口封面圆角，放大归零、关闭缩回时恢复。
    let cornerRadius: CGFloat
    let content: Content

    init(
        coverURL: URL?,
        title: String,
        key: String? = nil,
        sourceFrame: CGRect? = nil,
        coverImage: UIImage? = nil,
        cornerRadius: CGFloat = 8,
        @ViewBuilder content: () -> Content
    ) {
        self.coverURL = coverURL
        self.title = title
        self.key = key
        self.sourceFrame = sourceFrame
        self.coverImage = coverImage
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    @Environment(\.dismiss) private var dismissCover

    var body: some View {
        content
            .environment(\.readerOnClose, { CoverZoomOverlay.shared.close { dismissCover() } } as (() -> Void)?)
            .onAppear {
                // 入口已走 open() 时这里是空转；MCP 等没走的在这里补。
                CoverZoomOverlay.shared.beginIfNeeded(CoverZoomRequest(
                    key: key,
                    title: title,
                    coverURL: coverURL,
                    image: coverImage,
                    sourceFrame: sourceFrame,
                    cornerRadius: cornerRadius
                ))
            }
            .onDisappear {
                // 程序化 dismiss（非返回箭头）时清动画状态；
                // 正常关闭流程中 phase 是 closing，这里不误清。
                CoverZoomOverlay.shared.resetIfOpen()
            }
    }
}

/// 左缘滑回守卫：push 自带左缘滑回手势，卷页翻页也是横向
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
        if (gesture.delegate as AnyObject?) === (self as AnyObject),
           let originalDelegate {
            gesture.delegate = originalDelegate
        }
        gesture.isEnabled = true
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
