import SwiftUI
import WebKit

/// 正文里的神评论 / 本章说卡片图。
/// 后端把原图代理成 `/reader3/contentImage?id=…`，这里兼容 PNG/JPEG 与 SVG（data URI 或网络地址），
/// 失败时显示描述文字与重试按钮，避免卡片静默消失。
@MainActor
struct DpCardView: View {
    let card: DpCard
    let theme: ReaderTheme
    let provider: (any ReaderDataProvider)?
    /// 真玻璃的 tint：nil 时用 theme.glassTint。
    var tint: Color? = nil
    var onRetry: (() -> Void)? = nil

    @State private var image: UIImage?
    @State private var svg: String?
    @State private var loading = true
    @State private var attempt = 0

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if let svg {
                SVGWebCard(svg: svg)
                    .aspectRatio(Self.aspect(of: svg), contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if loading {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(theme.text.opacity(0.05))
                    .frame(height: 96)
                    .overlay(ProgressView())
            } else {
                fallback
            }
        }
        .frame(maxWidth: .infinity)
        .padding(8)
        // 需求 2：滚动模式是 live SwiftUI，直接上真玻璃，tint 跟随阅读背景。
        .panghuGlass(cornerRadius: 14, tint: tint ?? theme.glassTint)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(theme.text.opacity(0.12))
        )
        .task(id: attempt) { await load() }
        .accessibilityLabel(card.alt.isEmpty ? "神评论 / 本章说" : card.alt)
    }

    private var fallback: some View {
        VStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 18))
            Text(card.alt.isEmpty ? "神评论 / 本章说" : card.alt)
                .font(.caption2)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Button("重试") {
                onRetry?()
                attempt += 1
            }
                .font(.caption2)
        }
        .foregroundStyle(theme.text.opacity(0.6))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(theme.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @MainActor
    private func load() async {
        guard image == nil, svg == nil else { return }
        // PF-19：先查共享卡片图缓存（内存 NSCache + 磁盘），命中直接用，
        // 不再与正文内联路径各下载解码一次。
        if let cached = DpCardImageStore.shared.image(for: card.src) {
            image = cached
            return
        }
        loading = true
        defer { loading = false }

        if card.src.hasPrefix("data:") {
            guard let data = Self.decodeDataURI(card.src) else { return }
            apply(data)
            return
        }

        guard let provider else { return }
        guard let url = provider.mediaURL(card.src) else { return }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return }
            apply(data)
        } catch {
            /* 留给 fallback 展示 */
        }
    }

    private func apply(_ data: Data) {
        if let image = UIImage(data: data) {
            // 需求 2：去白时把当前主题底色也当背景判（偏紫/偏暖白底才洗得掉）。
            let background = UIColor(theme.background)
            Task {
                let cleaned = await Task.detached(priority: .utility) {
                    image.removingNearWhiteBackground(backgroundColor: background)
                }.value
                DpCardImageStore.shared.set(cleaned, for: card.src)
                self.image = cleaned
            }
            return
        }
        if let text = String(data: data, encoding: .utf8), text.contains("<svg") {
            svg = text
        }
    }

    private static func decodeDataURI(_ src: String) -> Data? {
        guard let comma = src.firstIndex(of: ",") else { return nil }
        let meta = src[src.startIndex..<comma]
        let payload = String(src[src.index(after: comma)...])
        if meta.contains(";base64") {
            return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        }
        guard let decoded = payload.removingPercentEncoding else { return nil }
        return decoded.data(using: .utf8)
    }

    private static func aspect(of svg: String) -> CGFloat {
        guard let regex = try? NSRegularExpression(
            pattern: "viewBox\\s*=\\s*[\"']\\s*[-0-9.]+\\s+[-0-9.]+\\s+([0-9.]+)\\s+([0-9.]+)"
        ) else { return 0.5 }
        let ns = svg as NSString
        guard let match = regex.firstMatch(in: svg, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 3 else { return 0.5 }
        let width = Double(ns.substring(with: match.range(at: 1))) ?? 0
        let height = Double(ns.substring(with: match.range(at: 2))) ?? 0
        guard width > 0, height > 0 else { return 0.5 }
        return CGFloat(min(3, max(0.2, height / width)))
    }
}

private struct SVGWebCard: UIViewRepresentable {
    let svg: String

    final class Coordinator {
        var loaded = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard !context.coordinator.loaded else { return }
        context.coordinator.loaded = true
        let html = """
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>html,body{margin:0;padding:0;background:transparent;}svg,img{width:100%;height:auto;display:block;}</style>
        </head><body>\(svg)</body></html>
        """
        view.loadHTMLString(html, baseURL: nil)
    }
}
