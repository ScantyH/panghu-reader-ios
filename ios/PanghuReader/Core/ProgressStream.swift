import Foundation

/// 订阅后端 `/reader3/progressSSE`：任一设备写入进度，这里立刻收到。
/// 断线由 URLSession 重试；ReaderView 同时保留 15 秒轮询兜底。
final class ProgressStream: NSObject {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var onUpdate: ((Progress) -> Void)?
    private(set) var isRunning = false

    func start(baseURL: URL, token: String, onUpdate: @escaping (Progress) -> Void) {
        stop()
        self.onUpdate = onUpdate

        var components = URLComponents(
            url: baseURL.appendingPathComponent("reader3/progressSSE"),
            resolvingAgainstBaseURL: false
        )
        if !token.isEmpty {
            components?.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        guard let url = components?.url else { return }

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60 * 60 * 24
        configuration.timeoutIntervalForResource = 60 * 60 * 24
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session

        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let task = session.dataTask(with: request)
        self.task = task
        isRunning = true
        task.resume()
    }

    func stop() {
        isRunning = false
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        buffer.removeAll()
        onUpdate = nil
    }
}

extension ProgressStream: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        isRunning = false
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        let separator = Data("\n\n".utf8)
        while let range = buffer.range(of: separator) {
            let frame = buffer.subdata(in: 0..<range.lowerBound)
            buffer.removeSubrange(0..<range.upperBound)
            let text = String(decoding: frame, as: UTF8.self)
            for line in text.split(separator: "\n") {
                guard line.hasPrefix("data:") else { continue }
                let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard let payload = json.data(using: .utf8),
                      let progress = try? JSONDecoder().decode(Progress.self, from: payload) else { continue }
                DispatchQueue.main.async { [weak self] in
                    self?.onUpdate?(progress)
                }
            }
        }
    }
}
