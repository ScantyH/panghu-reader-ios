import UIKit
import WebKit

/// 本地书源段评面板网页加载池。
///
/// 最多 4 个隐藏 WKWebView 有限并发（不是无限并发）：同 URL 请求合并、
/// 当前章优先于查看全部/预加载、排队时间计入超时、排队可取消、失败
/// 30 秒负缓存、navigation 身份校验、重定向/HTTP 状态/最终 URL 校验。
/// 快照预热是最低优先级，只在有空闲 worker 且没有 HTML 请求排队时跑。
@MainActor
final class DpWebPrefetcher: NSObject, WKNavigationDelegate {
    static let shared = DpWebPrefetcher()

    // 1.9.168 孤岛分组并行：worker 2→4，且预加载/查看全部最多用 3 个，
    // 恒留 1 个给当前章；当前章排队且无空闲时抢占正在跑的预加载。
    private static let maxWorkers = 4
    /// 1.9.133 13a：失败负缓存由 60 秒改 30 秒——与评论 30 秒重试
    /// （commentFailureRetryDelay）对齐，否则 30 秒重试撞上 60 秒负缓存、
    /// 同 URL 直接返回 nil，重试永远拿不到新数据。注意：重试触发时刻
    /// 与失败时刻相差略多于 30 秒（任务调度开销），边界上刚好放行。
    private static let negativeCacheTTL: TimeInterval = 30
    private static let maxSnapshots = 24

    private final class Waiter {
        let id = UUID()
        let continuation: CheckedContinuation<String?, Never>
        let deadline: Date
        /// 本等待者自己的优先级：共享请求优先级 = 在场等待者最大值，
        /// 当前章等待者取消后只剩预加载时降回去，不借高优先级占 worker。
        let priority: CommentFetchPriority
        var timer: DispatchWorkItem?
        init(continuation: CheckedContinuation<String?, Never>, deadline: Date,
             priority: CommentFetchPriority) {
            self.continuation = continuation
            self.deadline = deadline
            self.priority = priority
        }
    }

    private final class HTMLRequest {
        let key: String
        let url: URL
        let requiredSubstring: String?
        var priority: CommentFetchPriority
        let sequence: Int
        var waiters: [UUID: Waiter] = [:]
        var workerID: Int?
        var navigation: WKNavigation?
        var evaluateAttempts = 0
        init(url: URL, requiredSubstring: String?, priority: CommentFetchPriority, sequence: Int) {
            self.key = url.absoluteString
            self.url = url
            self.requiredSubstring = requiredSubstring
            self.priority = priority
            self.sequence = sequence
        }
    }

    private final class Worker {
        let id: Int
        var webView: WKWebView
        var requestKey: String?
        var snapshotKey: String?
        var navigation: WKNavigation?
        var snapshotToken: UUID?
        init(id: Int, webView: WKWebView) {
            self.id = id
            self.webView = webView
        }
        var isIdle: Bool { requestKey == nil && snapshotKey == nil }
    }

    private final class WaiterIDBox: @unchecked Sendable {
        var id: UUID?
    }

    private var hostWindow: UIWindow?
    private var hostController: UIViewController?
    private var workers: [Worker] = []
    private var requests: [String: HTMLRequest] = [:]
    private var sequence = 0
    private var negativeCache: [String: Date] = [:]
    private var snapshots: [String: UIImage] = [:]
    private var snapshotOrder: [String] = []
    private var snapshotQueue: [URL] = []
    private var snapshotQueued: Set<String> = []
    /// 快照预热引用计数：同 URL 被多次 prefetch 只排一份、计数累加；
    /// cancelPrefetch(urls:) 逐个递减，归零才摘队列/停正在跑的
    /// snapshot worker（孤岛抢占：多等待者只摘自己）。
    private var snapshotRefCounts: [String: Int] = [:]
    private var pumpDelayScheduled = false

    private override init() {
        super.init()
        let controller = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowLevel = .normal - 1
        window.rootViewController = controller
        window.isUserInteractionEnabled = false
        window.alpha = 0.01
        window.isHidden = false
        hostController = controller
        hostWindow = window
    }

    func snapshot(for url: URL) -> UIImage? {
        snapshots[url.absoluteString]
    }

