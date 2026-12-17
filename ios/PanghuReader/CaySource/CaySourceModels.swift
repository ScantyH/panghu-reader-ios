import Foundation

// Cay Source v1 数据模型（协议字段名与语义来自孤岛 0.2.2 内置 SOURCE_CONVERSION.md §14）。
// 字段缺失一律容错；`.cay` 文件必须是合法 JSON，顶层可以是单个书源或书源数组。

// MARK: - Rule

/// 单条取值规则：§14.4 Rule = { rule, replace, join, prefix, suffix, js }。
struct CayRule: Equatable {
    var rule: String = ""
    var replace: [[String]] = []
    var join: String?
    var prefix: String?
    var suffix: String?
    var js: String?

    init(rule: String = "") { self.rule = rule }

    static func decode(_ value: CayJSON?) -> CayRule? {
        guard let value else { return nil }
        if case .string(let text) = value { return CayRule(rule: text) }
        guard case .object(let map) = value else { return nil }
        var rule = CayRule(rule: map["rule"]?.stringValue ?? "")
        if let replaceValue = map["replace"] {
            rule.replace = decodeReplace(replaceValue)
        }
        rule.join = map["join"]?.stringValue
        rule.prefix = map["prefix"]?.stringValue
        rule.suffix = map["suffix"]?.stringValue
        rule.js = map["js"]?.stringValue
        return rule
    }

    static func decodeReplace(_ value: CayJSON) -> [[String]] {
        var result: [[String]] = []
        if case .array(let items) = value {
            for item in items {
                if case .array(let pair) = item, pair.count >= 2 {
                    result.append([pair[0].stringValue ?? "", pair[1].stringValue ?? ""])
                } else if let text = item.stringValue, !text.isEmpty {
                    // Legado "a##b" 简写也接受：按 ## 切两半
                    let parts = text.components(separatedBy: "##")
                    if parts.count >= 2 { result.append([parts[0], parts[1]]) }
                }
            }
        }
        return result
    }
}

// MARK: - Request / Operation

struct CayRequestSpec: Equatable {
    var url: String
    var method: String = "GET"
    var headers: [String: String] = [:]
    var body: String?
    var timeout: Double?
    var charset: String?
    var cache: Bool?

    static func decode(_ value: CayJSON?) -> CayRequestSpec? {
        guard let value else { return nil }
        if case .string(let text) = value { return CayRequestSpec(url: text) }
        guard case .object(let map) = value else { return nil }
        let url = (map["url"] ?? map["request"])?.stringValue ?? ""
        guard !url.isEmpty else { return nil }
        var spec = CayRequestSpec(url: url)
        spec.method = (map["method"]?.stringValue ?? "GET").uppercased()
        if case .object(let headers) = map["headers"] {
            var result: [String: String] = [:]
            for (key, item) in headers { result[key] = item.stringValue ?? "" }
            spec.headers = result
        }
        if let body = map["body"] {
            if let text = body.stringValue { spec.body = text }
            else { spec.body = body.serialized() }
        }
        spec.timeout = map["timeout"]?.doubleValue
        spec.charset = map["charset"]?.stringValue
        spec.cache = map["cache"]?.boolValue
        return spec
    }
}

/// §14.2 Operation：call / request / parse / list / fields / meta / paginated / error。
struct CayOperation: Equatable {
    var call: String?
    var request: CayRequestSpec?
    var parse: String?
    var list: CayRule?
    var fields: [String: CayRule] = [:]
    var meta: [String: CayRule] = [:]
    var paginated: Bool = false
    var error: CayRule?

    static func decode(_ value: CayJSON?) -> CayOperation? {
        guard let value, case .object(let map) = value else { return nil }
        var op = CayOperation()
        op.call = map["call"]?.stringValue
        op.request = CayRequestSpec.decode(map["request"])
        op.parse = map["parse"]?.stringValue
        op.list = CayRule.decode(map["list"])
        op.fields = decodeRuleMap(map["fields"])
        op.meta = decodeRuleMap(map["meta"])
        op.paginated = map["paginated"]?.boolValue ?? false
        op.error = CayRule.decode(map["error"])
        return op.isEmpty ? nil : op
    }

