import Foundation

/// Cay 引擎的网络层。Cookie 走共享 `HTTPCookieStorage`（与 App 其它请求一致，
/// 符合 Cay「Cookie 仍与 App 共享」的约定）。
final class CayHTTPClient {

    struct Response {
        let status: Int
        let url: String
        let headers: [String: String]
        let body: String
    }

    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.httpShouldSetCookies = true
        configuration.httpCookieStorage = HTTPCookieStorage.shared
        configuration.httpShouldAcceptCookies = true
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: configuration)
    }

    static func buildRequest(url: String,
                             method: String = "GET",
                             headers: [String: String] = [:],
                             body: String? = nil,
                             timeout: Double? = nil) throws -> URLRequest {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed) else {
            throw CaySourceError.request("无效 URL：\(trimmed)")
        }
        var request = URLRequest(url: parsed)
        request.httpMethod = method.uppercased()
        for (key, value) in headers where !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body, method.uppercased() != "GET" {
            request.httpBody = body.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded; charset=utf-8",
                                 forHTTPHeaderField: "Content-Type")
            }
        }
        if let timeout { request.timeoutInterval = max(3, timeout) }
        return request
    }

    func request(_ request: URLRequest, charset: String = "") async throws -> Response {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CaySourceError.request("不是 HTTP 响应")
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        var body = SourceHTTP.decode(data, charset: charset, contentType: contentType, html: true) ?? ""
        if body.isEmpty, let fallback = String(data: data, encoding: .utf8) { body = fallback }
        return Response(status: http.statusCode, url: http.url?.absoluteString ?? request.url?.absoluteString ?? "",
                        headers: Self.headerMap(http), body: body)
    }

    /// 同步请求（给 JavaScriptCore 宿主用；JS 线程本来就在后台队列）。
    func requestSync(_ request: URLRequest, charset: String = "") throws -> Response {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box { var result: Result<Response, Error> = .failure(CaySourceError.timeout) }
        let box = Box()
        let task = session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                box.result = .failure(error)
                return
            }
            guard let data, let http = response as? HTTPURLResponse else {
                box.result = .failure(CaySourceError.request("不是 HTTP 响应"))
                return
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")
            var body = SourceHTTP.decode(data, charset: charset, contentType: contentType, html: true) ?? ""
            if body.isEmpty, let fallback = String(data: data, encoding: .utf8) { body = fallback }
            box.result = .success(Response(
                status: http.statusCode,
                url: http.url?.absoluteString ?? request.url?.absoluteString ?? "",
                headers: Self.headerMap(http), body: body))
        }
        task.resume()
        let wait = request.timeoutInterval > 0 ? request.timeoutInterval : 30
        if semaphore.wait(timeout: .now() + wait + 5) == .timedOut {
            task.cancel()
            throw CaySourceError.timeout
        }
        return try box.result.get()
    }

    static func headerMap(_ http: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            result[String(describing: key)] = String(describing: value)
        }
        return result
    }
}
