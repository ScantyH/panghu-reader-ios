import Foundation

/// 订阅 `/reader3/searchBookMultiSSE`：每个书源搜到结果就推一批，
/// 和网页端一致，先出结果先显示，不等到全部书源跑完。
final class SearchStream: NSObject {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()

    private var onBooks: (([SearchHit]) -> Void)?
    private var onEnd: (() -> Void)?
    private var onSourceError: ((String) -> Void)?
    private var onError: ((String) -> Void)?
    private var finished = false
    /// 上次收到 SSE 数据的时间（主线程更新），供 90 秒无数据超时判断。
    private var lastDataAt = Date()
    /// 每次 start()/stop() 都 +1：旧会话晚到的回调（取消、end 帧、主线程派发）
    /// 拿到的 generation 已过期，直接丢弃，绝不能结束/污染新搜索。
    private var generation = 0
    /// 当前会话创建时的 generation；回调先比对它，过期即丢弃。
    private var sessionGeneration = 0

    func start(
        baseURL: URL,
        token: String,
        key: String,
        bundle: String?,
        group: String? = nil,
        sourceUrl: String? = nil,
        sourceUrls: [String] = [],
        concurrency: Int = 6,
        onBooks: @escaping ([SearchHit]) -> Void,
        onEnd: @escaping () -> Void,
        onSourceError: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        stop()
        self.onBooks = onBooks
        self.onEnd = onEnd
        self.onSourceError = onSourceError
        self.onError = onError
        generation += 1
        sessionGeneration = generation
        finished = false

        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("reader3/searchBookMultiSSE"),
            resolvingAgainstBaseURL: false
        ) else { return }
        var items = [URLQueryItem(name: "key", value: key)]
        // 后端 SSE 支持并发搜索（默认 4，上限 30）；并发数由「网络与缓存设置」控制。
        items.append(URLQueryItem(name: "concurrency", value: String(min(30, max(1, concurrency)))))
        if let bundle, !bundle.isEmpty {
            items.append(URLQueryItem(name: "bookSourceBundle", value: bundle))
        }
        if let group, !group.isEmpty {
            items.append(URLQueryItem(name: "bookSourceGroup", value: group))
        }
        if let sourceUrl, !sourceUrl.isEmpty {
            items.append(URLQueryItem(name: "bookSourceUrl", value: sourceUrl))
        }
        if !sourceUrls.isEmpty {
            items.append(URLQueryItem(name: "bookSourceUrls", value: sourceUrls.joined(separator: ",")))
        }
        if !token.isEmpty {
            items.append(URLQueryItem(name: "token", value: token))
        }
        components.queryItems = items
        guard let url = components.url else { return }

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60 * 30
        configuration.timeoutIntervalForResource = 60 * 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
        lastDataAt = Date()
        scheduleTimeoutCheck()
    }

    func stop() {
        // 同步标记结束并换 generation：旧会话晚到的取消回调进 finish() 时
        // 会因 generation 不符被丢弃，不会提前结束随后开始的新搜索。
        finished = true
        generation += 1
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        buffer.removeAll()
        onBooks = nil
        onEnd = nil
        onSourceError = nil
        onError = nil
    }

    private func finish() {
        guard generation == sessionGeneration, !finished else { return }
        finished = true
        let generation = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation else { return }
            self.onEnd?()
        }
        task?.cancel()
    }

    /// 客户端超时：SSE 会话本身设了 30 分钟，服务端流挂起不结束时搜索
    /// 会转圈半小时。这里按“90 秒无任何数据”停流并报错；有数据就顺延。
    /// 用 generation 过期即丢弃，旧搜索的延时检查不会误杀新搜索。
    private func scheduleTimeoutCheck() {
        let generationAtStart = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
            guard let self, self.generation == generationAtStart, !self.finished else { return }
            if Date().timeIntervalSince(self.lastDataAt) < 90 {
                self.scheduleTimeoutCheck()
                return
            }
            let onError = self.onError
            self.stop()
            onError?("搜索超时（90 秒无响应），请稍后重试")
        }
    }
}

