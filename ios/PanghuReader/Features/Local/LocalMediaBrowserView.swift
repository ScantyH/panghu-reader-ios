import SwiftUI
import WebKit

/// 音频/漫画书源的兜底阅读：直接打开书源书籍页面，保留其原生播放器/图片阅读器。
struct LocalMediaBrowserView: View {
    let book: OfflineSearchBook
    @Environment(\.dismiss) private var dismiss
    /// 1.9.142：关闭走封面缩小动画（BookOpeningView 注入），没注入回落 dismiss。
    @Environment(\.readerOnClose) private var readerOnClose

    var body: some View {
        NavigationStack {
            MediaWebView(url: URL(string: book.bookUrl), referer: book.referer)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(book.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { if let readerOnClose { readerOnClose() } else { dismiss() } }
                    }
                }
        }
    }
}

private struct MediaWebView: UIViewRepresentable {
    let url: URL?
    let referer: String

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"
        view.allowsBackForwardNavigationGestures = true
        if let url {
            var request = URLRequest(url: url)
            if !referer.isEmpty { request.setValue(referer, forHTTPHeaderField: "Referer") }
            view.load(request)
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}
