import Foundation

// Cay 结果解析：把书源返回的 JSON 归一到胖虎可用的结构。
// 时间/字段口径严格照 §14.8：time 接受秒/毫秒时间戳、ISO8601、若干日期串（无时区按 Asia/Shanghai）；
// 解析不出来的当 timeText 原样显示；未知字段进 vars。

extension CaySourceEngine {

    // MARK: - ctx 用的 JSON 构造

    static func bookJSON(_ book: CayBookMeta) -> CayJSON {
        if case .object(let map) = book.raw, !map.isEmpty {
            var merged = map
            merged["id"] = .string(book.id)
            merged["name"] = .string(book.name)
            merged["author"] = .string(book.author)
            merged["url"] = .string(book.url)
            if !book.cover.isEmpty { merged["cover"] = .string(book.cover) }
            if let vars = merged["vars"]?.objectValue, !book.vars.isEmpty {
                var copy = vars
                for (key, value) in book.vars { copy[key] = value }
                merged["vars"] = .object(copy)
            } else if !book.vars.isEmpty {
                merged["vars"] = .object(book.vars)
            }
            return .object(merged)
        }
        var map: [String: CayJSON] = [
            "id": .string(book.id), "name": .string(book.name), "author": .string(book.author),
            "cover": .string(book.cover), "intro": .string(book.intro), "kind": .string(book.kind),
            "status": .string(book.status), "wordCount": .string(book.wordCount),
            "lastChapter": .string(book.lastChapter), "url": .string(book.url),
        ]
        if !book.vars.isEmpty { map["vars"] = .object(book.vars) }
        return .object(map)
    }

    static func chapterJSON(_ chapter: CayChapterMeta) -> CayJSON {
        var map: [String: CayJSON] = ["id": .string(chapter.id), "title": .string(chapter.title)]
        if !chapter.urlField.isEmpty { map["url"] = .string(chapter.urlField) }
        if !chapter.vars.isEmpty { map["vars"] = .object(chapter.vars) }
        return .object(map)
    }

    static func entryJSON(_ entry: CayExploreEntry) -> CayJSON {
        var map: [String: CayJSON] = ["title": .string(entry.title)]
        if !entry.group.isEmpty { map["group"] = .string(entry.group) }
        if !entry.style.isEmpty { map["style"] = .string(entry.style) }
        for (key, value) in entry.vars { map[key] = value }
        map["vars"] = .object(entry.vars)
        return .object(map)
    }

    // MARK: - 书籍 / 章节

    static func bookMeta(_ value: CayJSON, fallbackName: String, base: CayBookMeta? = nil) -> CayBookMeta? {
        guard !value.isNull else { return nil }
        let id = firstText(value, ["id", "bookId", "noteId", "url", "bookUrl"]) ?? base?.id ?? ""
        let name = firstText(value, ["name", "title", "bookName"]) ?? base?.name ?? fallbackName
        guard !name.isEmpty || !id.isEmpty else { return nil }
        let author = firstText(value, ["author", "authorName"]) ?? base?.author ?? ""
        let cover = firstText(value, ["cover", "coverUrl", "img", "imgUrl"]) ?? base?.cover ?? ""
        let intro = firstText(value, ["intro", "desc", "brief", "synopsis"]) ?? base?.intro ?? ""
        let kind = firstText(value, ["kind", "category"]) ?? base?.kind ?? ""
        let status = firstText(value, ["status", "updateStatus"]) ?? base?.status ?? ""
        let wordCount = firstText(value, ["wordCount", "words"]) ?? base?.wordCount ?? ""
        let lastChapter = firstText(value, ["lastChapter", "lastChapterName"]) ?? base?.lastChapter ?? ""
        let url = firstText(value, ["url", "bookUrl", "tocUrl"]) ?? base?.url ?? ""
        let identifier = id.isEmpty ? name : id
        var meta = CayBookMeta(id: identifier, name: name, author: author, cover: cover,
                               intro: intro, kind: kind, status: status, wordCount: wordCount,
                               lastChapter: lastChapter, url: url, raw: value)
        if let vars = value["vars"]?.objectValue { meta.vars = vars }
        if let toc = firstText(value, ["tocUrl", "catalogUrl"]) {
            meta.vars["tocUrl"] = .string(toc)
        }
        return meta
    }

