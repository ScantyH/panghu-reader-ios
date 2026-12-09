import SwiftUI
import UIKit

/// 打开书籍的转场：封面从点按处放大、圆角过渡进阅读器（竞品录屏同款体感）。
/// 转场期间阅读器底色先出，封面放大到位后淡出；封面图取不到时只做淡入，不挡阅读。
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
    }

    @State private var zoomed = false
    @State private var faded = false
    @State private var done = false
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            // 1.9.94：封面完全消失前内容保持隐藏——旧实现正文在封面底下
            // 第一帧就上屏，淡出中的半透明封面盖在正文上就是重影
            // （1.9.93 录屏 d_014），还把开屏瞬间的大标题闪出来（d_013）。
            // done 在封面淡出完成后（0.45 秒）才置起；有缓存章正文加载
            // 本来就要约 0.7 秒，门控不拖慢上屏。无封面时 image 恒为 nil，
            // 内容照常立即显示；coverImage 已传入时第一帧就隐藏，不等 task。
            content
                .opacity(done || (image == nil && coverImage == nil) ? 1 : 0)
            if let image, !done {
                let screen = UIScreen.main.bounds
                let source = sourceFrame ?? CGRect(
                    x: (screen.width - 120) / 2,
                    y: (screen.height - 160) / 2,
                    width: 120,
                    height: 160
                )
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(
                        width: zoomed ? screen.width : source.width,
                        height: zoomed ? screen.height : source.height
                    )
                    .position(
                        x: zoomed ? screen.midX : source.midX,
                        y: zoomed ? screen.midY : source.midY
                    )
                    .clipShape(RoundedRectangle(cornerRadius: zoomed ? 0 : 24, style: .continuous))
                    .opacity(faded ? 0 : 1)
                    .allowsHitTesting(false)
                    .zIndex(50)
            }
        }
        .transition(.opacity)
        .task {
            image = coverImage ?? coverURL.flatMap { CoverCache.shared.cached($0) }
            guard image != nil else { return }
            withAnimation(.easeOut(duration: 0.38)) { zoomed = true }
            // 1.9.92：封面淡出提前到 0.15 秒——模板的三点脉冲在放大的卡片里
            // 全程可见，胖虎的脉冲在阅读器底色上、会被放大的封面盖住；
            // 提前淡出让底下的脉冲/正文早 0.07 秒露出来，转场里就有反馈。
            withAnimation(.easeIn(duration: 0.16).delay(0.15)) { faded = true }
            try? await Task.sleep(nanoseconds: 450_000_000)
            done = true
        }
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
