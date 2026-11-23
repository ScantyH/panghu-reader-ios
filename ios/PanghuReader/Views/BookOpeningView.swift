import SwiftUI

/// 打开书籍直接进入阅读界面，不做开场/翻书动画。
struct BookOpeningView<Content: View>: View {
    let coverURL: URL?
    let title: String
    let content: Content

    init(coverURL: URL?, title: String, @ViewBuilder content: () -> Content) {
        self.coverURL = coverURL
        self.title = title
        self.content = content()
    }

    var body: some View {
        content
    }
}