    var isEmpty: Bool {
        call == nil && request == nil && parse == nil && list == nil
            && fields.isEmpty && meta.isEmpty && error == nil
    }

    static func decodeRuleMap(_ value: CayJSON?) -> [String: CayRule] {
        guard case .object(let map) = value else { return [:] }
        var result: [String: CayRule] = [:]
        for (key, item) in map {
            if let rule = CayRule.decode(item) { result[key] = rule }
        }
        return result
    }
}

struct CayContentOperation: Equatable {
    var call: String?
    var request: CayRequestSpec?
    var parse: String?
    var error: CayRule?
    var text: CayRule?
    var title: CayRule?
    var authorNote: CayRule?
    var format: String = "text"
    var paragraphBase: Int = 1
    var skipEmpty: Bool = true
    var replace: [[String]] = []
    var callBackJs: String?

    static func decode(_ value: CayJSON?) -> CayContentOperation? {
        guard let value, case .object(let map) = value else { return nil }
        var op = CayContentOperation()
        op.call = map["call"]?.stringValue
        op.request = CayRequestSpec.decode(map["request"])
        op.parse = map["parse"]?.stringValue
        op.error = CayRule.decode(map["error"])
        op.text = CayRule.decode(map["text"])
        op.title = CayRule.decode(map["title"])
        op.authorNote = CayRule.decode(map["authorNote"])
        op.format = (map["format"]?.stringValue ?? "text").lowercased()
        op.paragraphBase = map["paragraphBase"]?.intValue ?? 1
        op.skipEmpty = map["skipEmpty"]?.boolValue ?? true
        if let replace = map["replace"] { op.replace = CayRule.decodeReplace(replace) }
        op.callBackJs = map["callBackJs"]?.stringValue
        return op
    }
}

// MARK: - Comments（§14.8）

struct CayEmojiSpec: Equatable {
    var pattern: String = #"\[fn=(\d+)\]"#
    var map: [String: String] = [:]
    var image: String = ""

    static func decode(_ value: CayJSON?) -> CayEmojiSpec? {
        guard let value, case .object(let map) = value else { return nil }
        var spec = CayEmojiSpec()
        if let pattern = map["pattern"]?.stringValue, !pattern.isEmpty { spec.pattern = pattern }
        if case .object(let entries) = map["map"] {
            for (key, item) in entries { spec.map[key] = item.stringValue ?? "" }
        }
        spec.image = map["image"]?.stringValue ?? ""
        return spec
    }
}

struct CayCommentSpec: Equatable {
    var parallel: Bool = false
    var titleParagraph: Int?
    var paragraphCounts: CayOperation?
    var paragraphList: CayOperation?
    var replies: CayOperation?
    var hot: CayOperation?
    var chapter: CayOperation?
    var authorNote: CayOperation?
    var authorNoteComments: CayOperation?
    var emoji: CayEmojiSpec?

    static func decode(_ value: CayJSON?) -> CayCommentSpec? {
        guard let value, case .object(let map) = value else { return nil }
        var spec = CayCommentSpec()
        spec.parallel = map["parallel"]?.boolValue ?? false
        spec.titleParagraph = map["titleParagraph"]?.intValue
        spec.paragraphCounts = CayOperation.decode(map["paragraphCounts"])
        spec.paragraphList = CayOperation.decode(map["paragraphList"])
        spec.replies = CayOperation.decode(map["replies"])
        spec.hot = CayOperation.decode(map["hot"])
        spec.chapter = CayOperation.decode(map["chapter"])
        spec.authorNote = CayOperation.decode(map["authorNote"])
        spec.authorNoteComments = CayOperation.decode(map["authorNoteComments"])
        spec.emoji = CayEmojiSpec.decode(map["emoji"])
        return spec
    }

    var isEmpty: Bool {
        paragraphCounts == nil && paragraphList == nil && replies == nil && hot == nil
            && chapter == nil && authorNote == nil && authorNoteComments == nil
    }
}

