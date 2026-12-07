import Foundation

/// 本地书源段评面板页（起点系）HTML 解析。
///
/// 面板页首屏 HTML 里内嵌 `window.__QD_BOOT__` JSON（后端 `reader3.js` 的
/// HTML 兜底用的就是同一份数据），其中 `page.Data.DataList` 是本段评论首屏
/// 列表，`counts.all` / `page.total` 是本段评论总数。字段形态与后端
/// `mapComment` 保持一致（大写 PascalCase 为主，兼顾小写）。
///
/// 只解析最有把握的起点系结构；结构对不上、取不到、JSON 损坏、解析出
/// 0 条有效评论时一律返回 nil，调用方退回 WebView 面板，不编造评论。
/// 非起点系源站（面板页没有 `__QD_BOOT__`）同样返回 nil、走空态。
enum LocalDpPanelParser {

    struct ParsedPanel {
        /// 首屏原始顺序的全部评论（未做 tab/sort 过滤，未分页）。
        let comments: [DpComment]
        let total: Int
        let counts: DpCounts
    }

    static func parse(html: String) -> ParsedPanel? {
        guard let boot = extractBootJSON(from: html),
              let root = try? JSONSerialization.jsonObject(with: boot) as? [String: Any] else {
            return nil
        }
        let page = root["page"] as? [String: Any]
        let data = page?["Data"] as? [String: Any]
        var raw: [[String: Any]] = []
        if let list = data?["DataList"] as? [[String: Any]] {
            raw = list
        } else if let list = page?["data"] as? [[String: Any]] {
            raw = list
        } else if let list = page?["DataList"] as? [[String: Any]] {
            raw = list
        } else if let list = root["DataList"] as? [[String: Any]] {
            raw = list
        }
        let comments = raw.map(mapComment).filter { !$0.content.isEmpty }
        guard !comments.isEmpty else { return nil }
        let countsDict = root["counts"] as? [String: Any]
        // 总数口径与后端一致：counts.all → page.total → Data.TotalCount → 首屏条数。
        let total = intValue(countsDict, keys: ["all", "All"])
            ?? intValue(page, keys: ["total", "TotalCount"])
            ?? intValue(data, keys: ["TotalCount", "total"])
            ?? raw.count
        let counts = DpCounts(
            all: total,
            img: intValue(countsDict, keys: ["img", "Img"]) ?? 0,
            audio: intValue(countsDict, keys: ["audio", "Audio"]) ?? 0
        )
        return ParsedPanel(comments: comments, total: max(total, comments.count), counts: counts)
    }

    // MARK: - __QD_BOOT__ 提取

