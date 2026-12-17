import Foundation

/// 孤岛 emoji 配置：pattern 的第 1 个捕获组为编号；image 优先于 map。
/// `CayEmojiSpec.image` 里用 `{{id}}` 作为编号占位。
enum CayEmojiText {
    static func convert(_ text: String, spec: CayEmojiSpec?) -> String {
        guard let spec, let regex = try? NSRegularExpression(pattern: spec.pattern) else {
            return text
        }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 1 else { continue }
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let code = ns.substring(with: match.range(at: 1))
            if !spec.image.isEmpty {
                // 图片表情：文本里留占位，UI 层可用 imageURL 渲染；没有图片层时给可读占位。
                result += "[表情\(code)]"
            } else if let mapped = spec.map[code], !mapped.isEmpty {
                result += mapped
            } else {
                result += "[表情\(code)]"
            }
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    static func imageURL(forCode code: String, spec: CayEmojiSpec?) -> URL? {
        guard let spec, !spec.image.isEmpty else { return nil }
        let text = spec.image
            .replacingOccurrences(of: "{{id}}", with: code)
            .replacingOccurrences(of: "{{n}}", with: code)
        return URL(string: text)
    }
}
