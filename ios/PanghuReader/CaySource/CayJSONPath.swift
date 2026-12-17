import Foundation

/// JSONPath 子集（§14.4）：`$`、`.key`、`['key']`、`[n]`、`[-n]`、`[*]`、`.*`、
/// `..key`、`[a,b]`、`[start:end]`。**没有**过滤谓词或通用脚本表达式。
enum CayJSONPath {

    static func evaluate(_ path: String, in root: CayJSON) -> [CayJSON] {
        var current: [CayJSON] = [root]
        let chars = Array(path)
        var index = 0
        if index < chars.count, chars[index] == "$" { index += 1 }
        while index < chars.count {
            let ch = chars[index]
            if ch == "." {
                if index + 1 < chars.count, chars[index + 1] == "." {
                    // 递归下降 ..key
                    index += 2
                    let (key, next) = readKey(chars, index)
                    index = next
                    if key.isEmpty { continue }
                    var found: [CayJSON] = []
                    for node in current { descend(node, key: key, into: &found) }
                    current = found
                    continue
                }
                if index + 1 < chars.count, chars[index + 1] == "*" {
                    index += 2
                    current = current.flatMap { expandWildcard($0) }
                    continue
                }
                index += 1
                let (key, next) = readKey(chars, index)
                index = next
                guard !key.isEmpty else { continue }
                current = current.compactMap { $0[key] }
            } else if ch == "[" {
                guard let close = findClosing(chars, from: index) else { break }
                let inner = String(chars[(index + 1)..<close]).trimmingCharacters(in: .whitespaces)
                index = close + 1
                if inner == "*" {
                    current = current.flatMap { expandWildcard($0) }
                } else if inner.hasPrefix("'") || inner.hasPrefix("\"") {
                    let keys = inner.split(separator: ",").map {
                        String($0).trimmingCharacters(in: CharacterSet(charactersIn: " '\"")).trimmingCharacters(in: .whitespaces)
                    }
                    var next: [CayJSON] = []
                    for node in current {
                        for key in keys { if let value = node[key] { next.append(value) } }
                    }
                    current = next
                } else if inner.contains(":") {
                    current = current.flatMap { slice($0, inner) }
                } else {
                    var next: [CayJSON] = []
                    for node in current {
                        guard let items = node.arrayValue else { continue }
                        let pieces = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                        for piece in pieces {
                            guard let number = Int(piece) else { continue }
                            let resolved = number < 0 ? items.count + number : number
                            if items.indices.contains(resolved) { next.append(items[resolved]) }
                        }
                    }
                    current = next
                }
            } else {
                // 裸 key（`.a` 省略点的情况）
                let (key, next) = readKey(chars, index)
                if next == index { index += 1; continue }
                index = next
                current = current.compactMap { $0[key] }
            }
        }
        return current
    }

    /// 供模板 `{{book.id}}` 之类的点路径使用：返回第一个匹配值。
    static func lookup(_ path: String, in root: CayJSON) -> CayJSON {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .null }
        if trimmed.hasPrefix("$") || trimmed.contains("[") || trimmed.contains("..") {
            return evaluate(trimmed, in: root).first ?? .null
        }
        var current: CayJSON = root
        for part in trimmed.split(separator: ".") {
            if let number = Int(part), let items = current.arrayValue {
                let resolved = number < 0 ? items.count + number : number
                guard items.indices.contains(resolved) else { return .null }
                current = items[resolved]
            } else if let next = current[String(part)] {
                current = next
            } else {
                return .null
            }
        }
        return current
    }

    private static func expandWildcard(_ node: CayJSON) -> [CayJSON] {
        if let items = node.arrayValue { return items }
        if let map = node.objectValue { return map.keys.sorted().compactMap { map[$0] } }
        return []
    }

    private static func descend(_ node: CayJSON, key: String, into found: inout [CayJSON]) {
        if let value = node[key] { found.append(value) }
        if let items = node.arrayValue { for item in items { descend(item, key: key, into: &found) } }
        if let map = node.objectValue {
            for (k, item) in map where k != key { descend(item, key: key, into: &found) }
        }
    }

    private static func slice(_ node: CayJSON, _ inner: String) -> [CayJSON] {
        guard let items = node.arrayValue else { return [] }
        let parts = inner.split(separator: ":", omittingEmptySubsequences: false).map {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        let start = resolveIndex(parts.first ?? nil, count: items.count, fallback: 0)
        let end = resolveIndex(parts.count > 1 ? parts[1] : nil, count: items.count, fallback: items.count)
        guard start < end, start >= 0 else { return [] }
        return Array(items[start..<min(end, items.count)])
    }

    private static func resolveIndex(_ value: Int?, count: Int, fallback: Int) -> Int {
        guard let value else { return fallback }
        return value < 0 ? max(0, count + value) : min(value, count)
    }

    private static func readKey(_ chars: [Character], _ index: Int) -> (String, Int) {
        var key = ""
        var i = index
        while i < chars.count {
            let ch = chars[i]
            if ch == "." || ch == "[" { break }
            key.append(ch)
            i += 1
        }
        return (key, i)
    }

    private static func findClosing(_ chars: [Character], from index: Int) -> Int? {
        var i = index + 1
        var quote: Character? = nil
        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch == "]" {
                return i
            }
            i += 1
        }
        return nil
    }
}
