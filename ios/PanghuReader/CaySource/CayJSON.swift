import Foundation

/// Cay Source v1 的动态 JSON 值。
///
/// 书源是用户导入的 `.cay` 文件（普通 JSON），字段可缺省、可为字符串或对象
/// （例如 Operation.request 既可是 URL 字符串也可是 RequestSpec 对象，
/// Rule 既可是字符串也可是 {rule, replace, join, prefix, suffix, js} 对象）。
/// 手写解码比 Codable 更耐脏数据，不会因一个字段类型不符整源失败。
enum CayJSON: Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([CayJSON])
    case object([String: CayJSON])

    static let nullValue = CayJSON.null

    // MARK: 解析 / 序列化

    /// 用 JSONDecoder 解码，能准确区分 Bool / 数字 / 字符串（JSONSerialization 会把
    /// true/false 也塞成 NSNumber，跨平台判定不可靠）。
    static func parse(_ data: Data) throws -> CayJSON {
        try JSONDecoder().decode(CayJSON.self, from: data)
    }

    static func parse(_ text: String) throws -> CayJSON {
        guard let data = text.data(using: .utf8) else {
            throw CaySourceError.invalidJSON("不是合法 UTF-8")
        }
        return try parse(data)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .number(Double(value))
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([CayJSON].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: CayJSON].self) {
            self = .object(value)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            if value.rounded() == value, abs(value) < 9_007_199_254_740_992 {
                try container.encode(Int(value))
            } else {
                try container.encode(value)
            }
        case .string(let value): try container.encode(value)
        case .array(let items): try container.encode(items)
        case .object(let map): try container.encode(map)
        }
    }

    func serialized() -> String {
        switch self {
        case .null: return "null"
        case .bool(let value): return value ? "true" : "false"
        case .number(let value):
            if value.rounded() == value, abs(value) < 9_007_199_254_740_992 {
                return String(Int(value))
            }
            return String(value)
        case .string(let value): return Self.escape(value)
        case .array(let items): return "[" + items.map { $0.serialized() }.joined(separator: ",") + "]"
        case .object(let map):
            let parts = map.keys.sorted().map { Self.escape($0) + ":" + (map[$0] ?? .null).serialized() }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    static func escape(_ text: String) -> String {
        var out = "\""
        for ch in text.unicodeScalars {
            if ch == "\\" { out += "\\\\" }
            else if ch == "\"" { out += "\\\"" }
            else if ch == "\n" { out += "\\n" }
            else if ch == "\r" { out += "\\r" }
            else if ch == "\t" { out += "\\t" }
            else if ch.value < 32 { out += String(format: "\\u%04x", ch.value) }
            else { out.unicodeScalars.append(ch) }
        }
        out += "\""
        return out
    }

    // MARK: 取值

    var isNull: Bool { if case .null = self { return true }; return false }

    var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .number(let value):
            if value.rounded() == value, abs(value) < 9_007_199_254_740_992 {
                return String(Int(value))
            }
            return String(value)
        case .bool(let value): return value ? "true" : "false"
        case .null: return nil
        case .array, .object: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .number(let value): return Int(value.rounded(.towardZero))
        case .bool(let value): return value ? 1 : 0
        case .string(let value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let integer = Int(trimmed) { return integer }
            if let double = Double(trimmed) { return Int(double) }
            return nil
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .number(let value): return value
        case .string(let value): return Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .number(let value): return value != 0
        case .string(let value):
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no", "": return false
            default: return nil
            }
        default: return nil
        }
    }

    var arrayValue: [CayJSON]? {
        if case .array(let items) = self { return items }
        return nil
    }

    var objectValue: [String: CayJSON]? {
        if case .object(let map) = self { return map }
        return nil
    }

    /// 返回替换某个键后的新对象（CayJSON 是值类型，下标是只读的）。
    func setting(_ key: String, _ value: CayJSON) -> CayJSON {
        if case .object(var map) = self {
            map[key] = value
            return .object(map)
        }
        return .object([key: value])
    }

    subscript(key: String) -> CayJSON? {
        guard case .object(let map) = self else { return nil }
        return map[key]
    }

    subscript(index: Int) -> CayJSON? {
        guard case .array(let items) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }

    /// 把值转成可放进 ctx JSON 的基础类型。
    var bridge: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value):
            if value.rounded() == value, abs(value) < 9_007_199_254_740_992 { return Int(value) }
            return value
        case .string(let value): return value
        case .array(let items): return items.map { $0.bridge }
        case .object(let map):
            var result: [String: Any] = [:]
            for (key, item) in map { result[key] = item.bridge }
            return result
        }
    }
}

enum CaySourceError: LocalizedError {
    case invalidJSON(String)
    case notCaySource(String)
    case missingField(String)
    case request(String)
    case http(Int, String)
    case server(String)
    case script(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let detail): return "书源不是合法 JSON：\(detail)"
        case .notCaySource(let detail): return "不是 Cay Source v1：\(detail)"
        case .missingField(let name): return "书源缺少必填字段：\(name)"
        case .request(let detail): return "请求构造失败：\(detail)"
        case .http(let status, let detail):
            return detail.isEmpty ? "HTTP \(status)" : "HTTP \(status)：\(detail)"
        case .server(let detail): return "接口返回错误：\(detail)"
        case .script(let detail): return "脚本错误：\(detail)"
        case .timeout: return "请求或脚本超时"
        }
    }
}
