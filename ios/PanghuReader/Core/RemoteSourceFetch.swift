import Foundation

/// 远程书源/RSS 清单文件本地直抓：App 直接 GET 用户给的链接解析，
/// 不再经后端 readRemoteSourceFile 代抓；抓回的书源入库仍走后端
/// 书源库（书源管理）。
enum RemoteSourceFetch {
    static func fetchItems(url text: String) async throws -> [Any] {
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw APIError(message: "链接不是 http/https 地址")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw APIError(message: "链接打开失败（HTTP \(http.statusCode)）")
        }
        return parse(data)
    }

    /// 清单可能是 JSON 数组、单对象，或数组里嵌 JSON 字符串
    /// （原后端返回口径），都摊平成条目数组。
    static func parse(_ data: Data) -> [Any] {
        guard let json = try? JSONSerialization.jsonObject(with: data)
        else { return [] }
        if let list = json as? [Any] {
            return list.flatMap { item -> [Any] in
                if let text = item as? String,
                   let inner = try? JSONSerialization.jsonObject(
                    with: Data(text.utf8)) {
                    return inner as? [Any] ?? [inner]
                }
                return [item]
            }
        }
        return [json]
    }
}
