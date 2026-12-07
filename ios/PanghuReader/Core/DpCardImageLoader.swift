import UIKit
import WebKit
import CryptoKit

/// 后端段评卡图统一加载：raw/cleaned 两层缓存、SVG 安全栅格化。
/// 卷页、滚动、sheet 共用同一结果；SVG 不再只在滚动模式用 WebView 显示、
/// 卷页缺失。栅格失败返回 nil，调用方走热评兜底并结束 pending。
@MainActor
enum DpCardImageLoader {
    static func namespace(card: DpCard, provider: (any ReaderDataProvider)?) -> String {
        DpCardImageStore.namespace(
            src: card.src,
            resolvedURL: provider?.mediaURL(card.src)
        )
    }

    /// accent：当前主题派生的强调色（ReaderPalette.accent），用于把后端卡片图
    /// 里自带的红/绿徽标重映射到主题色；nil 时只去白、不重映射。
    /// 滚动与卷页共用同一 cleaned 结果，一次改两处生效。
    static func load(
        card: DpCard,
        provider: (any ReaderDataProvider)?,
        reference: UIColor,
        accent: UIColor? = nil,
        targetWidth: CGFloat = 390
    ) async -> UIImage? {
        let namespace = namespace(card: card, provider: provider)
        if let cleaned = DpCardImageStore.shared.cleanedImage(
            namespace: namespace, reference: reference, accent: accent
        ) {
            // cleaned 命中：原图已在 raw 层，分类本应在首次 load 时写好；
            // 缺失时（旧缓存）当场补算再返回，否则布局永远拿不到分类。
            await ensureChapterClassification(namespace: namespace)
            return cleaned
        }
        if let raw = DpCardImageStore.shared.rawImage(namespace: namespace) {
            await ensureChapterClassification(namespace: namespace, raw: raw)
            let cleaned = await clean(raw, reference: reference, accent: accent)
            DpCardImageStore.shared.setCleaned(cleaned, namespace: namespace, reference: reference, accent: accent)
            return cleaned
        }
        guard let data = await fetchData(card: card, provider: provider) else { return nil }
        if let raw = UIImage(data: data) {
            DpCardImageStore.shared.setRaw(raw, namespace: namespace)
            await ensureChapterClassification(namespace: namespace, raw: raw)
            let cleaned = await clean(raw, reference: reference, accent: accent)
            DpCardImageStore.shared.setCleaned(cleaned, namespace: namespace, reference: reference, accent: accent)
            return cleaned
        }
        if let svg = String(data: data, encoding: .utf8), svg.contains("<svg") {
            guard let raster = await SVGRasterizer.shared.rasterize(
                svg: svg, targetWidth: targetWidth
            ) else { return nil }
            DpCardImageStore.shared.setRaw(raster, namespace: namespace)
            await ensureChapterClassification(namespace: namespace, raw: raster)
            let cleaned = await clean(raster, reference: reference, accent: accent)
            DpCardImageStore.shared.setCleaned(cleaned, namespace: namespace, reference: reference, accent: accent)
            return cleaned
        }
        return nil
    }

    /// 章节级「本章讨论」卡分类：只对原图算一次（重映射会抹掉红/绿徽标色相，
    /// 必须在清洗前），结果随 namespace 落盘。load 返回前一定写好，布局读到
    /// 的分类与图片就绪状态同步，不会出现“图已进版、分类还没到”的窗口。
    /// raw 不可用（图片加载失败）时不写分类，调用方按“不是章节卡”放行。
    private static func ensureChapterClassification(namespace: String, raw: UIImage? = nil) async {
        guard DpCardImageStore.shared.isChapterDiscussionCard(namespace: namespace) == nil else { return }
        let source = raw ?? DpCardImageStore.shared.rawImage(namespace: namespace)
        guard let source else { return }
        let value = await Task.detached(priority: .utility) {
            source.isChapterDiscussionCardImage()
        }.value
        DpCardImageStore.shared.setChapterDiscussionCard(value, namespace: namespace)
    }

    private static func clean(_ image: UIImage, reference: UIColor, accent: UIColor? = nil) async -> UIImage {
        await Task.detached(priority: .utility) {
            let dewhitened = image.removingNearWhiteBackground(backgroundColor: reference)
            guard let accent else { return dewhitened }
            return dewhitened.recoloringBadgePixels(accent: accent)
        }.value
    }

    private static func fetchData(
        card: DpCard, provider: (any ReaderDataProvider)?
    ) async -> Data? {
        if card.src.hasPrefix("data:") {
            return decodeDataURI(card.src)
        }
        guard let provider, let url = provider.mediaURL(card.src) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (((response as? HTTPURLResponse)?.statusCode) ?? 200) < 400,
              data.count <= 12 * 1024 * 1024 else { return nil }
        return data
    }