extension SearchStream: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard generation == sessionGeneration else {
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            // 登录过期：后端返回的是普通 JSON 而非 SSE 帧，等正文解析会丢信号；
            // 这里直接发登录通知并报错，不用等流结束。
            NotificationCenter.default.post(name: .panghuNeedsLogin, object: nil)
            let onError = self.onError
            completionHandler(.cancel)
            stop()
            DispatchQueue.main.async { onError?("登录已过期，请重新登录") }
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        DispatchQueue.main.async { [weak self] in self?.lastDataAt = Date() }
        buffer.append(data)
        let separator = Data("\n\n".utf8)
        while let range = buffer.range(of: separator) {
            let frameData = buffer.subdata(in: 0..<range.lowerBound)
            buffer.removeSubrange(0..<range.upperBound)
            handle(frameData)
        }
    }

    private func handle(_ data: Data) {
        // 旧会话在 stop() 后仍可能收到残留帧：直接丢弃。
        guard generation == sessionGeneration else { return }
        let generation = generation
        let text = String(decoding: data, as: UTF8.self)
        // 非 SSE 的裸 JSON 信封（如 401/登录过期时后端直接返回的 JSON，
        // 没有 data: 前缀）：按信封处理，而不是静默忽略。
        if handleBareEnvelope(text, generation: generation) { return }
        var isEnd = false
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("event:") {
                if trimmed.contains("end") { isEnd = true }
                continue
            }
            guard trimmed.hasPrefix("data:") else { continue }
            let json = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard json != "{}", let payload = json.data(using: .utf8) else { continue }
            if let envelope = try? JSONDecoder().decode(APIEnvelope<[SearchHit]>.self, from: payload) {
                if envelope.isSuccess == false {
                    // 单个书源失败（404/超时/解析失败）不影响其他书源：
                    // 只通知 UI 记一笔，不终止整个搜索流。
                    let message = envelope.errorMsg ?? "搜索失败"
                    if message == "NEED_LOGIN" {
                        // 登录过期是整会话的问题，不是单个书源失败：直接报错结束。
                        NotificationCenter.default.post(name: .panghuNeedsLogin, object: nil)
                        let onError = self.onError
                        finish()
                        DispatchQueue.main.async { onError?("登录已过期，请重新登录") }
                        return
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation else { return }
                        self.onSourceError?(message)
                    }
                    continue
                }
                if let books = envelope.data, !books.isEmpty {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == generation else { return }
                        self.onBooks?(books)
                    }
                }
            }
        }
        if isEnd { finish() }
    }

    /// 裸 JSON 信封：返回 true 表示已处理，调用方不再按 SSE 行解析。
    private func handleBareEnvelope(_ text: String, generation: Int) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let payload = trimmed.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(APIEnvelope<[SearchHit]>.self, from: payload) else {
            return false
        }
        if envelope.isSuccess == false {
            let message = envelope.errorMsg ?? "搜索失败"
            if message == "NEED_LOGIN" {
                NotificationCenter.default.post(name: .panghuNeedsLogin, object: nil)
                let onError = self.onError
                finish()
                DispatchQueue.main.async { onError?("登录已过期，请重新登录") }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.onSourceError?(message)
                }
            }
            return true
        }
        if let books = envelope.data, !books.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.onBooks?(books)
            }
            return true
        }
        return false
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // 旧会话的取消/完成回调可能晚于新 start() 到达：过期即丢弃。
        guard generation == sessionGeneration else { return }
        let generation = generation
        if let error, (error as NSError).code != NSURLErrorCancelled {
            let message = error.localizedDescription
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.onError?(message)
                self.onEnd?()
            }
        } else {
            // 最后一帧可能没有 trailing "\n\n"，一直留在 buffer 里没被解析：
            // 流正常结束时先把它当一帧处理（如裸 JSON 错误信封），再结束。
            if !buffer.isEmpty {
                let rest = buffer
                buffer.removeAll()
                handle(rest)
            }
            finish()
        }
    }
}