// MARK: - 登录 / 选项表单（§14.7）

struct CayFormField: Equatable {
    var key: String
    var label: String = ""
    var type: String = "text"      // text / password / number / select / switch
    var defaultValue: String = ""
    var options: [String] = []
    var note: String = ""

    static func decode(_ value: CayJSON?) -> [CayFormField] {
        guard case .array(let items) = value else { return [] }
        var fields: [CayFormField] = []
        for item in items {
            guard case .object(let map) = item else { continue }
            let key = (map["key"] ?? map["name"])?.stringValue ?? ""
            guard !key.isEmpty else { continue }
            var field = CayFormField(key: key)
            field.label = map["label"]?.stringValue ?? key
            field.type = (map["type"]?.stringValue ?? "text").lowercased()
            field.defaultValue = (map["default"] ?? map["value"])?.stringValue ?? ""
            field.note = map["note"]?.stringValue ?? ""
            if case .array(let opts) = map["options"] {
                field.options = opts.compactMap { $0.stringValue }
            }
            fields.append(field)
        }
        return fields
    }
}

struct CayLoginAction: Equatable {
    var label: String = ""
    var call: String?
    var request: CayRequestSpec?

    static func decode(_ value: CayJSON?) -> [CayLoginAction] {
        guard case .array(let items) = value else { return [] }
        var out: [CayLoginAction] = []
        for item in items {
            guard case .object(let map) = item else { continue }
            var action = CayLoginAction()
            action.label = map["label"]?.stringValue ?? ""
            action.call = map["call"]?.stringValue
            action.request = CayRequestSpec.decode(map["request"] ?? map["url"] ?? .null)
            out.append(action)
        }
        return out
    }
}

struct CayLoginSpec: Equatable {
    var fields: [CayFormField] = []
    var actions: [CayLoginAction] = []
    var check: String?

    static func decode(_ value: CayJSON?) -> CayLoginSpec? {
        guard let value, case .object(let map) = value else { return nil }
        var spec = CayLoginSpec()
        spec.fields = CayFormField.decode(map["fields"])
        spec.actions = CayLoginAction.decode(map["actions"])
        spec.check = map["check"]?.stringValue
        return (spec.fields.isEmpty && spec.actions.isEmpty && spec.check == nil) ? nil : spec
    }
}

// MARK: - 顶层书源

struct CayBookSource: Identifiable, Equatable {
    var cay: Int = 1
    var id: String
    var name: String
    var group: String = ""
    var version: String = ""
    var author: String = ""
    var comment: String = ""
    var baseUrl: String
    var enabled: Bool = true
    var headers: [String: String] = [:]
    var coverHeaders: [String: String] = [:]
    var timeout: Double = 30
    var errorRule: CayRule?
    var script: String = ""
    var timerJs: String = ""
    var login: CayLoginSpec?
    var options: [CayFormField] = []
    var search: CayOperation?
    var detail: CayOperation?
    var toc: CayOperation?
    var extraToc: CayOperation?
    var explore: [CayExploreEntry] = []
    var exploreItems: CayOperation?
    var content: CayContentOperation?
    var comments: CayCommentSpec?
    /// 未知字段原样保留，脚本 ctx.source 里能读到。
    var extra: [String: CayJSON] = [:]

    static func decodeList(data: Data) throws -> [CayBookSource] {
        let root: CayJSON
        do { root = try CayJSON.parse(data) } catch {
            throw CaySourceError.invalidJSON(error.localizedDescription)
        }
        let items: [CayJSON]
        switch root {
        case .array(let array): items = array
        case .object(let map):
            // 允许 {"sources":[...]} 包装，也允许单对象
            if let list = map["sources"]?.arrayValue { items = list } else { items = [root] }
        default: throw CaySourceError.invalidJSON("顶层必须是对象或数组")
        }
        var sources: [CayBookSource] = []
        for item in items {
            sources.append(try decode(item))
        }
        guard !sources.isEmpty else { throw CaySourceError.notCaySource("文件里没有书源") }
        return sources
    }