    static func decodeDataURI(_ src: String) -> Data? {
        guard let comma = src.firstIndex(of: ",") else { return nil }
        let meta = src[src.startIndex..<comma]
        let payload = String(src[src.index(after: comma)...])
        if meta.contains(";base64") {
            return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        }
        guard let decoded = payload.removingPercentEncoding else { return nil }
        return decoded.data(using: .utf8)
    }
}

/// SVG 离屏栅格化：串行单 WKWebView、超时、清理 script/foreignObject/
/// 事件属性/外部 href，CSP 禁止外部资源。复杂 SVG 失败返回 nil。
@MainActor
private final class SVGRasterizer: NSObject, WKNavigationDelegate {
    static let shared = SVGRasterizer()

    private struct Request {
        let svg: String
        let size: CGSize
        let continuation: CheckedContinuation<UIImage?, Never>
        let token: UUID
    }

    private var webView: WKWebView?
    private var hostWindow: UIWindow?
    private var queue: [Request] = []
    private var current: Request?
    private var currentNavigation: WKNavigation?
    private var timeoutWorkItem: DispatchWorkItem?

    func rasterize(svg: String, targetWidth: CGFloat) async -> UIImage? {
        let aspect = Self.aspect(of: svg)
        let width = min(1200, max(320, targetWidth * UIScreen.main.scale))
        let height = min(1600, max(80, width * aspect))
        let size = CGSize(width: width / UIScreen.main.scale, height: height / UIScreen.main.scale)
        return await withCheckedContinuation { continuation in
            queue.append(Request(
                svg: Self.sanitized(svg), size: size,
                continuation: continuation, token: UUID()
            ))
            pump()
        }
    }

    private func pump() {
        guard current == nil, !queue.isEmpty else { return }
        let request = queue.removeFirst()
        current = request
        let webView = makeWebViewIfNeeded()
        webView.frame = CGRect(origin: .zero, size: request.size)
        let html = """
        <html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>html,body{margin:0;padding:0;background:transparent;}svg{width:100%;height:100%;display:block;}</style>
        </head><body>\(request.svg)</body></html>
        """
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.current?.token == request.token else { return }
            self.finish(nil)
        }
        timeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: workItem)
        currentNavigation = webView.loadHTMLString(html, baseURL: nil)
    }

    private func makeWebViewIfNeeded() -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 300),
                             configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.backgroundColor = .clear
        view.navigationDelegate = self
        let controller = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowLevel = .normal - 1
        window.rootViewController = controller
        window.isUserInteractionEnabled = false
        window.alpha = 0.01
        controller.view.addSubview(view)
        window.isHidden = false
        hostWindow = window
        webView = view
        return view
    }

    private func finish(_ image: UIImage?) {
        guard let request = current else { return }
        current = nil
        currentNavigation = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        request.continuation.resume(returning: image)
        pump()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let request = current, currentNavigation === navigation else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak webView] in
            guard let self, let webView, self.current?.token == request.token else { return }
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(origin: .zero, size: request.size)
            webView.takeSnapshot(with: config) { [weak self] image, _ in
                guard let self, self.current?.token == request.token else { return }
                self.finish(image)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard currentNavigation === navigation else { return }
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        guard currentNavigation === navigation else { return }
        finish(nil)
    }

    private static func aspect(of svg: String) -> CGFloat {
        if let regex = try? NSRegularExpression(
            pattern: #"viewBox\s*=\s*["']\s*[-0-9.]+\s+[-0-9.]+\s+([0-9.]+)\s+([0-9.]+)"#
        ) {
            let ns = svg as NSString
            if let match = regex.firstMatch(in: svg, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges >= 3,
               let width = Double(ns.substring(with: match.range(at: 1))),
               let height = Double(ns.substring(with: match.range(at: 2))),
               width > 0, height > 0 {
                return CGFloat(min(3, max(0.15, height / width)))
            }
        }
        return 0.5
    }

    private static func sanitized(_ svg: String) -> String {
        var result = svg
        let patterns = [
            #"<script[\s\S]*?</script>"#,
            #"<foreignObject[\s\S]*?</foreignObject>"#,
            #"<iframe[\s\S]*?</iframe>"#,
            #"<object[\s\S]*?</object>"#,
            #"<embed[^>]*>"#,
            #"\son\w+\s*=\s*"[^"]*""#,
            #"\son\w+\s*=\s*'[^']*'"#,
            #"(?:href|xlink:href)\s*=\s*"(?!data:|#)[^"]*""#,
            #"(?:href|xlink:href)\s*=\s*'(?!data:|#)[^']*'"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: ""
                )
            }
        }
        return result
    }
}
