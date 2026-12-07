import Foundation

/// 与 reader-panghu 后端通信的薄客户端。只保留登录前必需的一步：
/// 探测实例是否开启账号体系（`reader3/getAuthMode`）。
/// 登录与地址规范化统一走 `APIClient`（`APIClient.normalizeBase` /
/// `APIClient.login`），这里不再重复实现，避免两套登录链行为分叉。
struct BackendClient {
    enum Failure: LocalizedError {
        case network(String)
        case server(String)

        var errorDescription: String? {
            switch self {
            case .network(let message): return "连接失败：\(message)"
            case .server(let message): return message
            }
        }
    }

    static func authEnabled(base: URL) async throws -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("reader3/getAuthMode"))
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let envelope = try JSONDecoder().decode(APIEnvelope<AuthMode>.self, from: data)
            return envelope.data?.enabled ?? true
        } catch let error as DecodingError {
            throw Failure.server("实例响应格式不对：\(error.localizedDescription)")
        } catch {
            throw Failure.network(error.localizedDescription)
        }
    }
}
