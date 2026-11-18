import Foundation

/// 与 reader-panghu 后端通信的薄客户端。只覆盖外壳需要的两个动作：
/// 登录拿 token、规范化实例地址。
struct BackendClient {
    struct Envelope<T: Decodable>: Decodable {
        let isSuccess: Bool?
        let errorMsg: String?
        let data: T?
    }

    struct LoginPayload: Decodable {
        let username: String
        let token: String
    }

    struct AuthMode: Decodable {
        let enabled: Bool
        let userCount: Int?
    }

    enum Failure: LocalizedError {
        case badURL
        case network(String)
        case server(String)

        var errorDescription: String? {
            switch self {
            case .badURL: return "实例地址不合法，请填写 http(s):// 开头的地址"
            case .network(let message): return "连接失败：\(message)"
            case .server(let message): return message
            }
        }
    }

    /// 允许用户只填域名或带端口，自动补 https 并去掉尾部斜杠。
    static func normalizeBase(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    static func authEnabled(base: URL) async throws -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("reader3/getAuthMode"))
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let envelope = try JSONDecoder().decode(Envelope<AuthMode>.self, from: data)
            return envelope.data?.enabled ?? true
        } catch let error as DecodingError {
            throw Failure.server("实例响应格式不对：\(error.localizedDescription)")
        } catch {
            throw Failure.network(error.localizedDescription)
        }
    }

    static func login(base: URL, username: String, password: String) async throws -> LoginPayload {
        var request = URLRequest(url: base.appendingPathComponent("reader3/login"))
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["username": username, "password": password])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.network("没有收到 HTTP 响应") }
            let envelope = try JSONDecoder().decode(Envelope<LoginPayload>.self, from: data)
            if envelope.isSuccess == false {
                throw Failure.server(envelope.errorMsg ?? "登录失败（HTTP \(http.statusCode)）")
            }
            guard let payload = envelope.data, !payload.token.isEmpty else {
                throw Failure.server("登录响应缺少 token（HTTP \(http.statusCode)）")
            }
            return payload
        } catch let failure as Failure {
            throw failure
        } catch let error as DecodingError {
            throw Failure.server("响应格式不对：\(error.localizedDescription)")
        } catch {
            throw Failure.network(error.localizedDescription)
        }
    }
}
