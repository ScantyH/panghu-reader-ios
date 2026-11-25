import SwiftUI
import WebKit

struct CoverImage: View {
    let url: URL?
    var name: String = ""

    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.18))) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            case .failure:
                ZStack {
                    placeholder
                    // 后端本地书的默认封面是 SVG（/reader3/bookCover/...），
                    // UIImage 解不了 SVG；这里用 WebView 兜底渲染，嵌入的 JPG/PNG 仍走 AsyncImage。
                    if let url, url.path.contains("/reader3/bookCover/") {
                        SvgCoverView(url: url)
                    }
                }
            case .empty:
                ZStack {
                    Color(uiColor: .tertiarySystemFill)
                    ProgressView().controlSize(.small)
                }
            @unknown default:
                placeholder
            }
        }
    }

    private var placeholder: some View {
        ZStack {
            Color(uiColor: .secondarySystemFill)
            Text(String(name.prefix(6)))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(6)
        }
    }
}

/// 只用于后端 bookCover 的兜底：SVG 无法用 UIImage 解码，交给 WKWebView。
private struct SvgCoverView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.suppressesIncrementalRendering = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.isUserInteractionEnabled = false

        let source = url.absoluteString
            .replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "'", with: "%27")
        let html = """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <style>
        html,body{margin:0;padding:0;width:100%;height:100%;background:transparent;overflow:hidden}
        img{width:100%;height:100%;object-fit:cover;display:block}
        </style></head>
        <body><img src="\(source)"></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}

struct ReadingProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(uiColor: .systemFill))
                Capsule()
                    .fill(Color.primary)
                    .frame(width: max(2, geometry.size.width * min(1, max(0, value))))
            }
        }
        .frame(height: 3)
    }
}

struct ErrorState: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("连不上服务")
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(.primary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 24)
    }
}

extension Book {
    /// 全书进度 0…1
    var progressFraction: Double {
        guard totalChapterNum > 0 else { return 0 }
        return min(1, max(0, Double(durChapterIndex + 1) / Double(totalChapterNum)))
    }

    var unreadCount: Int {
        guard totalChapterNum > 0 else { return 0 }
        return max(0, totalChapterNum - durChapterIndex - 1)
    }
}