    /// 加载面板页并取回 outerHTML。失败、超时、取消返回 nil。
    /// 同 URL 并发调用合并为一次加载；排队时间计入 timeout；
    /// forceRefresh 绕过失败负缓存（不绕过正在进行的合并请求）。
    /// 1.9.135：默认超时按孤岛 HTTP 口径 20 秒。
    func fetchHTML(for url: URL, timeout: TimeInterval = 20,
                   priority: CommentFetchPriority = .current,
                   requiredSubstring: String? = "__QD_BOOT__",
                   forceRefresh: Bool = false) async -> String? {
        guard !Task.isCancelled, Self.isAllowedURL(url, initialHost: url.host) else { return nil }
        let key = url.absoluteString
        if !forceRefresh, let failedAt = negativeCache[key],
           Date().timeIntervalSince(failedAt) < Self.negativeCacheTTL {
            return nil
        }
        let waiterIDBox = WaiterIDBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiter = Waiter(
                    continuation: continuation,
                    deadline: Date().addingTimeInterval(max(1, timeout)),
                    priority: priority
                )
                waiterIDBox.id = waiter.id
                let request: HTMLRequest
                if let existing = requests[key] {
                    request = existing
                    if priority > request.priority { request.priority = priority }
                } else {
                    sequence += 1
                    request = HTMLRequest(
                        url: url, requiredSubstring: requiredSubstring,
                        priority: priority, sequence: sequence
                    )
                    requests[key] = request
                }
                request.waiters[waiter.id] = waiter
                let timer = DispatchWorkItem { [weak self] in
                    self?.expireWaiter(requestKey: key, waiterID: waiter.id)
                }
                waiter.timer = timer
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + max(1, timeout), execute: timer
                )
                schedule()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiterID = waiterIDBox.id else { return }
                self.cancelWaiter(requestKey: key, waiterID: waiterID)
            }
        }
    }

    /// 1.9.135：面板 HTML 改走 URLSession 直接拉（同 1.9.131 回复直拉的
    /// 款式：浏览器 UA + Referer、带 k 的地址由调用方拼好传进来），不再受
    /// 2 个 WKWebView worker 限制；URLSession 并发不走 worker 池，热评逐段
    /// 拉的并行度只受 CommentRequestLimiter 管。只认 2xx（孤岛只缓存 2xx），
    /// 超时按孤岛 HTTP 口径 20 秒；失败返回 nil，调用方回退 WKWebView。
    /// 注意：带 k 的地址只进这一次网络请求，绝不进 DpWebPrefetcher 的
    /// 请求表/负缓存（那两处以 URL 字符串作 key，k 会进内存 key）。
    nonisolated static func fetchHTMLDirectly(
        url: URL, timeout: TimeInterval = 8, cacheTTL: TimeInterval? = nil
    ) async -> String? { // 1.9.144 C：直拉超时 20→8 秒封顶尾延迟
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        let origin = "\(scheme)://\(host)"
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("\(origin)/", forHTTPHeaderField: "Referer")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        // 请求层短缓存（默认 30 秒、仅 2xx、在途合并）：只决定发不发
        // 网络，不判面板展示过期；forceRefresh 时调用方传 0 绕过。
        // key 只存哈希，带 k 的地址不以明文进缓存表。
        guard !Task.isCancelled,
              let (data, http) = try? await SourceHTTPCache.shared.fetch(
                  request, ttl: cacheTTL
              ) { req in
                  let (data, response) = try await URLSession.shared.data(for: req)
                  guard let http = response as? HTTPURLResponse else {
                      throw SourceHTTPError.notHTTPResponse
                  }
                  return (data, http)
              },
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8), !html.isEmpty
        else { return nil }
        return html
    }

    /// 后台预热快照：最低优先级、去重、数量有上限。
    /// 同 URL 已排队/正在跑时只累加引用计数，不重复排队。
    func prefetch(_ urls: [URL]) {
        for url in urls where Self.isAllowedURL(url, initialHost: url.host) {
            let key = url.absoluteString
            if snapshotQueued.contains(key)
                || workers.contains(where: { $0.snapshotKey == key }) {
                snapshotRefCounts[key, default: 1] += 1
                continue
            }
            guard snapshots[key] == nil, requests[key] == nil else { continue }
            if let failedAt = negativeCache[key],
               Date().timeIntervalSince(failedAt) < Self.negativeCacheTTL { continue }
            snapshotQueued.insert(key)
            snapshotQueue.append(url)
            snapshotRefCounts[key] = 1
        }
        schedulePump()
    }

    /// 抢占式取消全部快照预热：清 snapshotQueue 并 stopLoading 正在
    /// 跑的 snapshot worker，立刻把 worker 让给当前章 fetchHTML。
    /// 只动快照：正在跑的 HTML 请求（含当前章/预加载面板）一律不碰，
    /// 不误杀；取消不记负缓存，之后可重新 prefetch。
    func cancelPrefetch() {
        snapshotQueue.removeAll()
        snapshotQueued.removeAll()
        snapshotRefCounts.removeAll()
        for worker in workers where worker.snapshotKey != nil && worker.requestKey == nil {
            stopSnapshotWorker(worker)
        }
        schedule()
    }

    /// 按 URL 递减快照引用计数：还有别的等待者时只摘自己这一份，
    /// 归零才从队列移除/停正在跑的 snapshot worker。
    func cancelPrefetch(urls: [URL]) {
        var freedWorker = false
        for url in urls {
            let key = url.absoluteString
            guard let count = snapshotRefCounts[key] else { continue }
            if count > 1 {
                snapshotRefCounts[key] = count - 1
                continue
            }
            snapshotRefCounts.removeValue(forKey: key)
            snapshotQueued.remove(key)
            snapshotQueue.removeAll { $0.absoluteString == key }
            if let worker = workers.first(where: {
                $0.snapshotKey == key && $0.requestKey == nil
            }) {
                stopSnapshotWorker(worker)
                freedWorker = true
            }
        }
        if freedWorker { schedule() }
    }

    /// 停一个正在跑快照的 worker 并释放它；navigation/token 一并
    /// 清掉，迟到的 didFinish/截图回调靠身份校验自然失效。
    /// 调用方保证 worker.requestKey == nil，不误杀 HTML 请求。
    private func stopSnapshotWorker(_ worker: Worker) {
        guard let key = worker.snapshotKey else { return }
        worker.snapshotKey = nil
        worker.snapshotToken = nil
        worker.navigation = nil
        snapshotQueued.remove(key)
        snapshotRefCounts.removeValue(forKey: key)
        worker.webView.stopLoading()
    }

    // MARK: - 调度

    private func schedulePump() {
        guard !pumpDelayScheduled else { return }
        pumpDelayScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            self.pumpDelayScheduled = false
            self.schedule()
        }
    }

    private func schedule() {
        let queued = requests.values
            .filter { $0.workerID == nil && !$0.waiters.isEmpty }
            .sorted {
                if $0.priority != $1.priority { return $0.priority > $1.priority }
                return $0.sequence < $1.sequence
            }
        // 当前章在排队且没有空闲 worker：抢占一个正在跑的预加载
        // 请求（等待者收 nil 走各自兜底/退避），不让当前章等预加载跑完。
        if queued.contains(where: { $0.priority == .current }),
           !workers.contains(where: \.isIdle),
           workers.count >= Self.maxWorkers,
           let victim = requests.values.first(where: {
               $0.workerID != nil && $0.priority == .preload
           }) {
            failAndAbandon(victim)
            return // abandon 末尾已重新 schedule
        }
        for request in queued {
            guard let worker = idleWorker(priority: request.priority) else { continue }
            start(request, on: worker)
        }
        let hasQueuedHTML = requests.values.contains { $0.workerID == nil && !$0.waiters.isEmpty }
        guard !hasQueuedHTML else { return }
        while let url = snapshotQueue.first, let worker = idleWorker(priority: .preload) {
            snapshotQueue.removeFirst()
            startSnapshot(url, on: worker)
        }
    }

    private func idleWorker(priority: CommentFetchPriority) -> Worker? {
        // 预留：非当前章请求在已有 maxWorkers-1 个 worker 忙碌时
        // 不再占用最后一个，当前章到达立刻有 worker 可用。
        let busy = workers.filter { !$0.isIdle }.count
        if priority != .current, busy >= Self.maxWorkers - 1 { return nil }
        if let idle = workers.first(where: \.isIdle) { return idle }
        guard workers.count < Self.maxWorkers else { return nil }
        let worker = Worker(id: workers.count, webView: makeWebView())
        workers.append(worker)
        return worker
    }

    /// 抢占收尾：等待者全部收 nil（不记负缓存，预加载退避后可重试），
    /// worker 立刻释放给当前章。
    private func failAndAbandon(_ request: HTMLRequest) {
        for waiter in request.waiters.values {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: nil)
        }
        request.waiters.removeAll()
        abandon(request, markNegative: false)
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            configuration: configuration
        )
        webView.isHidden = false
        webView.alpha = 1
        webView.navigationDelegate = self
        hostController?.view.addSubview(webView)
        return webView
    }

    private func worker(for webView: WKWebView) -> Worker? {
        workers.first { $0.webView === webView }
    }

    private func start(_ request: HTMLRequest, on worker: Worker) {
        request.workerID = worker.id
        worker.requestKey = request.key
        let remaining = request.waiters.values.map { $0.deadline.timeIntervalSinceNow }.max() ?? 20
        let navigation = worker.webView.load(URLRequest(
            url: request.url,
            cachePolicy: .useProtocolCachePolicy,
            timeoutInterval: max(1, remaining)
        ))
        request.navigation = navigation
        worker.navigation = navigation
    }

    private func startSnapshot(_ url: URL, on worker: Worker) {
        worker.snapshotKey = url.absoluteString
        worker.snapshotToken = UUID()
        let navigation = worker.webView.load(URLRequest(
            url: url,
            cachePolicy: .returnCacheDataElseLoad,
            timeoutInterval: 30
        ))
        worker.navigation = navigation
    }

    /// 等待者引用计数收尾（孤岛抢占口径）：fetchHTML 同 URL 合并后
    /// 每个等待者独立摘除——多等待者时只摘自己、共享加载继续；
    /// 最后一个等待者超时/取消才 abandon 并 stopLoading，真停掉
    /// 已发出的加载。摘除后按剩余等待者重算请求优先级。
    private func expireWaiter(requestKey: String, waiterID: UUID) {
        guard let request = requests[requestKey],
              let waiter = request.waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: nil)
        afterWaiterRemoved(request)
    }

    private func cancelWaiter(requestKey: String, waiterID: UUID) {
        guard let request = requests[requestKey],
              let waiter = request.waiters.removeValue(forKey: waiterID) else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(returning: nil)
        afterWaiterRemoved(request)
    }

    private func afterWaiterRemoved(_ request: HTMLRequest) {
        if request.waiters.isEmpty {
            abandon(request, markNegative: false)
        } else if let highest = request.waiters.values.map(\.priority).max() {
            request.priority = highest
        }
    }

    private func abandon(_ request: HTMLRequest, markNegative: Bool) {
        requests.removeValue(forKey: request.key)
        if markNegative { negativeCache[request.key] = Date() }
        if let workerID = request.workerID,
           let worker = workers.first(where: { $0.id == workerID }),
           worker.requestKey == request.key {
            worker.requestKey = nil
            worker.navigation = nil
            worker.webView.stopLoading()
        }
        schedule()
    }

    private func finish(_ request: HTMLRequest, html: String?) {
        guard requests[request.key] === request else { return }
        requests.removeValue(forKey: request.key)
        if html == nil {
            negativeCache[request.key] = Date()
        } else {
            negativeCache.removeValue(forKey: request.key)
        }
        if let workerID = request.workerID,
           let worker = workers.first(where: { $0.id == workerID }),
           worker.requestKey == request.key {
            worker.requestKey = nil
            worker.navigation = nil
        }
        for waiter in request.waiters.values {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: html)
        }
        request.waiters.removeAll()
        schedule()
    }

    private func finishSnapshot(_ worker: Worker, image: UIImage?) {
        guard let key = worker.snapshotKey else { return }
        worker.snapshotKey = nil
        worker.snapshotToken = nil
        worker.navigation = nil
        snapshotQueued.remove(key)
        snapshotRefCounts.removeValue(forKey: key)
        if let image {
            snapshots[key] = image
            snapshotOrder.removeAll { $0 == key }
            snapshotOrder.append(key)
            while snapshotOrder.count > Self.maxSnapshots {
                let old = snapshotOrder.removeFirst()
                snapshots.removeValue(forKey: old)
            }
            negativeCache.removeValue(forKey: key)
        } else {
            negativeCache[key] = Date()
        }
        schedule()
    }

    // MARK: - URL 安全校验

    /// 只放行 http/https；私网/回环/链路本地地址只允许与初始面板同 host
    /// （书源本身就在局域网时），重定向到其它内网地址一律拒绝。
    static func isAllowedURL(_ url: URL, initialHost: String?) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        if isPrivateHost(host) {
            return host == initialHost?.lowercased()
        }
        return true
    }

    static func isPrivateHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".local") || lower == "::1" { return true }
        let parts = lower.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else {
            return lower.hasPrefix("fe80:")
                || (lower.hasPrefix("fc") && lower.contains(":"))
                || (lower.hasPrefix("fd") && lower.contains(":"))
        }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (0, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (169, 254): return true
        case (100, 64...127): return true
        default: return false
        }
    }

    // MARK: - WKNavigationDelegate（全部校验 navigation 身份）

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let worker = worker(for: webView),
              let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let initialHost: String?
        if let key = worker.requestKey, let request = requests[key] {
            initialHost = request.url.host
        } else {
            initialHost = worker.snapshotKey.flatMap { URL(string: $0)?.host }
        }
        if url.scheme == "about" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(Self.isAllowedURL(url, initialHost: initialHost) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let http = navigationResponse.response as? HTTPURLResponse,
           http.statusCode >= 400 {
            decisionHandler(.cancel)
            if let worker = worker(for: webView) {
                failWorker(worker)
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let worker = worker(for: webView),
              worker.navigation === navigation else { return }
        if let key = worker.requestKey, let request = requests[key],
           request.navigation === navigation {
            if let finalURL = webView.url,
               !Self.isAllowedURL(finalURL, initialHost: request.url.host) {
                finish(request, html: nil)
                return
            }
            evaluateHTML(request: request, worker: worker)
            return
        }
        if worker.snapshotKey != nil {
            let token = worker.snapshotToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, weak webView] in
                guard let self, let webView,
                      let worker = self.worker(for: webView),
                      worker.snapshotToken == token, worker.snapshotKey != nil else { return }
                let config = WKSnapshotConfiguration()
                config.rect = CGRect(origin: .zero, size: webView.bounds.size)
                webView.takeSnapshot(with: config) { [weak self] image, _ in
                    guard let self, let worker = self.worker(for: webView),
                          worker.snapshotToken == token else { return }
                    self.finishSnapshot(worker, image: image)
                }
            }
        }
    }

    private func evaluateHTML(request: HTMLRequest, worker: Worker) {
        let navigation = request.navigation
        worker.webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, _ in
            guard let self, self.requests[request.key] === request,
                  request.navigation === navigation else { return }
            let html = result as? String
            if let required = request.requiredSubstring,
               let html, !html.contains(required), request.evaluateAttempts == 0 {
                request.evaluateAttempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, self.requests[request.key] === request,
                          let worker = self.workers.first(where: { $0.id == request.workerID }),
                          worker.requestKey == request.key else { return }
                    self.evaluateHTML(request: request, worker: worker)
                }
                return
            }
            self.finish(request, html: html)
        }
    }

    private func failWorker(_ worker: Worker) {
        if let key = worker.requestKey, let request = requests[key] {
            finish(request, html: nil)
        } else if worker.snapshotKey != nil {
            finishSnapshot(worker, image: nil)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard let worker = worker(for: webView),
              worker.navigation === navigation else { return }
        failWorker(worker)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        guard let worker = worker(for: webView),
              worker.navigation === navigation else { return }
        failWorker(worker)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let worker = worker(for: webView) else { return }
        failWorker(worker)
        let replacement = makeWebView()
        worker.webView.removeFromSuperview()
        worker.webView = replacement
        schedule()
    }
}
