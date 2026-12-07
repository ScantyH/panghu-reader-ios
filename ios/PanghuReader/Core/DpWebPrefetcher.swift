import UIKit
import WebKit

/// 本地书源 qddp 段评网页的静默预热器。
///
/// 用一个不显示的 WKWebView 在后台打开段评页，暖 WKWebView 的网络缓存，
/// 并截一张页面快照。用户打开段评面板时先显示快照，网页加载完成后再替换，
/// 这样不会先看到白屏/转圈。
///
/// PF-44：预热延迟到首帧后——进章时正文首帧正在主线程排版/渲染，完整
/// 网页加载（含 JS 执行与截图）与首帧抢主线程；prefetch 先把 URL 排队，
/// 0.8s 后再启动 pump，首帧大概率已呈现。保守方案：不移到后台线程
/// （WKWebView 必须在主线程创建/使用，后台创建未经验证），不并行多个
/// webView（每个 WKWebView 一个独立 web content 进程，内存与进程开销大；
/// 而预热只影响“点开面板时快照是否已备好”，未备好时面板仍显示正常加载态，
/// 不更差——见 P-C11）。代价：首次打开段评面板时快照可能慢一次。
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
    /// PF-44：已约好延迟启动 pump，避免重复约。
    private var pumpDelayScheduled = false

    /// 取面板 HTML 的排队请求（需求 1：本地段评解析）。与快照预热共用同一个
    /// 隐藏 WKWebView、串行执行，复用它的 Cookie 与 JS 执行；一次只跑一个网页加载。
    private struct HTMLRequest {
        let url: URL
        let timeout: TimeInterval
        let continuation: CheckedContinuation<String?, Never>
        let token: UUID
    }
    private var htmlQueue: [HTMLRequest] = []
    private var htmlCurrent: HTMLRequest?
    private var htmlTimeoutWorkItem: DispatchWorkItem?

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

    /// 加载面板页并取回 `document.documentElement.outerHTML`（需求 1：
    /// 本地书源段评解析）。失败、超时、取消一律返回 nil，不抛错。
    /// 与快照预热串行：快照加载中时排队等它结束；取 HTML 时 pump 暂停，
    /// 结束后自动续跑。任务取消时不再排队；已在加载的等它自然结束，
    /// 结果由调用方的 chapter/cancel 守卫丢弃。
    func fetchHTML(for url: URL, timeout: TimeInterval = 15) async -> String? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            htmlQueue.append(HTMLRequest(
                url: url,
                timeout: timeout,
                continuation: continuation,
                token: UUID()
            ))
            startHTMLFetchIfNeeded()
        }
    }

    private func startHTMLFetchIfNeeded() {
        guard htmlCurrent == nil, !pumping, current == nil, !htmlQueue.isEmpty else { return }
        let request = htmlQueue.removeFirst()
        htmlCurrent = request
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.htmlCurrent?.token == request.token else { return }
            // 先清状态、恢复 continuation，再停加载：stopLoading 可能触发
            // didFail 回调，此时 htmlCurrent 已空，不会二次恢复 continuation。
            self.htmlCurrent = nil
            self.htmlTimeoutWorkItem = nil
            request.continuation.resume(returning: nil)
            self.webView.stopLoading()
            self.startHTMLFetchIfNeeded()
            self.pump()
        }
        htmlTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + request.timeout, execute: workItem)
        currentStartedAt = Date()
        webView.load(URLRequest(
            url: request.url,
            cachePolicy: .useProtocolCachePolicy,
            timeoutInterval: request.timeout
        ))
    }

    private func finishHTMLFetch(with html: String?) {
        guard let request = htmlCurrent else { return }
        htmlCurrent = nil
        htmlTimeoutWorkItem?.cancel()
        htmlTimeoutWorkItem = nil
        request.continuation.resume(returning: html)
        startHTMLFetchIfNeeded()
        pump()
    }

    /// 后台串行预热，不弹任何 UI；已预热或排队中的 URL 会跳过。
    /// PF-44：不立即启动，延迟到首帧后（见 schedulePump）。
    func prefetch(_ urls: [URL]) {
        for url in urls where !url.absoluteString.isEmpty {
            let key = url.absoluteString
            guard snapshots[key] == nil,
                  !queued.contains(key),
                  current?.absoluteString != key else { continue }
            queued.insert(key)
            queue.append(url)
        }
        schedulePump()
    }

    /// PF-44：首帧优先。空闲时约 0.8s 后再启动 pump，让进章首帧先完成
    /// 排版/渲染；已在跑时新 URL 已进队列，当前页完成后 pump() 会自动
    /// 取下一个，不另约。批次内页与页之间不延迟，只延迟批次启动。
    private func schedulePump() {
        guard !pumping, current == nil else { return }
        guard !pumpDelayScheduled else { return }
        pumpDelayScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            self.pumpDelayScheduled = false
            self.startHTMLFetchIfNeeded()
            self.pump()
        }
    }

    private func pump() {
        guard !pumping, current == nil, !queue.isEmpty else { return }
        guard htmlCurrent == nil else { return }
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
        startHTMLFetchIfNeeded()
        pump()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let request = htmlCurrent {
            // 面板 HTML：__QD_BOOT__ 在首屏 HTML 里，JS 渲染不改它；等 0.5s
            // 让页面定稿再取 outerHTML。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak webView] in
                guard let self, let webView, self.htmlCurrent?.token == request.token else { return }
                webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, _ in
                    guard let self, self.htmlCurrent?.token == request.token else { return }
                    self.finishHTMLFetch(with: result as? String)
                }
            }
            return
        }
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
        if htmlCurrent != nil {
            finishHTMLFetch(with: nil)
            return
        }
        finishCurrent()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if htmlCurrent != nil {
            finishHTMLFetch(with: nil)
            return
        }
        finishCurrent()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if htmlCurrent != nil {
            finishHTMLFetch(with: nil)
            return
        }
        finishCurrent()
    }
}
