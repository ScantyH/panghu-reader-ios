import Foundation
import CryptoKit

/// 请求层短缓存（孤岛 HTTP 短缓存口径）：声明式无 body 的 GET 默认
/// 30 秒，调用方/书源可显式给 0–300 秒（0 关）；仅 2xx 入缓存，
/// POST/带 body 不缓存；同 key 在途合并，只发一次网络。
///
/// 铁律：这里只决定「这次请求发不发网络」，永不参与展示过期判定。
/// 展示可用性只看数据包 isFresh 口径（非空恒可用、空 300 秒），
/// 短缓存过期绝不能让已上屏的正文/评论被判过期重拉（1.9.143 前
/// TTL 误借教训）。后端 /reader3 的 POST 接口不进此层。
///
/// key 含方法+URL+请求头指纹（含 Cookie，只存哈希不存明文）+
/// charset+超时+缓存时长，换登录态/换头不串缓存。
actor SourceHTTPCache {
    static let shared = SourceHTTPCache()

    static let defaultTTL: TimeInterval = 30
    static let maxTTL: TimeInterval = 300
    /// 内存上限：短缓存只压重复请求，不做长驻存储；超限按到期先逐出。
    private static let maxEntries = 128
    private static let maxBytes = 16 * 1024 * 1024

    private struct Entry {
        let data: Data
        let statusCode: Int
        let headers: [String: String]
        let url: URL?
        let expiresAt: Date
    }

    /// 在途合并登记：共享任务 + 等待者引用计数（孤岛抢占口径）。
    /// 多等待者时某个等待者取消只摘自己；最后一个等待者取消才
    /// cancel 共享 Task，真把已发出的请求停掉给当前章让路。
    private final class Flight {
        let id = UUID()
        var task: Task<(Data, HTTPURLResponse), Error>?
        var waiters: Set<UUID> = []
        var finished = false
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Flight] = [:]
    private var totalBytes = 0

    /// 规范化 TTL：nil = 默认 30 秒；显式值钳到 0–300，0 表示关。
    static func normalizedTTL(_ ttl: TimeInterval?) -> TimeInterval {
        guard let ttl else { return defaultTTL }
        guard ttl.isFinite else { return defaultTTL }
        return min(maxTTL, max(0, ttl))
    }

    /// 是否可缓存：GET 且无 body 且 TTL>0。POST/带 body/HEAD 等一律不缓存。
    static func isCacheable(_ request: URLRequest, ttl: TimeInterval) -> Bool {
        guard ttl > 0 else { return false }
        let method = (request.httpMethod ?? "GET").uppercased()
        guard method == "GET" else { return false }
        if let body = request.httpBody, !body.isEmpty { return false }
        if request.httpBodyStream != nil { return false }
        return request.url != nil
    }

    private static func key(for request: URLRequest, ttl: TimeInterval, charset: String) -> String {
        var parts: [String] = [
            (request.httpMethod ?? "GET").uppercased(),
            request.url?.absoluteString ?? "",
            "ttl=\(Int(ttl))",
            "charset=\(charset.lowercased())",
            "timeout=\(Int(request.timeoutInterval))",
        ]
        // 请求头指纹：只进哈希，Cookie 等敏感头不以明文留在内存 key 里。
        let headers = (request.allHTTPHeaderFields ?? [:])
            .map { "\($0.key.lowercased()):\($0.value)" }
            .sorted()
        parts.append(contentsOf: headers)
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1f}").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 带短缓存+在途合并的请求。不可缓存的请求直发，不登记、不合并
    /// （调用方取消直接传导到 perform）。失败不入缓存（下一次照常
    /// 发网络）。等待者取消只摘自己；最后一个等待者取消才 cancel
    /// 共享任务（孤岛抢占：预加载已发出的请求也要能停）。
    func fetch(
        _ request: URLRequest,
        ttl: TimeInterval?,
        charset: String = "",
        perform: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        let ttl = Self.normalizedTTL(ttl)
        guard Self.isCacheable(request, ttl: ttl) else {
            return try await perform(request)
        }
        let key = Self.key(for: request, ttl: ttl, charset: charset)
        pruneExpired()
        if let entry = entries[key], entry.expiresAt > Date(),
           let response = HTTPURLResponse(
               url: entry.url ?? request.url ?? URL(fileURLWithPath: "/"),
               statusCode: entry.statusCode,
               httpVersion: "HTTP/1.1",
               headerFields: entry.headers
           ) {
            return (entry.data, response)
        }
        // 已完成但还没被等待者收尾的登记不许再加入（会拿到旧结果），
        // 直接换新登记发新请求；旧等待者靠 flightID 校验不误摘新登记。
        let flight: Flight
        if let existing = inFlight[key], !existing.finished, existing.task != nil {
            flight = existing
        } else {
            flight = Flight()
            inFlight[key] = flight
            let flightID = flight.id
            flight.task = Task<(Data, HTTPURLResponse), Error> {
                do {
                    let result = try await perform(request)
                    // 入缓存由共享任务自己做：创建者先取消、其余等待者
                    // 还在时结果照样入短缓存，不依赖某个等待者收尾。
                    await self.finishFlight(key: key, flightID: flightID,
                                            result: result, ttl: ttl)
                    return result
                } catch {
                    await self.finishFlight(key: key, flightID: flightID,
                                            result: nil, ttl: ttl)
                    throw error
                }
            }
        }
        guard let task = flight.task else {
            // 登记刚建任务必在；走到这里只可能是并发收尾竞速，直发兜底。
            return try await perform(request)
        }
        let waiterID = UUID()
        flight.waiters.insert(waiterID)
        let flightID = flight.id
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { await self.cancelWaiter(key: key, flightID: flightID,
                                               waiterID: waiterID) }
            }
            releaseWaiter(key: key, flightID: flightID, waiterID: waiterID)
            return result
        } catch {
            releaseWaiter(key: key, flightID: flightID, waiterID: waiterID)
            throw error
        }
    }

    /// 共享任务收尾：标记完成并摘登记（新请求不再加入旧任务），
    /// 仅 2xx 入缓存；错误状态码由调用方校验，这里不缓存错误页。
    /// 登记已被抢占取消摘除/被新任务替换时不入缓存、不动新登记。
    private func finishFlight(key: String, flightID: UUID,
                              result: (Data, HTTPURLResponse)?, ttl: TimeInterval) {
        guard let flight = inFlight[key], flight.id == flightID else { return }
        flight.finished = true
        inFlight[key] = nil
        if let result, (200..<300).contains(result.1.statusCode) {
            store(key: key, data: result.0, response: result.1, ttl: ttl)
        }
    }

    /// 等待者取消：只摘自己；摘完再无等待者且任务未完成时
    /// cancel 共享 Task 并摘登记，后来者发新请求不加入已取消任务。
    private func cancelWaiter(key: String, flightID: UUID, waiterID: UUID) {
        guard let flight = inFlight[key], flight.id == flightID else { return }
        flight.waiters.remove(waiterID)
        if flight.waiters.isEmpty, !flight.finished {
            inFlight[key] = nil
            flight.task?.cancel()
        }
    }

    /// 等待者正常拿到结果/错误后摘自己（与 cancelWaiter 幂等互斥：
    /// 先摘到的算数，后到的因登记/等待者已不在而无操作）。
    private func releaseWaiter(key: String, flightID: UUID, waiterID: UUID) {
        guard let flight = inFlight[key], flight.id == flightID else { return }
        flight.waiters.remove(waiterID)
        if flight.waiters.isEmpty, flight.finished {
            inFlight[key] = nil
        }
    }

    private func store(key: String, data: Data, response: HTTPURLResponse, ttl: TimeInterval) {
        guard data.count <= Self.maxBytes else { return }
        if let old = entries[key] { totalBytes -= old.data.count }
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            headers[String(describing: name)] = String(describing: value)
        }
        entries[key] = Entry(
            data: data,
            statusCode: response.statusCode,
            headers: headers,
            url: response.url,
            expiresAt: Date().addingTimeInterval(ttl)
        )
        totalBytes += data.count
        pruneExpired()
        // 超限逐出最早到期的，直到回到上限内。
        while entries.count > Self.maxEntries || totalBytes > Self.maxBytes {
            guard let victim = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt }) else { break }
            totalBytes -= victim.value.data.count
            entries[victim.key] = nil
        }
    }

    private func pruneExpired() {
        let now = Date()
        let expired = entries.filter { $0.value.expiresAt <= now }
        for (key, entry) in expired {
            totalBytes -= entry.data.count
            entries[key] = nil
        }
        if totalBytes < 0 { totalBytes = 0 }
    }

    /// 当前占用（存储页「图片与请求」组统计用）。
    func currentBytes() -> Int64 {
        pruneExpired()
        return Int64(totalBytes)
    }

    /// 清空短缓存（存储页分类清理用）；在途请求不取消，回来后
    /// 仍可能写入一份新结果——那是清理之后的新请求，不算没清干净。
    func clear() {
        entries.removeAll()
        totalBytes = 0
    }
}