    /// 从 HTML 里抠出 `window.__QD_BOOT__={...}` 的 JSON 对象。
    /// 不用 `;window.` 截断（评论正文里也可能出现该字串），改用花括号配对扫描，
    /// 字符串内的括号不计入（转义引号已处理）。
    private static func extractBootJSON(from html: String) -> Data? {
        guard let markerRange = html.range(of: "window.__QD_BOOT__=") else { return nil }
        var index = markerRange.upperBound
        while index < html.endIndex && html[index].isWhitespace {
            index = html.index(after: index)
        }
        guard index < html.endIndex, html[index] == "{" else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var cursor = index
        while cursor < html.endIndex {
            let ch = html[cursor]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else if ch == "\"" {
                inString = true
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    return String(html[index...cursor]).data(using: .utf8)
                }
            }
            cursor = html.index(after: cursor)
        }
        return nil
    }

    // MARK: - 评论映射（与后端 reader3.js mapComment 同字段）

    private static func mapComment(_ item: [String: Any]) -> DpComment {
        let content = stripImageTags(stringValue(item, keys: ["Content", "content"]) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawId = stringValue(item, keys: ["Id", "id"]) ?? ""
        return DpComment(
            id: rawId.isEmpty ? UUID().uuidString : rawId,
            user: stringValue(item, keys: ["UserName", "userName"]) ?? "书友",
            avatar: urlValue(item, keys: ["UserHeadIcon", "HeadIcon", "Avatar", "UserAvatar"]),
            content: content,
            quote: stringValue(item, keys: ["RefferContent", "quote"]) ?? "",
            agree: intValue(item, keys: ["AgreeAmount", "agree"]) ?? 0,
            disagree: intValue(item, keys: ["OpposeAmount", "disagree"]) ?? 0,
            ip: stringValue(item, keys: ["IpLocation", "ip"]) ?? "",
            time: timeValue(item, keys: ["CreateTime", "createTime"]) ?? 0,
            images: imageURLs(from: item),
            audio: urlValue(item, keys: ["AudioUrl", "VoiceUrl", "SoundUrl", "MediaUrl", "Audio", "Voice"]),
            audioTime: intValue(item, keys: ["AudioTime", "AudioDuration", "VoiceTime", "SoundTime"]) ?? 0,
            floor: intValue(item, keys: ["Floor", "floor"]) ?? 0,
            replyCount: intValue(item, keys: ["ReviewCount", "replyCount"]) ?? 0,
            titles: titles(from: item)
        )
    }

    private static func titles(from item: [String: Any]) -> [String] {
        guard let list = item["TitleInfoList"] as? [[String: Any]] else { return [] }
        return list
            .compactMap { stringValue($0, keys: ["TitleName", "titleName"]) }
            .filter { !$0.isEmpty }
            .prefix(3)
            .map { $0 }
    }

    /// 与后端 commentImages 同口径：多个图片字段 + Content 里的 <img>，去重，最多 6 张。
    private static func imageURLs(from item: [String: Any]) -> [String] {
        var out: [String] = []
        let keys = ["Images", "ImageList", "PicList", "PicUrls", "ImageUrls",
                    "Pictures", "Attachments", "PicUrl", "ImageUrl", "PictureUrl", "Content"]
        for key in keys {
            guard let value = item[key] else { continue }
            collectImageURLs(value, into: &out)
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }.prefix(6).map { $0 }
    }

    private static func collectImageURLs(_ value: Any, into out: inout [String]) {
        if let list = value as? [Any] {
            for element in list { collectImageURLs(element, into: &out) }
            return
        }
        if let dict = value as? [String: Any] {
            let url = urlValue(dict, keys: ["Url", "url", "Src", "src"])
            if !url.isEmpty { out.append(url) }
            return
        }
        guard let text = value as? String, !text.isEmpty else { return }
        // Content 可能是带 <img> 的 HTML，也可能本身就是一条 URL。
        let pattern = #"<img[^>]+src=["']([^"']+)["']"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let src = ns.substring(with: match.range(at: 1))
                if !src.isEmpty { out.append(src) }
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("//") {
            out.append(normalizeURL(trimmed))
        }
    }

    private static func stripImageTags(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"<img[^>]*>"#, options: [.caseInsensitive]) else {
            return text
        }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }

    // MARK: - 宽容取值（与 Models.flexInt/flexString/flexTime 同语义）

    private static func stringValue(_ dict: [String: Any]?, keys: [String]) -> String? {
        guard let dict else { return nil }
        for key in keys {
            guard let value = dict[key] else { continue }
            if let text = value as? String, !text.isEmpty { return text }
            if let number = value as? Int { return String(number) }
            if let number = value as? Double { return String(number) }
        }
        return nil
    }

    private static func intValue(_ dict: [String: Any]?, keys: [String]) -> Int? {
        guard let dict else { return nil }
        for key in keys {
            guard let value = dict[key] else { continue }
            if let number = value as? Int { return number }
            if let number = value as? Double { return Int(number) }
            if let text = value as? String {
                if let number = Int(text) { return number }
                if let number = Double(text) { return Int(number) }
            }
        }
        return nil
    }

    /// 时间戳：数字直接取（毫秒/秒由展示层自适应，与 flexTime 一致）；
    /// 字符串支持 /Date(毫秒)/、ISO 8601、yyyy-MM-dd HH:mm:ss / yyyy-MM-dd，统一转毫秒。
    private static func timeValue(_ dict: [String: Any]?, keys: [String]) -> Int? {
        guard let dict else { return nil }
        for key in keys {
            guard let value = dict[key] else { continue }
            if let number = intValue(dict, keys: [key]) { return number }
            guard let text = value as? String else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("/Date("),
               let start = trimmed.firstIndex(of: "("),
               let end = trimmed.firstIndex(of: ")") {
                let digits = trimmed[trimmed.index(after: start)..<end]
                    .filter { $0.isNumber || $0 == "-" }
                if let number = Int(digits) { return number }
            }
            if let date = ISO8601DateFormatter().date(from: trimmed) {
                return Int(date.timeIntervalSince1970 * 1000)
            }
            for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = format
                if let date = formatter.date(from: trimmed) {
                    return Int(date.timeIntervalSince1970 * 1000)
                }
            }
        }
        return nil
    }

    /// 取 URL：字符串本身，或 {Url/url/Src/src} 对象。只接受绝对地址
    /// （// 开头补 https:），相对地址返回空，不猜。
    private static func urlValue(_ dict: [String: Any]?, keys: [String]) -> String {
        guard let dict else { return "" }
        for key in keys {
            guard let value = dict[key] else { continue }
            if let text = value as? String {
                let url = normalizeURL(text.trimmingCharacters(in: .whitespacesAndNewlines))
                if !url.isEmpty { return url }
            } else if let nested = value as? [String: Any] {
                let url = urlValue(nested, keys: ["Url", "url", "Src", "src"])
                if !url.isEmpty { return url }
            }
        }
        return ""
    }

    private static func normalizeURL(_ text: String) -> String {
        if text.hasPrefix("//") { return "https:" + text }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return text }
        return ""
    }
}