    static func chapterMeta(_ value: CayJSON, index: Int) -> CayChapterMeta? {
        guard !value.isNull else { return nil }
        let title = firstText(value, ["title", "name", "chapterName"]) ?? ""
        let id = firstText(value, ["id", "chapterId", "uid", "url"]) ?? title
        guard !title.isEmpty || !id.isEmpty else { return nil }
        var meta = CayChapterMeta(id: id, title: title)
        if let url = firstText(value, ["url", "chapterUrl", "link"]) { meta.urlField = url }
        if let vars = value["vars"]?.objectValue { meta.vars = vars }
        for (key, item) in value.objectValue ?? [:] where key != "id" && key != "title" {
            meta.vars[key] = item
        }
        return meta
    }

    // MARK: - 分页 meta

    static func pageMeta(_ meta: [String: CayJSON], page: Int, hasItems: Bool) -> (hasMore: Bool, cursor: String?) {
        if let hasMore = meta["hasMore"]?.boolValue {
            return (hasMore, meta["cursor"]?.stringValue)
        }
        if let isEnd = meta["isEnd"]?.boolValue {
            return (!isEnd, meta["cursor"]?.stringValue)
        }
        if let total = meta["total"]?.intValue, total > 0 {
            return (page * 20 < total, meta["cursor"]?.stringValue)
        }
        return (hasItems, meta["cursor"]?.stringValue)
    }

    // MARK: - 评论

