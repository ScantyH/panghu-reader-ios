import Foundation
import Network
import UIKit

/// MCP 服务状态（设置页显示用）。
enum MCPServerStatus: Equatable {
    case stopped
    case waiting
    case connected(clientName: String)
    case calling(tool: String)
    case failed(message: String)

    var text: String {
        switch self {
        case .stopped: return "未启动"
        case .waiting: return "等待 AI 连接"
        case .connected(let name): return "AI 已接入（\(name)）"
        case .calling(let tool): return "正在调用：\(tool)"
        case .failed(let message): return "启动失败：\(message)"
        }
    }
}

/// 工具串行门：同一时间只跑一个工具调用；已有工具在跑时新调用返回可重试错误。
/// initialize / ping / tools/list / resources 不走这道门。
actor MCPToolGate {
    private var busy = false

    func tryAcquire() -> Bool {
        if busy { return false }
        busy = true
        return true
    }

    func release() { busy = false }
}

/// 带超时的竞速执行：操作超时时取消操作任务并抛错。
func mcpWithTimeout<T>(seconds: TimeInterval, operation: @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw MCPToolError.message("处理超时（\(Int(seconds)) 秒）")
        }
        do {
            guard let value = try await group.next() else {
                group.cancelAll()
                throw MCPToolError.message("处理超时（\(Int(seconds)) 秒）")
            }
            group.cancelAll()
            return value
        } catch {
            group.cancelAll()
            throw error
        }
    }
}

/// AI 在线调试（MCP）服务（1.9.105，第 21 条）：局域网 HTTP + MCP JSON-RPC。
/// 口径照模板 MCP.md：Streamable HTTP、无会话 JSON 响应、Bearer 令牌、
/// 通知回 202、GET/DELETE 回 405、一次 TCP 连接只处理一个请求后关闭。
/// 每次启动 App 默认关闭；令牌每次开启时重新生成，关闭即失效。
@MainActor
final class MCPServer: ObservableObject {
    static let shared = MCPServer()
    static let port: UInt16 = 8765
    static let maxBodyBytes = 8 * 1024 * 1024
    static let maxHeaderBytes = 16 * 1024
    static let maxConnections = 8
    static let receiveTimeout: TimeInterval = 60
    static let processingTimeout: TimeInterval = 600

    @Published private(set) var isOn = false
    @Published private(set) var listening = false
    @Published private(set) var status: MCPServerStatus = .stopped
    /// 当前令牌：只放内存，不落盘；重置/关闭后旧令牌立即失效。
    @Published private(set) var token: String?
    @Published private(set) var addresses: [(interface: String, address: String)] = []
    @Published private(set) var lastCall: String?
    @Published private(set) var lastCallAt: Date?

    /// 最近一次 app_search 的结果，供 app_open 按 bookUrl 打开阅读器。
    var lastSearchBooks: [MCPBookRef] = []

    weak var session: Session?

    private var listener: NWListener?
    private var connectionCount = 0
    private var liveConnections: [ObjectIdentifier: MCPConnection] = [:]
    private let gate = MCPToolGate()
    private var hasClient = false
    private var clientName: String?
    private var suspended = false

