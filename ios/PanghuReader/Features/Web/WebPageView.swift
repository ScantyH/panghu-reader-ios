import SwiftUI
import WebKit

/// 复杂管理页（书源调试、备份、WebDAV 等）暂时复用服务端网页，
/// 外层仍是原生导航栏；这些页面会逐批转成原生 SwiftUI。
struct WebPageView: View {
    let title: String
    let path: String

    @EnvironmentObject private var session: Session
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        Group {
            if let url = session.client?.webURL(path: path) {
                WebView(url: url, loading: $loading, error: $error)
                    .ignoresSafeArea(edges: .bottom)
            } else {
                EmptyStateView(icon: "link.badge.plus", title: "实例地址无效", message: "回到「我的」检查连接设置。")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if loading { ProgressView() }
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    @Binding var loading: Bool
    @Binding var error: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if webView.url == nil {
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let parent: WebView

        init(_ parent: WebView) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.parent.loading = false
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            DispatchQueue.main.async {
                self.parent.loading = false
                self.parent.error = error.localizedDescription
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            DispatchQueue.main.async {
                self.parent.loading = false
                self.parent.error = error.localizedDescription
            }
        }
    }
}
