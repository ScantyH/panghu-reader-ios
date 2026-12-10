import SwiftUI
import UIKit

/// 打开书籍的转场：UIKit 自定义转场（1.9.136，UIViewControllerAnimatedTransitioning），
/// 一比一复刻孤岛系统 zoom 的观感——封面从点按处放大进阅读器，退出时阅读器
/// 缩小回封面，点按立刻放大，不等网络；加载脉冲在放大的卡片里从第一帧就可见。
/// 实现：9 个入口都走这里。入口的 fullScreenCover 与 presentWithoutSlide 不动；
/// 内部不再建 NavigationStack（系统 zoom 的拖拽退出手势就长在它上面，关不掉），
/// 改由 BookOpeningContainerViewController（见 ReaderZoomTransition.swift）
/// 先显示封面占位，50ms 后用自定义转场把阅读页 present 上来。
/// 退出只走左上角箭头的 dismiss()：dismiss 走自定义收起动画（先缩小回封面），
/// 播完容器再把外层 fullScreenCover 无动画关掉，不走系统下滑。
/// 容器里没有任何手势：没有 NavigationStack，没有 interactivePopGestureRecognizer，
/// 左缘滑回在结构上不存在；PopGestureGuard 随旧结构一起退掉（1.9.136 删）。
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
        // 有图走自定义 zoom，没图走淡入，不闪一下。
        self._image = State(initialValue: coverImage ?? coverURL.flatMap { CoverCache.shared.cached($0) })
    }

    @State private var image: UIImage?
    @Environment(\.dismiss) private var dismissCover
    // 1.9.138：1.9.136 的容器用程序化新建的 UIHostingController 承载阅读页，
    // 环境是空的——ReaderView 的 @EnvironmentObject session 读不到直接 fatal
    //（点“继续阅读”就闪退）。这里从调用链把 session 与 appPalette 接住，
    // 一路传进容器，在 presentReader 里补回根视图上。9 个入口都走这里，一次修全。
    @EnvironmentObject private var session: Session
    @Environment(\.appPalette) private var palette: AppPalette

    var body: some View {
        BookOpeningContainerRepresentable(
            image: image,
            sourceFrame: sourceFrame,
            session: session,
            palette: palette,
            content: content,
            onReaderDismissed: {
                // 兜底：容器没能直接关掉父级时走 SwiftUI dismiss；
                // 关动画（presentWithoutSlide 同款，先关 UIView 动画再 dismiss，
                // 不能让系统下滑盖掉刚播完的缩小动画）。
                UIView.setAnimationsEnabled(false)
                dismissCover()
                Task { @MainActor in UIView.setAnimationsEnabled(true) }
            }
        )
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
