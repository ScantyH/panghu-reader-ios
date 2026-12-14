import Foundation

/// 本地书源段评面板 HTML 解析。
///
/// 起点系书源的面板页内嵌 `window.__QD_BOOT__ = {...}` JSON，首屏评论在
/// `page.Data.DataList`。本地模式没有后端 reader3 可用，只能从这份首屏
/// 数据里还原原生评论：保留纯图片/纯音频/空正文评论、相对 URL、counts、
/// 内嵌楼中楼与稳定 ID；异常数字/日期全部钳制，不 trap。
/// 解析在调用方放到后台任务执行；正则与 formatter 在此复用。
enum LocalDpPanelParser {
    struct ParsedPanel {
        let comments: [DpComment]
        let total: Int
        let counts: DpCounts
        /// true 表示刷新失败后返回的是过期 raw 缓存，Top-3 不能算精确完整。
        var isStaleCache: Bool = false
    }

    private static let maxHTMLBytes = 20 * 1024 * 1024
    private static let maxComments = 1000

    private static let bootRegex = try? NSRegularExpression(
        pattern: #"(?:window\s*\.\s*)?__QD_BOOT__\s*="#
    )
    private static let imgRegex = try? NSRegularExpression(
        pattern: #"<img[^>]+src\s*=\s*["']([^"']+)["'][^>]*>"#,
        options: [.caseInsensitive]
    )
    private static let tagRegex = try? NSRegularExpression(pattern: "<[^>]+>")
    private static let whitespaceRegex = try? NSRegularExpression(pattern: #"\s+"#)

    private static let formatterLock = NSLock()
    private static let dateFormatters: [DateFormatter] = [
        "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy/MM/dd HH:mm:ss",
        "yyyy-MM-dd", "MM-dd HH:mm",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }
    private static let isoFormatter = ISO8601DateFormatter()

    /// 从面板 HTML 里提取首屏评论。识别到 QD 结构但确实 0 条时返回空面板
    /// （与“解析不出/只有网页”区分）；结构不识别返回 nil。
    static func parse(html: String, baseURL: URL? = nil) -> ParsedPanel? {
        guard html.utf8.count <= maxHTMLBytes,
              let boot = extractBootJSON(from: html) else { return nil }
        let page = dict(boot["page"]) ?? dict(boot["Page"]) ?? boot
        let data = dict(page["Data"]) ?? dict(page["data"]) ?? page
        let rawList = array(data["DataList"]) ?? array(data["dataList"])
            ?? array(data["List"]) ?? array(data["list"])
            ?? array(page["DataList"]) ?? array(boot["DataList"])
        let countsDict = dict(data["Counts"]) ?? dict(data["counts"])
            ?? dict(page["Counts"]) ?? dict(boot["Counts"]) ?? dict(boot["counts"])
        let total = firstPositiveInt([
            data["Total"], data["total"], data["Count"], data["count"],
            page["Total"], page["total"], boot["Total"], boot["total"],
            countsDict?["All"], countsDict?["all"], countsDict?["Total"],
        ])
        guard let rawList else {
            // 结构已识别且总数为 0：真空面板；否则视为解析失败走网页兜底。
            if total == 0, dict(page["Data"]) != nil || dict(boot["page"]) != nil {
                return ParsedPanel(comments: [], total: 0, counts: .zero)
            }
            return nil
        }
        var comments: [DpComment] = []
        comments.reserveCapacity(min(rawList.count, maxComments))
        for raw in rawList.prefix(maxComments) {
            guard let item = dict(raw), let comment = mapComment(item, baseURL: baseURL) else { continue }
            comments.append(comment)
        }
        let normalized = DpComment.normalized(comments)
        if normalized.isEmpty, total > 0 { return nil }
        let imageCount = normalized.filter { !$0.images.isEmpty }.count
        let audioCount = normalized.filter { !$0.audio.isEmpty }.count
        let counts = DpCounts(
            all: max(total, normalized.count, intValue(countsDict?["All"] ?? countsDict?["all"])),
            img: max(intValue(countsDict?["Img"] ?? countsDict?["img"] ?? countsDict?["Image"]), imageCount),
            audio: max(intValue(countsDict?["Audio"] ?? countsDict?["audio"]), audioCount)
        ).normalized
        return ParsedPanel(
            comments: normalized,
            total: max(total, normalized.count),
            counts: counts
        )
    }

    /// 优化1：解析 qget 直拉 /qddp/api?sort=1 的 JSON 响应。
    /// 与面板首屏 HTML 不同，sort=1 由服务端对全段评论按热度排序，
    /// 首条即该段全段最热（本章说 Top-3 精确化取数）。
    /// 结构不识别返回 nil（调用方记单段失败留空，不冒充真空）；
    /// 结构识别但 0 条返回空面板，由调用方按 marker 条数判定。
    static func parseAPI(jsonText: String, baseURL: URL? = nil) -> ParsedPanel? {
        guard jsonText.utf8.count <= maxHTMLBytes,
              let data = jsonText.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        let dataDict = dict(payload["Data"]) ?? dict(payload["data"]) ?? payload
        guard let rawList = array(dataDict["DataList"]) ?? array(dataDict["dataList"])
            ?? array(dataDict["List"]) ?? array(dataDict["list"])
            ?? array(dataDict["data"]) else { return nil }
        var comments: [DpComment] = []
        for raw in rawList.prefix(maxComments) {
            guard let item = dict(raw),
                  let comment = mapComment(item, baseURL: baseURL) else { continue }
            comments.append(comment)
        }
        let normalized = DpComment.normalized(comments)
        let countsDict = dict(dataDict["Counts"]) ?? dict(dataDict["counts"])
            ?? dict(payload["Counts"]) ?? dict(payload["counts"])
        let total = firstPositiveInt([
            dataDict["TotalCount"], dataDict["Total"], dataDict["total"],
            countsDict?["all"], countsDict?["All"],
        ])
        if normalized.isEmpty, total > 0 { return nil }
        let counts = DpCounts(
            all: max(total, normalized.count,
                     intValue(countsDict?["all"] ?? countsDict?["All"])),
            img: intValue(countsDict?["img"] ?? countsDict?["Img"]),
            audio: intValue(countsDict?["audio"] ?? countsDict?["Audio"])
        ).normalized
        return ParsedPanel(
            comments: normalized,
            total: max(total, normalized.count),
            counts: counts
        )
    }

    // MARK: - __QD_BOOT__ 提取

    /// 定位 `__QD_BOOT__ =` 后的 JSON 对象，用括号配平（跳过字符串内括号）截取。
    private static func extractBootJSON(from html: String) -> [String: Any]? {
        guard let regex = bootRegex,
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let matchRange = Range(match.range, in: html) else { return nil }
        var index = matchRange.upperBound
        while index < html.endIndex, html[index].isWhitespace { index = html.index(after: index) }
        guard index < html.endIndex, html[index] == "{" else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var cursor = index
        while cursor < html.endIndex {
            let char = html[cursor]
            if inString {
                if escaped { escaped = false }
                else if char == "\\" { escaped = true }
                else if char == "\"" { inString = false }
            } else if char == "\"" {
                inString = true
            } else if char == "{" {
                depth += 1
            } else if char == "}" {
                depth -= 1
                if depth == 0 {
                    let json = String(html[index...cursor])
                    guard let data = json.data(using: .utf8),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { return nil }
                    return object
                }
            }
            cursor = html.index(after: cursor)
        }
        return nil
    }

    // MARK: - 字段映射

    private static func mapComment(_ item: [String: Any], baseURL: URL?) -> DpComment? {
        let rawContent = stringValue(item["Content"] ?? item["content"] ?? item["Text"] ?? item["text"])
        var images = extractImages(from: rawContent, baseURL: baseURL)
        for key in ["Images", "images", "ImageList", "imageList", "Pics", "pics"] {
            for raw in array(item[key]) ?? [] {
                let value: String
                if let dict = dict(raw) {
                    value = stringValue(dict["Url"] ?? dict["url"] ?? dict["Src"] ?? dict["src"])
                } else {
                    value = stringValue(raw)
                }
                if let resolved = resolveMediaURL(value, baseURL: baseURL), !images.contains(resolved) {
                    images.append(resolved)
                }
            }
        }
        for key in ["Image", "image", "Img", "img", "Pic", "pic"] {
            if let resolved = resolveMediaURL(stringValue(item[key]), baseURL: baseURL),
               !images.contains(resolved) {
                images.append(resolved)
            }
        }
        let content = stripHTML(rawContent)
        let audio = resolveMediaURL(
            stringValue(item["Audio"] ?? item["audio"] ?? item["AudioUrl"] ?? item["audioUrl"]),
            baseURL: baseURL
        ) ?? ""
        let user = firstNonEmpty([
            stringValue(item["UserName"] ?? item["userName"] ?? item["NickName"] ?? item["nickname"]),
            stringValue(dict(item["User"] ?? item["user"])?["Name"]),
            stringValue(dict(item["User"] ?? item["user"])?["name"]),
            stringValue(dict(item["User"] ?? item["user"])?["NickName"]),
        ]) ?? "书友"
        let avatarRaw = firstNonEmpty([
            stringValue(item["UserHeadIcon"] ?? item["HeadIcon"] ?? item["Avatar"]
                ?? item["avatar"] ?? item["UserAvatar"] ?? item["HeadImg"]),
            stringValue(dict(item["User"] ?? item["user"])?["Avatar"]),
            stringValue(dict(item["User"] ?? item["user"])?["avatar"]),
        ]) ?? ""
        let time = timeValue(item["Time"] ?? item["time"] ?? item["CreateTime"] ?? item["createTime"]
            ?? item["Date"] ?? item["date"] ?? item["PublishTime"])
        let floor = max(0, intValue(item["Floor"] ?? item["floor"] ?? item["FloorNum"]))
        let replies = mapReplies(item, baseURL: baseURL)
        // 1.9.131：后端 mapComment（reader3.js:691）对同一份 __QD_BOOT__
        // DataList 用 ReviewCount 记回复数，iOS 之前没读这个键，数量一直是 0。
        // Replies 是数组时当内嵌楼中楼（见 mapReplies），是数字时当数量。
        let replyCount = max(
            intValue(item["ReviewCount"] ?? item["reviewCount"] ?? item["ReplyCount"]
                ?? item["replyCount"] ?? item["Replies"] ?? item["ChildCount"]),
            replies.count
        )
        let rawID = stringValue(item["Id"] ?? item["id"] ?? item["ReviewId"] ?? item["reviewId"]
            ?? item["CommentId"] ?? item["commentId"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let id = rawID.isEmpty
            ? DpComment.stableID(user: user, content: content, time: time, floor: floor,
                                 images: images, audio: audio)
            : rawID
        return DpComment(
            id: id,
            user: user,
            avatar: resolveMediaURL(avatarRaw, baseURL: baseURL) ?? "",
            content: content,
            quote: stripHTML(stringValue(item["RefferContent"] ?? item["Quote"]
                ?? item["quote"] ?? item["Original"])),
            agree: max(0, intValue(item["AgreeAmount"] ?? item["Agree"] ?? item["agree"]
                ?? item["LikeCount"] ?? item["likeCount"] ?? item["Likes"]
                ?? item["VoteCount"])),
            disagree: max(0, intValue(item["OpposeAmount"] ?? item["Disagree"]
                ?? item["disagree"])),
            ip: stringValue(item["Ip"] ?? item["ip"] ?? item["IP"]),
            time: time,
            images: images,
            audio: audio,
            audioTime: max(0, intValue(item["AudioTime"] ?? item["audioTime"] ?? item["Duration"])),
            floor: floor,
            replyCount: replyCount,
            titles: titlesValue(item),
            replies: replies,
            isAuthor: boolValue(item["IsAuthor"] ?? item["isAuthor"] ?? item["AuthorFlag"]
                ?? dict(item["User"] ?? item["user"])?["IsAuthor"]),
            replyTo: stringValue(item["ReplyTo"] ?? item["replyTo"] ?? item["ReplyToUser"]
                ?? item["ReplyUserName"] ?? item["RefferUserName"])
                .trimmingCharacters(in: .whitespacesAndNewlines),
            timeText: stringValue(item["TimeText"] ?? item["timeText"] ?? item["CreateTimeText"]
                ?? item["PublishTimeText"]).trimmingCharacters(in: .whitespacesAndNewlines),
            location: stringValue(item["Location"] ?? item["location"] ?? item["IpLocation"]
                ?? item["IPLocation"] ?? item["Area"]).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func mapReplies(_ item: [String: Any], baseURL: URL?) -> [DpReply] {
        // 1.9.131：Replies 是数组时就是内嵌楼中楼，是数字时当数量（mapComment 里认），
        // 数组时 array() 为 nil 会跳过，不影响数量口径。
        for key in ["ReplyList", "replyList", "RepliesList", "Replies", "ChildList", "children",
                    "Children", "SubList", "ReviewList"] {
            guard let rawList = array(item[key]), !rawList.isEmpty else { continue }
            let replies = rawList.prefix(200).compactMap { raw -> DpReply? in
                guard let dict = dict(raw) else { return nil }
                let user = firstNonEmpty([
                    stringValue(dict["UserName"] ?? dict["userName"] ?? dict["NickName"]),
                    stringValue(self.dict(dict["User"] ?? dict["user"])?["Name"]),
                ]) ?? "书友"
                let content = stripHTML(stringValue(dict["Content"] ?? dict["content"] ?? dict["Text"]))
                let time = timeValue(dict["Time"] ?? dict["time"] ?? dict["CreateTime"])
                let floor = max(0, intValue(dict["Floor"] ?? dict["floor"]))
                let rawID = stringValue(dict["Id"] ?? dict["id"] ?? dict["ReviewId"])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let replyImages = mediaImages(dict, content: stringValue(
                    dict["Content"] ?? dict["content"] ?? dict["Text"]), baseURL: baseURL)
                let replyAudio = resolveMediaURL(
                    stringValue(dict["Audio"] ?? dict["audio"] ?? dict["AudioUrl"] ?? dict["audioUrl"]),
                    baseURL: baseURL) ?? ""
                return DpReply(
                    id: rawID.isEmpty
                        ? DpComment.stableID(user: user, content: content, time: time,
                                             floor: floor, images: replyImages, audio: replyAudio)
                        : rawID,
                    user: user,
                    avatar: resolveMediaURL(
                        stringValue(dict["Avatar"] ?? dict["avatar"] ?? dict["UserHeadIcon"]
                            ?? dict["HeadIcon"]), baseURL: baseURL) ?? "",
                    content: content,
                    quote: stripHTML(stringValue(dict["Quote"] ?? dict["quote"]
                        ?? dict["RefferContent"] ?? dict["Original"])),
                    agree: max(0, intValue(dict["Agree"] ?? dict["agree"] ?? dict["LikeCount"]
                        ?? dict["AgreeAmount"])),
                    time: time,
                    floor: floor,
                    titles: titlesValue(dict),
                    isAuthor: boolValue(dict["IsAuthor"] ?? dict["isAuthor"] ?? dict["AuthorFlag"]),
                    replyTo: stringValue(dict["ReplyTo"] ?? dict["replyTo"] ?? dict["ReplyToUser"]
                        ?? dict["ReplyUserName"] ?? dict["RefferUserName"])
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    timeText: stringValue(dict["TimeText"] ?? dict["timeText"]
                        ?? dict["CreateTimeText"]).trimmingCharacters(in: .whitespacesAndNewlines),
                    location: stringValue(dict["Location"] ?? dict["location"]
                        ?? dict["IpLocation"] ?? dict["Area"])
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    ip: stringValue(dict["Ip"] ?? dict["ip"] ?? dict["IP"]),
                    images: replyImages,
                    audio: replyAudio,
                    audioTime: max(0, intValue(dict["AudioTime"] ?? dict["audioTime"]
                        ?? dict["Duration"] ?? dict["AudioDuration"]))
                )
            }
            if !replies.isEmpty { return DpReply.normalized(replies) }
        }
        return []
    }

    private static func boolValue(_ value: Any?) -> Bool {
        switch value {
        case let bool as Bool: return bool
        case let number as NSNumber: return number.doubleValue != 0
        case let string as String:
            return ["true", "1", "yes", "y"].contains(
                string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        default: return false
        }
    }

    /// 回复媒体图：正文内嵌图 + Images/Image 字段，与父评论同口径。
    private static func mediaImages(_ item: [String: Any], content: String, baseURL: URL?) -> [String] {
        var images = extractImages(from: content, baseURL: baseURL)
        for key in ["Images", "images", "ImageList", "imageList", "Pics", "pics"] {
            for raw in array(item[key]) ?? [] {
                let value: String
                if let dict = dict(raw) {
                    value = stringValue(dict["Url"] ?? dict["url"] ?? dict["Src"] ?? dict["src"])
                } else {
                    value = stringValue(raw)
                }
                if let resolved = resolveMediaURL(value, baseURL: baseURL), !images.contains(resolved) {
                    images.append(resolved)
                }
            }
        }
        for key in ["Image", "image", "Img", "img", "Pic", "pic"] {
            if let resolved = resolveMediaURL(stringValue(item[key]), baseURL: baseURL),
               !images.contains(resolved) {
                images.append(resolved)
            }
        }
        return images
    }

    private static func titlesValue(_ item: [String: Any]) -> [String] {
        var titles: [String] = []
        for key in ["Titles", "titles", "TitleList", "TitleInfoList", "Badges", "badges"] {
            for raw in array(item[key]) ?? [] {
                let value: String
                if let dict = dict(raw) {
                    value = stringValue(dict["Name"] ?? dict["name"] ?? dict["Title"] ?? dict["title"]
                        ?? dict["TitleName"] ?? dict["BadgeName"])
                } else {
                    value = stringValue(raw)
                }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !titles.contains(trimmed) { titles.append(trimmed) }
            }
        }
        return titles
    }

    // MARK: - 值转换（全部安全钳制）

    private static func dict(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    private static func array(_ value: Any?) -> [Any]? { value as? [Any] }

    private static func stringValue(_ value: Any?) -> String {
        switch value {
        case let string as String: return string
        case let number as NSNumber:
            let double = number.doubleValue
            guard double.isFinite else { return "" }
            if double.rounded() == double, abs(double) < 9_007_199_254_740_992 {
                return String(Int64(double))
            }
            return String(double)
        default: return ""
        }
    }

    private static func firstNonEmpty(_ values: [String]) -> String? {
        values.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func firstPositiveInt(_ values: [Any?]) -> Int {
        for value in values {
            let int = intValue(value)
            if int > 0 { return int }
        }
        return 0
    }

    /// 超大数、inf/nan、带千分位/单位的字符串都不 trap，钳制到合理范围。
    private static func intValue(_ value: Any?) -> Int {
        let cap = 2_000_000_000
        switch value {
        case let number as NSNumber:
            let double = number.doubleValue
            guard double.isFinite else { return 0 }
            return min(cap, max(-cap, Int(min(Double(cap), max(Double(-cap), double)))))
        case let string as String:
            let cleaned = string
                .replacingOccurrences(of: ",", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let int = Int(cleaned) { return min(cap, max(-cap, int)) }
            if let double = Double(cleaned), double.isFinite {
                return min(cap, max(-cap, Int(min(Double(cap), max(Double(-cap), double)))))
            }
            // “1.2万”这类展示值：只取数字部分粗算，避免整段丢失。
            let digits = cleaned.filter { $0.isNumber || $0 == "." || $0 == "-" }
            if let double = Double(digits), double.isFinite {
                let multiplier = cleaned.contains("万") ? 10_000.0 : 1.0
                let scaled = double * multiplier
                return min(cap, max(-cap, Int(min(Double(cap), max(Double(-cap), scaled)))))
            }
            return 0
        default:
            return 0
        }
    }

    /// 秒/毫秒时间戳与日期字符串统一成毫秒，钳制在 1970…9999 年内。
    private static func timeValue(_ value: Any?) -> Int {
        let cap = 253_402_300_799_000
        switch value {
        case let number as NSNumber:
            let double = number.doubleValue
            guard double.isFinite, double > 0 else { return 0 }
            let milliseconds = double < 100_000_000_000 ? double * 1000 : double
            return min(cap, max(0, Int(min(Double(cap), milliseconds))))
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if let double = Double(trimmed), double.isFinite, double > 0 {
                let milliseconds = double < 100_000_000_000 ? double * 1000 : double
                return min(cap, max(0, Int(min(Double(cap), milliseconds))))
            }
            formatterLock.lock()
            defer { formatterLock.unlock() }
            if let date = isoFormatter.date(from: trimmed) {
                return min(cap, max(0, Int(date.timeIntervalSince1970 * 1000)))
            }
            for formatter in dateFormatters {
                if let date = formatter.date(from: trimmed) {
                    return min(cap, max(0, Int(date.timeIntervalSince1970 * 1000)))
                }
            }
            return 0
        default:
            return 0
        }
    }

    /// 相对/协议相对媒体 URL 按面板地址解析；只放行 http/https 与图片/音频 data URI。
    private static func resolveMediaURL(_ raw: String, baseURL: URL?) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("data:image/") || trimmed.hasPrefix("data:audio/") {
            return trimmed
        }
        let candidate: URL?
        if trimmed.hasPrefix("//") {
            candidate = URL(string: "https:" + trimmed)
        } else if let absolute = URL(string: trimmed), absolute.scheme != nil {
            candidate = absolute
        } else if let baseURL {
            candidate = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        } else {
            candidate = nil
        }
        guard let url = candidate,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url.absoluteString
    }

    private static func extractImages(from content: String, baseURL: URL?) -> [String] {
        guard let regex = imgRegex else { return [] }
        let range = NSRange(content.startIndex..., in: content)
        var images: [String] = []
        for match in regex.matches(in: content, range: range) {
            guard match.numberOfRanges > 1,
                  let srcRange = Range(match.range(at: 1), in: content),
                  let resolved = resolveMediaURL(String(content[srcRange]), baseURL: baseURL),
                  !images.contains(resolved) else { continue }
            images.append(resolved)
        }
        return images
    }

    private static func stripHTML(_ raw: String) -> String {
        var text = raw
        if let regex = tagRegex {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        if let regex = whitespaceRegex {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