    static func comment(_ value: CayJSON, kind: String, index: Int, page: Int,
                        chapter: CayChapterMeta?, paragraph: Int?,
                        parent: CayComment? = nil) -> CayComment {
        var resolvedParagraph: Int? = paragraph
        if let p = value["paragraph"]?.intValue { resolvedParagraph = p }
        else if let p = value["paragraphIndex"]?.intValue { resolvedParagraph = p }
        else if let p = value["paragraphId"]?.intValue { resolvedParagraph = p - 1 }
        else if let p = parent?.paragraph { resolvedParagraph = p }
        let (seconds, text) = parseTime(value["time"])
        let timeText = (value["timeText"]?.stringValue ?? text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var images: [String] = []
        if let list = value["images"]?.arrayValue {
            images = list.compactMap { $0.stringValue }.filter { !$0.isEmpty }
        } else if let single = value["images"]?.stringValue, !single.isEmpty {
            images = [single]
        }
        var vars: [String: CayJSON] = [:]
        let known: Set<String> = ["id", "user", "nickname", "avatar", "avatarUrl", "content", "text",
                                  "likes", "agree", "praiseNum", "replyCount", "replyTotal", "time",
                                  "createTime", "timeText", "createdAt", "images", "picList", "audio",
                                  "voiceUrl", "audioDuration", "audioTime", "voiceSeconds", "badge",
                                  "titleName", "titles", "location", "ipLocation", "ip", "isAuthor",
                                  "authorFlag", "replyTo", "replyToUser", "paragraph", "paragraphIndex",
                                  "paragraphId", "replies", "replyItems", "vars"]
        for (key, item) in value.objectValue ?? [:] where !known.contains(key) {
            vars[key] = item
        }
        if let extra = value["vars"]?.objectValue {
            for (key, item) in extra { vars[key] = item }
        }
        var identifier = firstText(value, ["id", "commentId", "replyId", "pid"]) ?? ""
        if identifier.isEmpty {
            let chapterKey = chapter?.id ?? ""
            let path = "\(kind)|\(chapterKey)|\(page)|\(index)|\(resolvedParagraph ?? -1)"
            identifier = CayComment.stablePlaceholder(path: path, value: value)
        }
        let replies: [CayComment]
        if let attached = value["replies"]?.arrayValue ?? value["replyItems"]?.arrayValue {
            replies = attached.enumerated().map { offset, item in
                comment(item, kind: kind + "-reply", index: offset, page: page,
                        chapter: chapter, paragraph: resolvedParagraph,
                        parent: .init(id: identifier, user: "", avatar: "", content: "",
                                      likes: 0, replyCount: 0, time: seconds, timeText: timeText,
                                      images: images, audio: "", audioDuration: 0, badge: "",
                                      location: "", isAuthor: false, replyTo: "",
                                      paragraph: resolvedParagraph, replies: [], vars: [:]))
            }
        } else {
            replies = []
        }
        let replyCount = value["replyCount"]?.intValue
            ?? value["replyTotal"]?.intValue
            ?? value["replyNum"]?.intValue
            ?? replies.count
        return CayComment(
            id: identifier,
            user: firstText(value, ["user", "nickname", "userName", "author"]) ?? "书友",
            avatar: firstText(value, ["avatar", "avatarUrl", "userAvatar"]) ?? "",
            content: firstText(value, ["content", "text", "comment", "msg"]) ?? "",
            likes: value["likes"]?.intValue ?? value["agree"]?.intValue
                ?? value["praiseNum"]?.intValue ?? 0,
            replyCount: max(replyCount, replies.count),
            time: seconds,
            timeText: timeText,
            images: images,
            audio: firstText(value, ["audio", "voiceUrl", "audioUrl"]) ?? "",
            audioDuration: value["audioDuration"]?.intValue ?? value["audioTime"]?.intValue
                ?? value["voiceSeconds"]?.intValue ?? 0,
            badge: firstText(value, ["badge", "titleName"])
                ?? value["titles"]?.arrayValue?.first?.stringValue ?? "",
            location: firstText(value, ["location", "ipLocation", "ip"]) ?? "",
            isAuthor: value["isAuthor"]?.boolValue ?? value["authorFlag"]?.boolValue ?? false,
            replyTo: firstText(value, ["replyTo", "replyToUser", "toUserName"]) ?? "",
            paragraph: resolvedParagraph,
            replies: replies,
            vars: vars
        )
    }

    static func authorNote(_ value: CayJSON) -> CayAuthorNote? {
        if case .string(let text) = value {
            return CayAuthorNote(text: text, time: 0, timeText: "", images: [], user: "", avatar: "")
        }
        guard !value.isNull else { return nil }
        let (seconds, fallbackText) = parseTime(value["time"])
        var images: [String] = []
        if let list = value["images"]?.arrayValue {
            images = list.compactMap { $0.stringValue }
        } else if let single = value["images"]?.stringValue, !single.isEmpty {
            images = [single]
        }
        return CayAuthorNote(
            text: firstText(value, ["text", "content", "body"]) ?? "",
            time: seconds,
            timeText: value["timeText"]?.stringValue ?? fallbackText,
            images: images,
            user: firstText(value, ["user", "author", "nickname"]) ?? "",
            avatar: firstText(value, ["avatar", "avatarUrl"]) ?? ""
        )
    }

    static func chapterFromContext(_ ctx: CayJSON) -> CayChapterMeta? {
        guard let chapter = ctx["chapter"], !chapter.isNull else { return nil }
        return chapterMeta(chapter, index: 0)
    }

    static func paragraphFromContext(_ ctx: CayJSON) -> Int? { ctx["paragraph"]?.intValue }

    // MARK: - 时间（§14.8）

    /// 返回（秒, 解析失败时的原文）。>1e10 的数字按毫秒；无时区串按 Asia/Shanghai。
    static func parseTime(_ value: CayJSON?) -> (seconds: Int, text: String) {
        guard let value, !value.isNull else { return (0, "") }
        if let number = value.intValue {
            return (number > 10_000_000_000 ? number / 1000 : number, "")
        }
        guard let raw = value.stringValue else { return (0, "") }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return (0, "") }
        if let number = Double(text), text.range(of: "^[0-9]{10,}$", options: .regularExpression) != nil {
            let value = Int(number)
            return (value > 10_000_000_000 ? value / 1000 : value, "")
        }
        let shanghai = TimeZone(identifier: "Asia/Shanghai") ?? .current
        if let iso = ISO8601DateFormatter().date(from: text) {
            return (Int(iso.timeIntervalSince1970), "")
        }
        let withTime = text.replacingOccurrences(of: "/", with: "-")
        var formats = ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd HH", "yyyy-MM-dd", "yyyy-MM"]
        if withTime != text { formats.append(contentsOf: ["yyyy-MM-dd HH:mm:ss"]) }
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            formatter.timeZone = shanghai
            if let date = formatter.date(from: withTime) {
                return (Int(date.timeIntervalSince1970), "")
            }
        }
        return (0, text)
    }

    static func firstText(_ value: CayJSON, _ keys: [String]) -> String? {
        for key in keys {
            if let text = value[key]?.stringValue,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            if let number = value[key]?.intValue { return String(number) }
        }
        return nil
    }

    static func absolute(_ value: String, baseUrl: String) -> String {
        CayHTML.absolute(value, baseUrl: baseUrl)
    }

    // MARK: - 正文

    func runContent(_ op: CayContentOperation, ctx: CayJSON) async throws -> CayContentResult {
        let runtime = js
        let script = source.script
        let headers = source.headers
        let baseUrl = source.baseUrl
        let timeout = source.timeout
        let errorRule = op.error ?? source.errorRule
        let http = self.http
        return try await Task.detached(priority: .userInitiated) {
            if let call = op.call {
                let value = try runtime.callFunction(script: script, name: call, arguments: [ctx],
                                                     timeout: timeout + 5)
                return Self.contentResult(from: value, op: op, baseUrl: baseUrl)
            }
            guard let spec = op.request else { throw CaySourceError.missingField("content.request") }
            let jsClosure: CayRuleEvaluator.JSEvaluator = { source, value, context in
                runtime.evaluateRuleJS(source, value: value, ctx: context)
            }
            let renderedRaw = try Self.renderContentURL(spec.url, ctx: ctx, baseUrl: baseUrl, js: jsClosure)
            let renderedURL = CayHTML.absolute(renderedRaw, baseUrl: baseUrl)
            var requestHeaders: [String: String] = [:]
            for (key, value) in headers {
                requestHeaders[key] = try? CayTemplate.render(value, node: nil, ctx: ctx,
                                                              baseUrl: baseUrl, js: jsClosure)
            }
            let request = try CayHTTPClient.buildRequest(url: renderedURL, method: spec.method,
                                                         headers: requestHeaders, body: spec.body,
                                                         timeout: spec.timeout ?? timeout)
            let response = try await Self.fetchAsync(http: http, request: request,
                                               charset: spec.charset ?? "")
            if let errorRule, !errorRule.rule.isEmpty {
                let doc = Self.document(from: response.body)
                let message = runtime.evaluateRuleJS(errorRule.rule, value: doc, ctx: ctx)
                    .stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !message.isEmpty { throw CaySourceError.server(message) }
            }
            if let parse = op.parse {
                let responseJSON = CayJSON.object([
                    "status": .number(Double(response.status)),
                    "url": .string(response.url),
                    "headers": .object(response.headers.mapValues { CayJSON.string($0) }),
                    "body": .string(response.body),
                ])
                let value = try runtime.callFunction(script: script, name: parse,
                                                     arguments: [responseJSON, ctx],
                                                     timeout: timeout + 5)
                return Self.contentResult(from: value, op: op, baseUrl: baseUrl)
            }
            let doc = Self.document(from: response.body)
            let title = op.title.flatMap {
                (try? CayRuleEvaluator.evaluate($0, input: doc, baseUrl: baseUrl, ctx: ctx, js: jsClosure))?
                    .stringValue
            }
            let authorNoteValue = op.authorNote.flatMap {
                (try? CayRuleEvaluator.evaluate($0, input: doc, baseUrl: baseUrl, ctx: ctx, js: jsClosure))
            }
            let bodyText: String
            if let textRule = op.text {
                let value = try CayRuleEvaluator.evaluate(textRule, input: doc, baseUrl: baseUrl,
                                                          ctx: ctx, js: jsClosure)
                if let text = value.stringValue { bodyText = text }
                else { bodyText = value.arrayValue?.compactMap { $0.stringValue }.joined(separator: "\n") ?? "" }
            } else {
                bodyText = doc.stringValue ?? response.body
            }
            var result = CayContentResult()
            result.title = title
            var noteMap: [String: CayJSON]? = nil
            if let note = authorNoteValue {
                if let text = note.stringValue, !text.isEmpty { noteMap = ["text": .string(text)] }
                else if case .object(let map) = note { noteMap = map }
            }
            result.authorNote = noteMap
            let clean = Self.applyReplace(bodyText, rules: op.replace)
            if op.format == "html" {
                result.paragraphs = Self.htmlParagraphs(clean).map { CayParagraph(text: $0, image: nil) }
            } else {
                result.paragraphs = clean
                    .components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { op.skipEmpty ? !$0.isEmpty : true }
                    .map { CayParagraph(text: $0, image: nil) }
            }
            result.text = result.paragraphs.compactMap { $0.text }.joined(separator: "\n")
            return result
        }.value
    }

    static func renderContentURL(_ template: String, ctx: CayJSON, baseUrl: String,
                                 js: @escaping CayRuleEvaluator.JSEvaluator) throws -> String {
        try CayTemplate.render(template, node: nil, ctx: ctx, baseUrl: baseUrl, js: js)
    }

    static func fetchAsync(http: CayHTTPClient, request: URLRequest,
                           charset: String) async throws -> CayHTTPClient.Response {
        try await http.request(request, charset: charset)
    }

    static func applyReplace(_ text: String, rules: [[String]]) -> String {
        var output = text
        for pair in rules where pair.count >= 2 {
            output = output.replacingOccurrences(of: pair[0], with: pair[1],
                                                options: .regularExpression)
        }
        return output
    }

    static func contentResult(from value: CayJSON, op: CayContentOperation, baseUrl: String) -> CayContentResult {
        var result = CayContentResult()
        if case .string(let text) = value {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                result.video = trimmed
            }
            result.text = text
            result.paragraphs = text.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { CayParagraph(text: $0, image: nil) }
            return result
        }
        guard case .object(let map) = value else { return result }
        result.title = map["title"]?.stringValue
        if let paragraphs = map["paragraphs"]?.arrayValue {
            result.hasExplicitParagraphs = true
            result.paragraphs = paragraphs.compactMap { item in
                if let text = item.stringValue {
                    return text.isEmpty ? nil : CayParagraph(text: text, image: nil)
                }
                if let image = item["image"]?.stringValue {
                    return CayParagraph(text: nil, image: CayHTML.absolute(image, baseUrl: baseUrl))
                }
                if let text = item["text"]?.stringValue {
                    return text.isEmpty ? nil : CayParagraph(text: text, image: nil)
                }
                return nil
            }
            result.text = result.paragraphs.compactMap { $0.text }.joined(separator: "\n")
        } else if let text = map["text"]?.stringValue {
            let clean = applyReplace(text, rules: op.replace)
            result.paragraphs = (op.format == "html" ? htmlParagraphs(clean)
                                 : clean.components(separatedBy: "\n").map {
                                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                                 }.filter { !$0.isEmpty })
                .map { CayParagraph(text: $0, image: nil) }
            result.text = clean
        }
        if let note = map["authorNote"] {
            if let text = note.stringValue { result.authorNote = ["text": .string(text)] }
            else if case .object(let noteMap) = note { result.authorNote = noteMap }
        }
        result.audio = map["audio"]?.stringValue
        result.audioHeaders = stringMap(map["audioHeaders"])
        result.video = map["video"]?.stringValue ?? result.video
        result.videoHeaders = stringMap(map["videoHeaders"])
        result.danmaku = map["danmaku"]?.stringValue ?? map["danmakuUrl"]?.stringValue
        if result.paragraphs.isEmpty, let audio = result.audio, !audio.isEmpty {
            result.paragraphs = [CayParagraph(text: "", image: nil)]
        }
        return result
    }

    static func stringMap(_ value: CayJSON?) -> [String: String] {
        guard case .object(let map) = value else { return [:] }
        var result: [String: String] = [:]
        for (key, item) in map { result[key] = item.stringValue ?? "" }
        return result
    }

    /// html 路径拆段（§14.2：按 p / div / section / article / blockquote / li / 标题和 br 拆段，忽略 script / style）。
    static func htmlParagraphs(_ html: String) -> [String] {
        var text = html
        text = text.replacingOccurrences(of: "(?is)<(script|style)[^>]*>.*?</\\1>", with: "",
                                        options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "(?i)</(p|div|section|article|blockquote|li|h[1-6]|tr|dd|dt)>", with: "\n",
            options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        return text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