    static func decode(_ value: CayJSON) throws -> CayBookSource {
        guard case .object(let map) = value else {
            throw CaySourceError.notCaySource("书源必须是 JSON 对象")
        }
        let cay = map["cay"]?.intValue ?? 0
        guard cay == 1 else { throw CaySourceError.notCaySource("cay 必须为整数 1（当前 \(cay)）") }
        let id = (map["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw CaySourceError.missingField("id") }
        let name = (map["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CaySourceError.missingField("name") }
        let baseUrl = (map["baseUrl"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseUrl.isEmpty else { throw CaySourceError.missingField("baseUrl") }

        var source = CayBookSource(id: id, name: name, baseUrl: baseUrl)
        source.cay = cay
        source.group = map["group"]?.stringValue ?? ""
        source.version = map["version"]?.stringValue ?? ""
        source.author = map["author"]?.stringValue ?? ""
        source.comment = map["comment"]?.stringValue ?? ""
        source.enabled = map["enabled"]?.boolValue ?? true
        source.headers = stringMap(map["headers"])
        source.coverHeaders = stringMap(map["coverHeaders"])
        source.timeout = map["timeout"]?.doubleValue ?? 30
        source.errorRule = CayRule.decode(map["error"])
        source.script = map["script"]?.stringValue ?? ""
        source.timerJs = map["timerJs"]?.stringValue ?? map["timerjs"]?.stringValue ?? ""
        source.login = CayLoginSpec.decode(map["login"])
        source.options = CayFormField.decode(map["options"])
        source.search = CayOperation.decode(map["search"])
        source.detail = CayOperation.decode(map["detail"])
        source.toc = CayOperation.decode(map["toc"])
        source.extraToc = CayOperation.decode(map["extraToc"])
        source.explore = decodeExplore(map["explore"])
        source.exploreItems = CayOperation.decode(map["exploreItems"])
        source.content = CayContentOperation.decode(map["content"])
        source.comments = CayCommentSpec.decode(map["comments"])
        let known: Set<String> = ["cay", "id", "name", "group", "version", "author", "comment",
                                  "baseUrl", "enabled", "headers", "coverHeaders", "timeout",
                                  "error", "script", "timerJs", "timerjs", "login", "options",
                                  "search", "detail",
                                  "toc", "extraToc", "explore", "exploreItems", "content", "comments"]
        for (key, item) in map where !known.contains(key) {
            source.extra[key] = item
        }
        return source
    }

    static func decodeExplore(_ value: CayJSON?) -> [CayExploreEntry] {
        guard case .array(let items) = value else { return [] }
        return items.compactMap { CayExploreEntry.decode($0) }
    }

    static func stringMap(_ value: CayJSON?) -> [String: String] {
        guard case .object(let map) = value else { return [:] }
        var result: [String: String] = [:]
        for (key, item) in map { result[key] = item.stringValue ?? "" }
        return result
    }
}

struct CayExploreEntry: Equatable {
    var title: String
    var group: String = ""
    var style: String = ""
    var vars: [String: CayJSON] = [:]
    var operation: CayOperation = CayOperation()

    static func decode(_ value: CayJSON) -> CayExploreEntry? {
        guard case .object(let map) = value else { return nil }
        let title = map["title"]?.stringValue ?? ""
        guard !title.isEmpty else { return nil }
        var entry = CayExploreEntry(title: title)
        entry.group = map["group"]?.stringValue ?? ""
        entry.style = map["style"]?.stringValue ?? ""
        if case .object(let vars) = map["vars"] { entry.vars = vars }
        entry.operation.call = map["call"]?.stringValue
        entry.operation.request = CayRequestSpec.decode(map["request"])
        entry.operation.parse = map["parse"]?.stringValue
        entry.operation.list = CayRule.decode(map["list"])
        entry.operation.fields = CayOperation.decodeRuleMap(map["fields"])
        entry.operation.meta = CayOperation.decodeRuleMap(map["meta"])
        entry.operation.error = CayRule.decode(map["error"])
        return entry
    }
}

// MARK: - 结果模型（协议侧，随后由 CayCommentAdapter 转成胖虎的 Dp* 模型）

struct CayChapterMeta: Equatable {
    var id: String
    var title: String
    var urlField: String = ""
    var vars: [String: CayJSON] = [:]
}

struct CayBookMeta: Equatable {
    var id: String
    var name: String
    var author: String = ""
    var cover: String = ""
    var intro: String = ""
    var kind: String = ""
    var status: String = ""
    var wordCount: String = ""
    var lastChapter: String = ""
    var url: String = ""
    var vars: [String: CayJSON] = [:]
    /// 详情原始 JSON（detail 操作返回的全部字段），模板里 {{book.xxx}} 取这里。
    var raw: CayJSON = .null
}

struct CayComment: Equatable {
    var id: String
    var user: String = ""
    var avatar: String = ""
    var content: String = ""
    var likes: Int = 0
    var replyCount: Int = 0
    /// 秒（文档允许秒/毫秒/ISO8601/多种日期串），0 表示无。
    var time: Int = 0
    var timeText: String = ""
    var images: [String] = []
    var audio: String = ""
    var audioDuration: Int = 0
    var badge: String = ""
    var location: String = ""
    var isAuthor: Bool = false
    var replyTo: String = ""
    var paragraph: Int? = nil
    var replies: [CayComment] = []
    var vars: [String: CayJSON] = [:]

    /// 接口缺 id 时的稳定临时键：章节 + 页码 + 条目路径（有内容派生，重复页得到相同键）。
    static func stablePlaceholder(path: String, value: CayJSON) -> String {
        let seed = path + "|" + (value["content"]?.stringValue ?? value["text"]?.stringValue ?? "")
            + "|" + (value["user"]?.stringValue ?? value["nickname"]?.stringValue ?? "")
        return "tmp-" + String(seed.hashValue)
    }
}

extension CayComment: Identifiable {}

extension CayComment: Hashable {
    static func == (lhs: CayComment, rhs: CayComment) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct CayCommentPage: Equatable {
    var comments: [CayComment] = []
    var total: Int? = nil
    var hasMore: Bool? = nil
    var isEnd: Bool? = nil
    var cursor: String? = nil

    /// 分页判定顺序（§14.8）：hasMore → !isEnd → 条数×page<total → 本页非空。
    func hasMore(page: Int) -> Bool {
        if let hasMore { return hasMore }
        if let isEnd { return !isEnd }
        if let total, total > 0 { return comments.count * page < total }
        return !comments.isEmpty
    }
}

struct CayParagraphCount: Equatable {
    var paragraph: Int
    var count: Int
    var hot: Bool
    var key: String?
}

struct CayHotComment: Equatable {
    var paragraph: Int
    var comment: CayComment
}

struct CayAuthorNote: Equatable {
    var text: String
    var time: Int
    var timeText: String
    var images: [String]
    var user: String
    var avatar: String
}

struct CayChapterInteractions: Equatable {
    var paragraphCounts: [CayParagraphCount] = []
    var titleParagraph: Int? = nil
    var hotComments: [CayHotComment] = []
    var chapterComments: CayCommentPage? = nil
    var authorNote: CayAuthorNote? = nil
    var authorNoteComments: CayCommentPage? = nil
    var hasParagraphCounts: Bool = false
    var hasHot: Bool = false
    var hasChapter: Bool = false
    var hasAuthorNote: Bool = false
    var hasAuthorNoteComments: Bool = false
}

/// 正文操作结果（§14.2）：title/paragraphs 或 text；另有 authorNote 文本、媒体字段。
struct CayContentResult: Equatable {
    var title: String?
    var text: String = ""
    var paragraphs: [CayParagraph] = []
    var hasExplicitParagraphs: Bool = false
    var authorNote: [String: CayJSON]? = nil
    var audio: String? = nil
    var audioHeaders: [String: String] = [:]
    var video: String? = nil
    var videoHeaders: [String: String] = [:]
    var danmaku: String? = nil
}

struct CayParagraph: Equatable {
    var text: String?
    var image: String?
}
