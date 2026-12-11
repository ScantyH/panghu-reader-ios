import Foundation
import CoreFoundation

/// 阅读 3 书源 `searchUrl` 的 `,{...}` 选项（charset / method / body / headers）
/// 解析，以及按声明字符集做请求编码 / 响应解码。
enum SourceHTTP {
    struct Options {
        var url: String = ""
        var charset: String = ""
        var method: String = "GET"
        var body: String = ""
        var headers: [String: String] = [:]
        /// 书源声明的请求层短缓存秒数（孤岛 cache 0–300，0 关）；
        /// nil = 未声明，走默认 30 秒（仅无 body 的 GET）。
        var cacheTTL: TimeInterval? = nil
    }

    static func split(_ raw: String) -> Options {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = text.range(of: ",\\s*\\{", options: .regularExpression) else {
            return Options(url: text)
        }
        var options = Options(url: String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces))
        var candidate = String(text[range.lowerBound...]).trimmingCharacters(in: .whitespaces)
        if candidate.hasPrefix(",") { candidate.removeFirst() }
        guard let data = candidate.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return options
        }
        options.charset = (dict["charset"] as? String) ?? ""
        if let cache = dict["cache"] as? NSNumber {
            options.cacheTTL = SourceHTTPCache.normalizedTTL(cache.doubleValue)
        } else if let cache = dict["cache"] as? String, let value = Double(cache) {
            options.cacheTTL = SourceHTTPCache.normalizedTTL(value)
        }
        options.method = ((dict["method"] as? String) ?? "GET").uppercased()
        if let body = dict["body"] as? String { options.body = body }
        if let headers = dict["headers"] as? [String: Any] {
            options.headers = headers.reduce(into: [:]) { result, pair in
                result[pair.key] = String(describing: pair.value)
            }
        }
        return options
    }

    static var gbEncoding: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
    }

    static var big5Encoding: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)
        ))
    }

    static func isGB(_ charset: String) -> Bool {
        let label = charset.lowercased()
        return label.contains("gb2312") || label.contains("gbk") || label.contains("gb18030")
            || label.contains("gb-2312") || label == "gb"
    }

    static func encoding(for charset: String) -> String.Encoding? {
        let label = charset.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        if isGB(label) { return gbEncoding }
        if label.contains("big5") { return big5Encoding }
        if label.contains("utf-16") || label.contains("utf16") { return .utf16 }
        if label.contains("utf-8") || label.contains("utf8") { return .utf8 }
        if label.contains("iso-8859-1") || label.contains("latin1") { return .isoLatin1 }
        return nil
    }

    /// `{{key}}` 按书源声明的字符集做百分号编码（GB2312/GBK 站点必须走 GB18030）。
    static func percentEncode(_ value: String, charset: String) -> String {
        guard isGB(charset), let data = value.data(using: gbEncoding) else {
            return value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
        }
        var out = ""
        for byte in data {
            let isPlain = (0x30...0x39).contains(byte)
                || (0x41...0x5a).contains(byte)
                || (0x61...0x7a).contains(byte)
                || byte == 0x2d || byte == 0x2e || byte == 0x5f || byte == 0x7e
            if isPlain {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    static func encodeBody(_ body: String, charset: String) -> Data {
        if isGB(charset), let data = body.data(using: gbEncoding) { return data }
        return Data(body.utf8)
    }

    /// 响应解码：先按声明字符集，再按 HTTP / meta 里的 charset，
    /// 最后用“坏字节很少就按 UTF-8 lossy”兜底，避免整页 UTF-8 被当成 GBK 解成乱码。
    static func decode(_ data: Data, charset: String, contentType: String? = nil, html: Bool = true) -> String? {
        if !data.isEmpty {
            var declared = charset
            if declared.isEmpty, let contentType, let found = SourceHTTP.charset(from: contentType) {
                declared = found
            }
            if let encoding = encoding(for: declared), let text = String(data: data, encoding: encoding) {
                return text
            }
            if let text = String(data: data, encoding: .utf8), !text.contains("\u{FFFD}") {
                return text
            }
            let lossy = String(decoding: data, as: UTF8.self)
            let scalars = lossy.unicodeScalars.count
            let replacements = lossy.unicodeScalars.filter { $0.value == 0xFFFD }.count
            if scalars > 0, Double(replacements) / Double(scalars) < 0.01 {
                return lossy
            }
            if html, let head = headText(data), let found = metaCharset(head),
               let encoding = encoding(for: found), let text = String(data: data, encoding: encoding) {
                return text
            }
            if let text = String(data: data, encoding: gbEncoding) { return text }
            if let text = String(data: data, encoding: big5Encoding) { return text }
            return lossy
        }
        return nil
    }

    static func charset(from contentType: String) -> String? {
        let label = contentType.lowercased()
        guard let range = label.range(of: "charset=") else { return nil }
        var value = String(label[range.upperBound...])
        if let semicolon = value.firstIndex(of: ";") { value = String(value[..<semicolon]) }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }

    static func metaCharset(_ head: String) -> String? {
        let patterns = [
            "charset\\s*=\\s*[\"']?\\s*([A-Za-z0-9_\\-]+)",
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: head, range: NSRange(location: 0, length: (head as NSString).length)),
               match.numberOfRanges > 1 {
                return (head as NSString).substring(with: match.range(at: 1))
            }
        }
        return nil
    }

    private static func headText(_ data: Data) -> String? {
        let head = Data(data.prefix(4096))
        return String(data: head, encoding: .isoLatin1)
    }

    /// 带统一超时与状态码校验的本地书源请求：调用方已显式设置
    /// `timeoutInterval` 的保留原值（各书源 8–40 秒不等），未设置的统一
    /// 用 30 秒；非 2xx 一律抛错——调用方不需要读错误页正文。
    /// 注意：需要把状态码/正文原样交给上层（如 RuleSourceRuntime 的 JS 桥、
    /// LocalSourceLineProbe 的分段探活）的地方不要用它，继续直调 URLSession。
    /// cacheTTL：nil = 默认（无 body 的 GET 30 秒）；显式 0 关、最大 300。
    /// 短缓存只管发不发网络，永不判展示过期（见 SourceHTTPCache 铁律）；
    /// POST/带 body 永远直发。脚本驱动的请求（ajax/http.Get）应显式传 0，
    /// 避免轮询类脚本读到 30 秒前的旧响应。
    static func fetch(
        _ request: URLRequest,
        cacheTTL: TimeInterval? = nil,
        charset: String = ""
    ) async throws -> (Data, HTTPURLResponse) {
        var request = request
        if request.timeoutInterval == 60 {
            request.timeoutInterval = 30
        }
        let (data, http) = try await SourceHTTPCache.shared.fetch(
            request, ttl: cacheTTL, charset: charset
        ) { req in
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw SourceHTTPError.notHTTPResponse
            }
            return (data, http)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SourceHTTPError.httpStatus(http.statusCode)
        }
        return (data, http)
    }
}

enum SourceHTTPError: LocalizedError {
    case notHTTPResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .notHTTPResponse:
            return "服务器没有返回有效的 HTTP 响应"
        case .httpStatus(let code):
            return "HTTP \(code)"
        }
    }
}