    private init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(didEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(willEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    // MARK: - 开关与生命周期

    func start(session: Session) {
        guard !isOn else { return }
        self.session = session
        token = Self.newToken()
        hasClient = false
        clientName = nil
        lastCall = nil
        lastCallAt = nil
        lastSearchBooks = []
        suspended = false
        isOn = true
        startListening()
        Diagnostics.shared.record("MCP", "AI 在线调试已开启，端口 \(Self.port)")
    }

    func stop() {
        cancelAllConnections()
        stopListening()
        token = nil
        hasClient = false
        clientName = nil
        isOn = false
        suspended = false
        status = .stopped
        UIApplication.shared.isIdleTimerDisabled = false
        Diagnostics.shared.record("MCP", "AI 在线调试已关闭")
    }

    /// 手动重置令牌：旧配置立即失效，客户端要重新复制配置。
    func resetToken() {
        guard isOn else { return }
        token = Self.newToken()
        hasClient = false
        clientName = nil
        status = .waiting
        Diagnostics.shared.record("MCP", "访问令牌已重置，旧配置失效")
    }

    var preferredAddress: String? {
        addresses.first { $0.interface == "en0" }?.address ?? addresses.first?.address
    }

    var mcpURL: String? {
        guard let address = preferredAddress else { return nil }
        return "http://\(address):\(Self.port)/mcp"
    }

    var mcpConfigJSON: String? {
        guard let url = mcpURL, let token else { return nil }
        let config: [String: Any] = [
            "mcpServers": [
                "panghu": [
                    "type": "http",
                    "url": url,
                    "headers": ["Authorization": "Bearer \(token)"],
                ],
            ],
        ]
        return MCPTools.businessJSON(config)
    }

    // MARK: - 监听

    private func startListening() {
        guard isOn, listener == nil else { return }
        guard let listener = try? NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: Self.port)!) else { return }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listening = true
                    self.addresses = Self.localAddresses()
                    self.status = .waiting
                case .failed(let error):
                    self.listening = false
                    self.status = .failed(message: error.localizedDescription)
                    UIApplication.shared.isIdleTimerDisabled = false
                    Diagnostics.shared.record("MCP", "监听失败：\(error.localizedDescription)")
                case .cancelled:
                    self.listening = false
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                self?.accept(connection)
            }
        }
        listener.start(queue: DispatchQueue(label: "panghu.mcp.listener"))
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func stopListening() {
        listener?.cancel()
        listener = nil
        listening = false
    }

    private func accept(_ connection: NWConnection) {
        guard isOn, connectionCount < Self.maxConnections else {
            connection.cancel()
            return
        }
        connectionCount += 1
        let handler = MCPConnection(connection: connection, server: self)
        liveConnections[ObjectIdentifier(handler)] = handler
        handler.start()
    }

    func connectionClosed(_ handler: MCPConnection) {
        liveConnections.removeValue(forKey: ObjectIdentifier(handler))
        connectionCount = max(0, connectionCount - 1)
    }

    private func cancelAllConnections() {
        let handlers = Array(liveConnections.values)
        liveConnections.removeAll()
        for handler in handlers { handler.cancel() }
    }

    @objc private func didEnterBackground() {
        // 模板同款：进后台释放常亮、停止监听并取消进行中的任务，回到前台恢复。
        guard isOn else { return }
        suspended = true
        cancelAllConnections()
        stopListening()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    @objc private func willEnterForeground() {
        guard isOn, suspended else { return }
        suspended = false
        startListening()
    }

    private static func newToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// 本机非回环 IPv4 地址（en0 是 Wi-Fi）。
    static func localAddresses() -> [(interface: String, address: String)] {
        var out: [(interface: String, address: String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback,
               let sa = current.pointee.ifa_addr,
               Int(sa.pointee.sa_family) == AF_INET {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    sa, socklen_t(MemoryLayout<sockaddr_in>.size),
                    &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                if result == 0 {
                    out.append((interface: String(cString: current.pointee.ifa_name),
                                address: String(cString: host)))
                }
            }
            cursor = current.pointee.ifa_next
        }
        return out
    }

    // MARK: - HTTP + JSON-RPC

    /// 处理一个已收全的 HTTP 请求，返回完整 HTTP 响应字节（含状态行）。
    func handle(method: String, path: String, headers: [String: String], body: Data) async -> Data {
        guard path == "/mcp" || path.hasPrefix("/mcp?") else {
            return Self.httpResponse(status: 404, reason: "Not Found",
                                     body: Self.plainError(code: 404, message: "没有这个地址，只提供 /mcp"))
        }
        // 拒绝带 Origin 的浏览器请求，不启用 CORS。
        if let origin = headers["origin"], !origin.isEmpty {
            return Self.httpResponse(status: 403, reason: "Forbidden",
                                     body: Self.plainError(code: 403, message: "不接受带 Origin 的浏览器请求"))
        }
        if method == "GET" || method == "DELETE" {
            return Self.httpResponse(status: 405, reason: "Method Not Allowed",
                                     body: Self.plainError(code: 405, message: "GET/DELETE 不支持，请用 POST"))
        }
        guard method == "POST" else {
            return Self.httpResponse(status: 405, reason: "Method Not Allowed",
                                     body: Self.plainError(code: 405, message: "只接受 POST"))
        }
        // 每个请求都验证令牌。
        guard let token, let auth = headers["authorization"], auth == "Bearer \(token)" else {
            return Self.httpResponse(status: 401, reason: "Unauthorized",
                                     body: Self.rpcErrorData(id: NSNull(), code: -32001,
                                                             message: "访问令牌不对或缺失，请在 App 的 AI 在线调试页复制最新配置"))
        }
        guard let object = try? JSONSerialization.jsonObject(with: body),
              let request = object as? [String: Any],
              let rpcMethod = request["method"] as? String else {
            return Self.httpResponse(status: 400, reason: "Bad Request",
                                     body: Self.rpcErrorData(id: NSNull(), code: -32700, message: "请求体不是有效的 JSON-RPC"))
        }
        // 通知（没有 id）：只确认收到，不回业务结果。
        guard let rawId = request["id"], !(rawId is NSNull) else {
            return Self.httpResponse(status: 202, reason: "Accepted", body: Data())
        }
        let id: Any = rawId
        let params = request["params"] as? [String: Any] ?? [:]
        switch rpcMethod {
        case "initialize":
            let supported = ["2025-11-25", "2025-06-18", "2025-03-26"]
            let asked = params["protocolVersion"] as? String ?? ""
            let negotiated = supported.contains(asked) ? asked : "2025-11-25"
            let name = (params["clientInfo"] as? [String: Any])?["name"] as? String ?? "AI"
            hasClient = true
            clientName = name
            status = .connected(clientName: name)
            return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcResultData(id: id, result: [
                "protocolVersion": negotiated,
                "capabilities": ["tools": [:], "resources": [:]],
                "serverInfo": ["name": "panghu-mcp", "version": "1.9.105"],
                "instructions": "胖虎阅读 MCP：工具见 tools/list，调试指南见 resources/read panghu://docs/mcp。所有请求都要带 Bearer 令牌。",
            ]))
        case "ping":
            return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcResultData(id: id, result: [:]))
        case "tools/list":
            return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcResultData(id: id, result: [
                "tools": MCPTools.definitions.map { $0.json },
            ]))
        case "tools/call":
            guard let name = params["name"] as? String, !name.isEmpty else {
                return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcErrorData(id: id, code: -32602, message: "tools/call 需要 name 参数"))
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let result = await callTool(name: name, arguments: arguments)
            return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcResultData(id: id, result: result))
        case "resources/list":
            let docs: [(String, String)] = [
                ("mcp", "胖虎阅读 MCP 调试指南"),
                ("css", "胖虎阅读 CSS 指南"),
                ("source", "胖虎阅读书源指南"),
                ("modules", "胖虎阅读书源模块指南"),
                ("workflow", "胖虎阅读 AI 调试工作流"),
            ]
            return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcResultData(id: id, result: [
                "resources": docs.map { doc in
                    ["uri": "panghu://docs/\(doc.0)",
                     "name": doc.1,
                     "mimeType": "text/markdown"]
                },
            ]))
        case "resources/read":
            guard let uri = params["uri"] as? String,
                  uri.hasPrefix("panghu://docs/"),
                  let text = MCPTools.guideTexts[String(uri.dropFirst("panghu://docs/".count))] else {
                return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcErrorData(id: id, code: -32602, message: "未知的资源 URI，只提供 panghu://docs/{mcp,css,source,modules,workflow}"))
            }
            return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcResultData(id: id, result: [
                "contents": [[
                    "uri": uri,
                    "mimeType": "text/markdown",
                    "text": text,
                ]],
            ]))
        default:
            return Self.httpResponse(status: 200, reason: "OK", body: Self.rpcErrorData(id: id, code: -32601, message: "未知方法：\(rpcMethod)"))
        }
    }

    /// 串行执行一个工具：返回 tools/call 的 result 字典。
    private func callTool(name: String, arguments: [String: Any]) async -> [String: Any] {
        guard MCPTools.isKnownTool(name) else {
            return MCPToolResult.text(["ok": false, "error": "没有这个工具：\(name)，用 tools/list 看可用的工具"]).json
        }
        guard await gate.tryAcquire() else {
            return MCPToolResult.text(["ok": false, "error": "已有工具正在执行，请稍后再试"]).json
        }
        status = .calling(tool: name)
        lastCall = name
        lastCallAt = Date()
        let result: MCPToolResult
        do {
            result = try await mcpWithTimeout(seconds: Self.processingTimeout) {
                try await MCPTools.call(name: name, arguments: arguments, server: self)
            }
        } catch {
            result = .text(["ok": false, "error": (error as? LocalizedError)?.errorDescription ?? error.localizedDescription])
        }
        await gate.release()
        status = hasClient ? .connected(clientName: clientName ?? "AI") : .waiting
        Diagnostics.shared.record("MCP", "工具 \(name) \(result.isError ? "失败" : "成功")")
        return result.json
    }

    // MARK: - 响应拼装

    nonisolated static func httpResponse(status: Int, reason: String, body: Data, contentType: String = "application/json") -> Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    nonisolated static func plainError(code: Int, message: String) -> Data {
        jsonData(["error": ["code": code, "message": message]])
    }

    static func rpcResultData(id: Any, result: [String: Any]) -> Data {
        jsonData(["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func rpcErrorData(id: Any, code: Int, message: String) -> Data {
        jsonData(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    nonisolated static func jsonData(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}

/// 一条 TCP 连接：只处理一个 HTTP 请求，处理完就关闭（模板同款）。
/// 收包限时 60 秒、请求体上限 8 MiB、请求头上限 16 KiB。
final class MCPConnection {
    private let connection: NWConnection
    private weak var server: MCPServer?
    private let queue = DispatchQueue(label: "panghu.mcp.connection")
    private var buffer = Data()
    private var headersParsed = false
    private var method = ""
    private var path = ""
    private var headers: [String: String] = [:]
    private var contentLength = 0
    private var headerLength = 0
    private var finished = false
    private var cleanedUp = false
    private var receiveTimer: DispatchWorkItem?

    init(connection: NWConnection, server: MCPServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receive()
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        let timer = DispatchWorkItem { [weak self] in self?.close() }
        receiveTimer = timer
        queue.asyncAfter(deadline: .now() + MCPServer.receiveTimeout, execute: timer)
    }

    func cancel() { close() }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if error != nil { self.close(); return }
            if self.handleBuffer() { return }
            if isComplete { self.close(); return }
            self.receive()
        }
    }

    /// 收到完整请求返回 true（已转交处理，不再收包）。
    private func handleBuffer() -> Bool {
        if !headersParsed {
            guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > MCPServer.maxHeaderBytes { close(); return true }
                return false
            }
            let headData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            guard let head = String(data: headData, encoding: .utf8) else { close(); return true }
            let lines = head.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { close(); return true }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { close(); return true }
            method = String(parts[0])
            path = String(parts[1])
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
            headersParsed = true
            headerLength = range.upperBound
            contentLength = Int(headers["content-length"] ?? "") ?? 0
            if contentLength > MCPServer.maxBodyBytes {
                respond(status: 413, reason: "Payload Too Large",
                        body: MCPServer.plainError(code: 413, message: "请求体超过 8 MiB"))
                return true
            }
            // GET / DELETE 不需要 body，直接处理。
            if method == "GET" || method == "DELETE" {
                dispatch(body: Data())
                return true
            }
            if method != "POST" {
                respond(status: 405, reason: "Method Not Allowed",
                        body: MCPServer.plainError(code: 405, message: "只接受 POST"))
                return true
            }
            if headers["content-length"] == nil {
                respond(status: 400, reason: "Bad Request",
                        body: MCPServer.plainError(code: 400, message: "HTTP/1.1 请求需要 Content-Length"))
                return true
            }
        }
        if buffer.count >= headerLength + contentLength {
            let body = buffer.subdata(in: headerLength..<(headerLength + contentLength))
            dispatch(body: body)
            return true
        }
        return false
    }

    private func dispatch(body: Data) {
        receiveTimer?.cancel()
        guard let server else { close(); return }
        let method = self.method
        let path = self.path
        let headers = self.headers
        Task {
            let response = await server.handle(method: method, path: path, headers: headers, body: body)
            // 回到本连接的串行队列再发响应：finished / cleanedUp 只在这一条队列上动。
            self.queue.async { self.respondRaw(response) }
        }
    }

    private func respond(status: Int, reason: String, body: Data) {
        respondRaw(MCPServer.httpResponse(status: status, reason: reason, body: body))
    }

    private func respondRaw(_ data: Data) {
        guard !finished else { return }
        finished = true
        receiveTimer?.cancel()
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
            self?.cleanup()
        })
        // 30 秒发送限时。
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.connection.cancel()
            self?.cleanup()
        }
    }

    private func close() {
        guard !finished else { return }
        finished = true
        receiveTimer?.cancel()
        connection.cancel()
        cleanup()
    }

    private func cleanup() {
        guard !cleanedUp else { return }
        cleanedUp = true
        receiveTimer?.cancel()
        if let server {
            Task { @MainActor in server.connectionClosed(self) }
        }
    }
}
