import UIKit
import WebKit

/// 本地书源 qddp 段评网页的静默预热器。
///
/// 用一个不显示的 WKWebView 在后台打开段评页，暖 WKWebView 的网络缓存，
/// 并截一张页面快照。用户打开段评面板时先显示快照，网页加载完成后再替换，
/// 这样不会先看到白屏/转圈。
@MainActor
final class DpWebPrefetcher: NSObject, WKNavigationDelegate {
    static let shared = DpWebPrefetcher()

    private var webView: WKWebView!
    private var hostWindow: UIWindow?
    private var queue: [URL] = []
    private var queued: Set<String> = []
    private var current: URL?
    private var currentStartedAt = Date()
    private var snapshots: [String: UIImage] = [:]
    private var pumping = false

    private override init() {
        super.init()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            configuration: configuration
        )
        webView.isHidden = false
        webView.alpha = 1
        webView.navigationDelegate = self

        // WKWebView 只有在窗口层级里才会稳定渲染，takeSnapshot 才不会拿到空白图。
        // 用一个几乎透明、不可交互的窗口承载，不抢 key window，也不影响触摸。
        let controller = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowLevel = .normal - 1
        window.rootViewController = controller
        window.isUserInteractionEnabled = false
        window.alpha = 0.01
        webView.frame = window.bounds
        controller.view.addSubview(webView)
        window.isHidden = false
        hostWindow = window
    }

    func snapshot(for url: URL) -> UIImage? {
        snapshots[url.absoluteString]
    }

    /// 后台串行预热，不弹任何 UI；已预热或排队中的 URL 会跳过。
    func prefetch(_ urls: [URL]) {
        for url in urls where !url.absoluteString.isEmpty {
            let key = url.absoluteString
            guard snapshots[key] == nil,
                  !queued.contains(key),
                  current?.absoluteString != key else { continue }
            queued.insert(key)
            queue.append(url)
        }
        pump()
    }

    private func pump() {
        guard !pumping, current == nil, !queue.isEmpty else { return }
        pumping = true
        current = queue.removeFirst()
        currentStartedAt = Date()
        guard let current else {
            pumping = false
            return
        }
        // 用缓存优先策略，避免重复网页请求；没有缓存时正常走网络。
        webView.load(URLRequest(
            url: current,
            cachePolicy: .returnCacheDataElseLoad,
            timeoutInterval: 30
        ))
    }

    private func finishCurrent() {
        guard let url = current else {
            pumping = false
            return
        }
        queued.remove(url.absoluteString)
        current = nil
        pumping = false
        pump()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = current else { return }
        // 给评论 JS 一点渲染时间，再截快照；最多等 2 秒。
        let elapsed = Date().timeIntervalSince(currentStartedAt)
        let delay = max(0.35, min(2.0, 1.1 - elapsed))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
            guard let self, let webView, let current = self.current,
                  current.absoluteString == url.absoluteString else {
                self?.finishCurrent()
                return
            }
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(origin: .zero, size: webView.bounds.size)
            webView.takeSnapshot(with: config) { [weak self] image, _ in
                guard let self else { return }
                if let image {
                    self.snapshots[url.absoluteString] = image
                }
                self.finishCurrent()
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishCurrent()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishCurrent()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishCurrent()
    }
}
