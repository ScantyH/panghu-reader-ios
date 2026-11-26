import SwiftUI
import WebKit

/// 本地书源的登录页：用应用内 WKWebView 打开，Cookie 会留在默认 WKWebsiteDataStore，
/// 之后本地书源运行时复用同一 Cookie。
struct LocalSourceLoginView: View {
    let source: OfflineSource
    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0

    private var url: URL? {
        if let direct = URL(string: source.loginUrl), direct.scheme != nil {
            return direct
        }
        guard let base = URL(string: source.bookSourceUrl) else { return nil }
        return URL(string: source.loginUrl, relativeTo: base)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let url {
                    SourceLoginWebView(url: url, reloadToken: reloadToken)
                } else {
                    ContentUnavailableView(
                        "没有登录地址",
                        systemImage: "person.crop.circle.badge.exclamationmark",
                        description: Text("这个书源没有配置 loginUrl。")
                    )
                }
            }
            .navigationTitle("登录 · \(source.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
    }
}

private struct SourceLoginWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            webView.reload()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastReloadToken = 0
    }
}
