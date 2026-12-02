import Foundation

/// 本地书源线路的解析与测速。
/// 书源把线路写在 WebView 源 HTML 里（`{name:'…',url:'…'}` 或 `var API = '…'`），
/// 与后端 reader3 的 `getSourceLines` 不同，这里完全在本机解析。
enum LocalSourceLineProbe {
    static func lines(for source: OfflineSource) -> [(name: String, url: String)] {
        guard let data = source.rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let html = dict["html"] as? String else { return [] }
        var result: [(name: String, url: String)] = []
        let regex = try? NSRegularExpression(
            pattern: "\\{\\s*name:\\s*[\"']([^\"']+)[\"']\\s*,\\s*url:\\s*[\"']([^\"']+)[\"']\\s*\\}"
        )
        let ns = html as NSString
        for match in regex?.matches(in: html, range: NSRange(location: 0, length: ns.length)) ?? [] {
            let name = ns.substring(with: match.range(at: 1))
            let url = ns.substring(with: match.range(at: 2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 空地址是书源里预留的“第三线路”，不算可用线路，直接不展示。
            guard !url.isEmpty, !result.contains(where: { $0.url == url }) else { continue }
            result.append((name: name, url: url))
        }
        if result.isEmpty,
           let match = try? NSRegularExpression(pattern: "var\\s+API\\s*=\\s*[\"']([^\"']+)[\"']")
            .firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) {
            result.append((name: "主线路", url: ns.substring(with: match.range(at: 1))))        }
        return result
    }

    static func currentLine(for source: OfflineSource) -> String {
        UserDefaults.standard
            .dictionary(forKey: "offline.cache.\(source.bookSourceUrl)")?["qdBaseOverride"] as? String ?? ""
    }

    static func measure(_ raw: String, key: String) async -> (ms: Int?, reason: String?) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return (nil, "空地址") }
        var candidates: [String] = []
        if text.contains("://") {
            candidates = [text]
        } else if text.contains(":") {
            candidates = ["http://" + text, "https://" + text]
        } else {
            candidates = ["https://" + text, "http://" + text]
        }
        var reasons: [String] = []
        for candidate in candidates {
            var probe = candidate
            if !key.isEmpty {
                let escaped = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
                probe = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/source/check?k=" + escaped
            }
            guard let url = URL(string: probe) else {
                reasons.append("地址不合法")
                continue
            }
            for method in ["HEAD", "GET"] {
                var request = URLRequest(url: url)
                request.timeoutInterval = 8
                request.httpMethod = method
                request.setValue(
                    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
                    forHTTPHeaderField: "User-Agent"
                )
                if method == "GET" { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
                let started = Date()
                do {
                    let (data, response) = try await URLSession.shared.data(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if code < 500 {
                        // 有密钥时 /source/check 返回 {"ok":true}；200 但不是 ok 说明密钥无效。
                        if !key.isEmpty, code == 200,
                           let body = String(data: data, encoding: .utf8),
                           body.contains("\"ok\":false") || body.contains("\"ok\": false") {
                            return (nil, "密钥无效")
                        }
                        return (Int(Date().timeIntervalSince(started) * 1000), nil)
                    }
                    reasons.append("HTTP \(code)")
                } catch {
                    reasons.append(shortError(error))
                }
            }
        }
        return (nil, reasons.first ?? "不可用")
    }

    static func shortError(_ error: Error) -> String {
        let ns = error as NSError
        switch ns.code {
        case NSURLErrorTimedOut: return "超时"
        case NSURLErrorCannotConnectToHost: return "端口不通"
        case NSURLErrorCannotFindHost: return "域名解析失败"
        case NSURLErrorNotConnectedToInternet: return "没联网"
        case NSURLErrorSecureConnectionFailed: return "TLS 失败"
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: return "ATS 拦截"
        default: return "错误 \(ns.code)"
        }
    }
}
