import CryptoKit
import Foundation
import UIKit

/// 五期：书源独立模块（.cay）。
///
/// 模块独立于书源、只挂本地书源（后端 / 本地文件书不挂）；改模块只升模块
/// 自己的 revision，不动书源 version。存储在
/// Application Support/PanghuReader/SourceModules/modules.json（原子写，
/// 损坏时把坏文件备份为 modules-corrupt-<时间戳>.json 后回退空列表）。
///
/// .cay 格式（单对象或数组，导入上限 2MB）：
/// {
///   "id": "my-module",            // 必填，不含 "/"，同源（同一 sourceId 范围）内唯一
///   "title": "我的模块",           // 必填
///   "sourceId": "https://…",      // 可选，限定只挂这个本地书源（bookSourceUrl）；不填挂全部本地书源
///   "enabled": true,              // 可选，默认 true
///   "icon": "puzzlepiece",        // 可选，SF Symbol 名
///   "description": "…", "version": "1.0",
///   "script": "function fixContent(ctx) { return ctx.result.replace(/广告/g, ''); }",
///   "transforms": { "content": "fixContent", "detail": "…", "toc": "…",
///                   "search": "…", "explore": "…" },
///   "detailSections": [ 板块… 或 { "call": "函数名" } ],
///   "pages":   [ { "id": "p1", "title": "…", "requiresBook": false,
///                  "sections": [板块…] } 或 { …, "call": "函数名" } ],
///   "actions": [ { "id": "a1", "title": "…", "call": "函数名",
///                  "requiresBook": true, "confirmation": "确定吗？" } ]
/// }
///
/// 板块（detailSections / pages.sections 共用）：
/// { "id", "title", "text", "media", "images": [url], "video": url|[url],
///   "audio": url|[url], "rows": [{ "title", "value", "url", "page" }],
///   "books": [{ "name", "author", "coverUrl", "bookUrl", "tocUrl", … }],
///   "page": { "moduleID", "pageID" } 或 "moduleID/pageID",
///   "url": "https://…", "enabled": true, "call": "脚本生成函数名" }
///
/// 脚本经 ScriptRuntime.evaluate(script:ctx:timeout:allowHTTP:store:) 执行：
/// script 是函数定义，宿主包一层函数体调用目标函数；cay.store 的 key 自动加
/// 模块命名空间前缀。ctx = { result, operation, module, book, cay }；
/// ctx.cay 是只读快照 { app: { info }, shelf: { list, get, contains } }
/// （全局 cay 是运行时对象，提供 cay.store / cay.http），
/// 脚本本身没有宿主写能力——写操作只能由动作脚本返回指令对象
/// { "message": "…", "commands": [ { "type": "shelf.add", "book": {…} },
///   { "type": "shelf.remove", "bookUrl": "…" },
///   { "type": "app.open", "url": "https://…" } / { "type": "app.open", "page": "shelf" },
///   { "type": "clipboard.writeText", "text": "…" } ] }，
/// 且只在用户点击动作时由原生层执行。

// MARK: - JSON 值（保留未知字段、脚本结果往返）

enum ModuleJSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ModuleJSONValue])
    case object([String: ModuleJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ModuleJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: ModuleJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "不支持的 JSON 值")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            // 整数别写成 1.0，导出文件更干净。
            if value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
                try container.encode(Int64(value))
            } else {
                try container.encode(value)
            }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// 转成 JSONSerialization / 脚本 ctx 用的 Foundation 对象。
    var foundationObject: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return value
        case .string(let value): return value
        case .array(let value): return value.map(\.foundationObject)
        case .object(let value): return value.mapValues(\.foundationObject)
        }
    }

    init(foundationObject value: Any) {
        switch value {
        case is NSNull:
            self = .null
        case let bool as Bool where !(value is NSNumber) || type(of: value) == type(of: NSNumber(value: true)):
            self = .bool(bool)
        case let number as NSNumber:
            // JSONSerialization 的布尔也是 NSNumber，靠 objCType 区分。
            if String(cString: number.objCType) == "c" {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        case let text as String:
            self = .string(text)
        case let array as [Any]:
            self = .array(array.map { ModuleJSONValue(foundationObject: $0) })
        case let dict as [String: Any]:
            self = .object(dict.mapValues { ModuleJSONValue(foundationObject: $0) })
        default:
            self = .string(String(describing: value))
        }
    }
}

// MARK: - 操作

enum SourceModuleOperation: String, CaseIterable {
    case detail
    case content
    case toc
    case search
    case explore

    var displayName: String {
        switch self {
        case .detail: return "详情 detail"
        case .content: return "正文 content"
        case .toc: return "目录 toc"
        case .search: return "搜索 search"
        case .explore: return "发现 explore"
        }
    }

    /// 容忍别名：info/bookInfo→detail，chapters→toc。
    static func normalized(_ raw: String) -> SourceModuleOperation? {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "detail", "info", "bookinfo", "book_info": return .detail
        case "content", "chaptercontent": return .content
        case "toc", "chapters", "chapterlist": return .toc
        case "search": return .search
        case "explore", "discover": return .explore
        default: return nil
        }
    }
}

// MARK: - 板块 / 页面 / 动作模型

struct SourceModuleMedia: Codable, Hashable {
    var url: String
    var type: String = ""       // image / video / audio，空则按扩展名猜
    var poster: String = ""
    var title: String = ""

    enum CodingKeys: String, CodingKey { case url, type, poster, title }

    init(url: String, type: String = "", poster: String = "", title: String = "") {
        self.url = url
        self.type = type
        self.poster = poster
        self.title = title
    }

    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            self.init(url: text)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            url: try container.decodeIfPresent(String.self, forKey: .url) ?? "",
            type: try container.decodeIfPresent(String.self, forKey: .type) ?? "",
            poster: try container.decodeIfPresent(String.self, forKey: .poster) ?? "",
            title: try container.decodeIfPresent(String.self, forKey: .title) ?? "")
    }

    func encode(to encoder: Encoder) throws {
        if type.isEmpty, poster.isEmpty, title.isEmpty {
            var container = encoder.singleValueContainer()
            try container.encode(url)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        if !type.isEmpty { try container.encode(type, forKey: .type) }
        if !poster.isEmpty { try container.encode(poster, forKey: .poster) }
        if !title.isEmpty { try container.encode(title, forKey: .title) }
    }

    var resolvedType: String {
        let declared = type.lowercased()
        if ["image", "video", "audio"].contains(declared) { return declared }
        let ext = (URL(string: url)?.pathExtension ?? "").lowercased()
        if ["mp4", "mov", "m4v", "webm"].contains(ext) { return "video" }
        if ["mp3", "m4a", "aac", "wav", "ogg", "flac"].contains(ext) { return "audio" }
        return "image"
    }
}

/// 板块 / 行里的页面链接：指向某模块的某个自定义页面。
struct SourceModulePageRef: Codable, Hashable {
    var moduleID: String
    var pageID: String
    /// 打开页面时带上的书（requiresBook 页面用）；不进 .cay 序列化。
    var book: OfflineSearchBook? = nil

    enum CodingKeys: String, CodingKey { case moduleID, pageID }

    init(moduleID: String, pageID: String, book: OfflineSearchBook? = nil) {
        self.moduleID = moduleID
        self.pageID = pageID
        self.book = book
    }

    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            // "moduleID/pageID" 或只有 "pageID"（同模块，moduleID 留空待解析）。
            let parts = text.split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                moduleID = parts[0]
                pageID = parts[1]
            } else {
                moduleID = ""
                pageID = text
            }
            return
        }
        // 容忍 moduleId / module、pageId / page / id 等写法。
        let raw = try decoder.singleValueContainer().decode([String: ModuleJSONValue].self)
        func pick(_ keys: [String]) -> String {
            for key in keys {
                if case .string(let value)? = raw[key], !value.isEmpty { return value }
            }
            return ""
        }
        moduleID = pick(["moduleID", "moduleId", "module"])
        pageID = pick(["pageID", "pageId", "page", "id"])
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(moduleID, forKey: .moduleID)
        try container.encode(pageID, forKey: .pageID)
    }

    static func == (lhs: SourceModulePageRef, rhs: SourceModulePageRef) -> Bool {
        lhs.moduleID == rhs.moduleID && lhs.pageID == rhs.pageID
            && lhs.book?.bookUrl == rhs.book?.bookUrl
            && lhs.book?.sourceID == rhs.book?.sourceID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(moduleID)
        hasher.combine(pageID)
        hasher.combine(book?.bookUrl ?? "")
        hasher.combine(book?.sourceID ?? "")
    }
}

struct SourceModuleRow: Codable, Hashable {
    var title: String = ""
    var value: String = ""
    var url: String = ""
    var page: SourceModulePageRef? = nil

    init(title: String = "", value: String = "", url: String = "",
         page: SourceModulePageRef? = nil) {
        self.title = title
        self.value = value
        self.url = url
        self.page = page
    }

    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            self.init(title: text)
            return
        }
        let raw = try decoder.singleValueContainer().decode([String: ModuleJSONValue].self)
        func pick(_ keys: [String]) -> String {
            for key in keys {
                if case .string(let value)? = raw[key], !value.isEmpty { return value }
                if case .number(let value)? = raw[key] { return Self.numberText(value) }
            }
            return ""
        }
        var pageRef: SourceModulePageRef? = nil
        if let pageValue = raw["page"],
           let data = try? JSONEncoder().encode(pageValue) {
            pageRef = try? JSONDecoder().decode(SourceModulePageRef.self, from: data)
        }
        self.init(title: pick(["title", "label", "name", "key"]),
                  value: pick(["value", "text", "subtitle", "desc"]),
                  url: pick(["url", "link"]),
                  page: pageRef)
    }

    func encode(to encoder: Encoder) throws {
        var dict: [String: ModuleJSONValue] = [:]
        if !title.isEmpty { dict["title"] = .string(title) }
        if !value.isEmpty { dict["value"] = .string(value) }
        if !url.isEmpty { dict["url"] = .string(url) }
        if let page, let data = try? JSONEncoder().encode(page),
           let value = try? JSONDecoder().decode(ModuleJSONValue.self, from: data) {
            dict["page"] = value
        }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }

    static func numberText(_ value: Double) -> String {
        value == value.rounded() ? String(Int64(value)) : String(value)
    }
}

struct SourceModuleBookRef: Codable, Hashable {
    var name: String = ""
    var author: String = ""
    var bookUrl: String = ""
    var tocUrl: String = ""
    var coverUrl: String = ""
    var intro: String = ""
    var kind: String = ""
    var lastChapter: String = ""
    var sourceId: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: ModuleJSONValue].self)
        func pick(_ keys: [String]) -> String {
            for key in keys {
                if case .string(let value)? = raw[key], !value.isEmpty { return value }
            }
            return ""
        }
        name = pick(["name", "bookName", "title"])
        author = pick(["author", "authorName"])
        bookUrl = pick(["bookUrl", "url"])
        tocUrl = pick(["tocUrl", "toc"])
        coverUrl = pick(["coverUrl", "cover", "img"])
        intro = pick(["intro", "desc", "description"])
        kind = pick(["kind", "category", "class"])
        lastChapter = pick(["lastChapter", "latestChapter", "latestChapterTitle"])
        sourceId = pick(["sourceId", "sourceID", "origin"])
    }

    func encode(to encoder: Encoder) throws {
        var dict: [String: ModuleJSONValue] = [:]
        if !name.isEmpty { dict["name"] = .string(name) }
        if !author.isEmpty { dict["author"] = .string(author) }
        if !bookUrl.isEmpty { dict["bookUrl"] = .string(bookUrl) }
        if !tocUrl.isEmpty { dict["tocUrl"] = .string(tocUrl) }
        if !coverUrl.isEmpty { dict["coverUrl"] = .string(coverUrl) }
        if !intro.isEmpty { dict["intro"] = .string(intro) }
        if !kind.isEmpty { dict["kind"] = .string(kind) }
        if !lastChapter.isEmpty { dict["lastChapter"] = .string(lastChapter) }
        if !sourceId.isEmpty { dict["sourceId"] = .string(sourceId) }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

/// 详情板块 / 页面板块。call 非空时由脚本生成（返回板块对象或数组）。
struct SourceModuleSection: Codable, Hashable {
    var id: String = ""
    var title: String = ""
    var text: String = ""
    var media: [SourceModuleMedia] = []
    var images: [String] = []
    var videos: [SourceModuleMedia] = []
    var audios: [SourceModuleMedia] = []
    var rows: [SourceModuleRow] = []
    var books: [SourceModuleBookRef] = []
    var page: SourceModulePageRef? = nil
    var url: String = ""
    var enabled: Bool = true
    var call: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: ModuleJSONValue].self)
        func text(_ keys: [String]) -> String {
            for key in keys {
                if case .string(let value)? = raw[key] { return value }
                if case .number(let value)? = raw[key] { return SourceModuleRow.numberText(value) }
            }
            return ""
        }
        func decodeValue<T: Decodable>(_ type: T.Type, _ value: ModuleJSONValue?) -> T? {
            guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        func mediaList(_ key: String) -> [SourceModuleMedia] {
            guard let value = raw[key] else { return [] }
            if let list = decodeValue([SourceModuleMedia].self, value) { return list }
            if let single = decodeValue(SourceModuleMedia.self, value) { return [single] }
            return []
        }
        id = text(["id"])
        title = text(["title", "name"])
        self.text = text(["text", "content", "desc", "description"])
        media = mediaList("media")
        if let list = decodeValue([String].self, raw["images"]) {
            images = list
        } else if case .string(let single)? = raw["images"] {
            images = [single]
        } else if case .string(let single)? = raw["image"] {
            images = [single]
        }
        videos = mediaList("video") + mediaList("videos")
        audios = mediaList("audio") + mediaList("audios")
        rows = decodeValue([SourceModuleRow].self, raw["rows"]) ?? []
        books = decodeValue([SourceModuleBookRef].self, raw["books"]) ?? []
        page = decodeValue(SourceModulePageRef.self, raw["page"])
        url = text(["url", "link"])
        if case .bool(let flag)? = raw["enabled"] { enabled = flag }
        call = text(["call", "operation", "script"])
    }

    func encode(to encoder: Encoder) throws {
        var dict: [String: ModuleJSONValue] = [:]
        func put(_ key: String, _ value: String) {
            if !value.isEmpty { dict[key] = .string(value) }
        }
        func putEncoded<T: Encodable>(_ key: String, _ value: T) {
            if let data = try? JSONEncoder().encode(value),
               let decoded = try? JSONDecoder().decode(ModuleJSONValue.self, from: data) {
                dict[key] = decoded
            }
        }
        put("id", id)
        put("title", title)
        put("text", text)
        if !media.isEmpty { putEncoded("media", media) }
        if !images.isEmpty { dict["images"] = .array(images.map { .string($0) }) }
        if !videos.isEmpty { putEncoded("video", videos) }
        if !audios.isEmpty { putEncoded("audio", audios) }
        if !rows.isEmpty { putEncoded("rows", rows) }
        if !books.isEmpty { putEncoded("books", books) }
        if let page { putEncoded("page", page) }
        put("url", url)
        if !enabled { dict["enabled"] = .bool(false) }
        put("call", call)
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }

    var isEmptyContent: Bool {
        title.isEmpty && text.isEmpty && media.isEmpty && images.isEmpty
            && videos.isEmpty && audios.isEmpty && rows.isEmpty && books.isEmpty
            && page == nil && url.isEmpty
    }
}

struct SourceModulePage: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var icon: String = ""
    var requiresBook: Bool = false
    var sections: [SourceModuleSection] = []
    /// 脚本生成板块的函数名（call / operation 两种写法都认）。
    var call: String = ""

    init(id: String, title: String, icon: String = "", requiresBook: Bool = false,
         sections: [SourceModuleSection] = [], call: String = "") {
        self.id = id
        self.title = title
        self.icon = icon
        self.requiresBook = requiresBook
        self.sections = sections
        self.call = call
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: ModuleJSONValue].self)
        func text(_ keys: [String]) -> String {
            for key in keys {
                if case .string(let value)? = raw[key] { return value }
            }
            return ""
        }
        id = text(["id"])
        title = text(["title", "name"])
        icon = text(["icon"])
        if case .bool(let flag)? = raw["requiresBook"] { requiresBook = flag }
        if let value = raw["sections"],
           let data = try? JSONEncoder().encode(value),
           let list = try? JSONDecoder().decode([SourceModuleSection].self, from: data) {
            sections = list
        }
        call = text(["call", "operation", "script"])
    }

    func encode(to encoder: Encoder) throws {
        var dict: [String: ModuleJSONValue] = ["id": .string(id), "title": .string(title)]
        if !icon.isEmpty { dict["icon"] = .string(icon) }
        if requiresBook { dict["requiresBook"] = .bool(true) }
        if !sections.isEmpty,
           let data = try? JSONEncoder().encode(sections),
           let value = try? JSONDecoder().decode(ModuleJSONValue.self, from: data) {
            dict["sections"] = value
        }
        if !call.isEmpty { dict["call"] = .string(call) }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

struct SourceModuleAction: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var icon: String = ""
    var call: String
    var requiresBook: Bool = false
    /// 非空时点击先弹确认框，文案即此字符串。
    var confirmation: String = ""

    init(id: String, title: String, icon: String = "", call: String,
         requiresBook: Bool = false, confirmation: String = "") {
        self.id = id
        self.title = title
        self.icon = icon
        self.call = call
        self.requiresBook = requiresBook
        self.confirmation = confirmation
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: ModuleJSONValue].self)
        func text(_ keys: [String]) -> String {
            for key in keys {
                if case .string(let value)? = raw[key] { return value }
            }
            return ""
        }
        id = text(["id"])
        title = text(["title", "name"])
        icon = text(["icon"])
        call = text(["call", "operation", "script"])
        if case .bool(let flag)? = raw["requiresBook"] { requiresBook = flag }
        confirmation = text(["confirmation", "confirm"])
        if case .bool(true)? = raw["confirmation"], confirmation.isEmpty {
            confirmation = "确定执行「\(title)」吗？"
        }
    }

    func encode(to encoder: Encoder) throws {
        var dict: [String: ModuleJSONValue] = [
            "id": .string(id), "title": .string(title), "call": .string(call),
        ]
        if !icon.isEmpty { dict["icon"] = .string(icon) }
        if requiresBook { dict["requiresBook"] = .bool(true) }
        if !confirmation.isEmpty { dict["confirmation"] = .string(confirmation) }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }
}

// MARK: - 模块本体

struct SourceModule: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    /// 限定挂载的本地书源（bookSourceUrl）；nil/空 = 全部本地书源。
    var sourceId: String?
    var enabled: Bool = true
    var icon: String?
    var description: String?
    var version: String?
    /// 模块独立 revision：每次保存/导入替换递增，与书源 version 无关。
    var revision: Int = 1
    /// 函数定义（transforms / 板块 call / 页面 call / 动作 call 都引用这里的函数）。
    var script: String = ""
    /// operation → 函数名。
    var transforms: [String: String] = [:]
    var detailSections: [SourceModuleSection] = []
    var pages: [SourceModulePage] = []
    var actions: [SourceModuleAction] = []
    /// 未知字段原样保留，导出/MCP 往返不丢。
    var extra: [String: ModuleJSONValue] = [:]

    /// 同源唯一身份：sourceId 范围 + id。
    var scopeKey: String { (sourceId ?? "") + "|" + id }
    var identity: String { scopeKey }

    var displayIcon: String {
        let name = icon?.trimmingCharacters(in: .whitespaces) ?? ""
        if !name.isEmpty, UIImage(systemName: name) != nil { return name }
        return "puzzlepiece.extension"
    }

    func applies(toSourceID sourceID: String) -> Bool {
        guard enabled else { return false }
        let scope = sourceId?.trimmingCharacters(in: .whitespaces) ?? ""
        return scope.isEmpty || scope == sourceID
    }

    func transformFunction(for operation: SourceModuleOperation) -> String? {
        let name = transforms[operation.rawValue]?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? nil : name
    }

    private static let knownKeys: Set<String> = [
        "id", "title", "sourceId", "sourceID", "enabled", "icon", "description",
        "desc", "version", "revision", "script", "transforms", "detailSections",
        "pages", "actions",
    ]

    init(id: String, title: String, sourceId: String? = nil, enabled: Bool = true,
         icon: String? = nil, description: String? = nil, version: String? = nil,
         revision: Int = 1, script: String = "", transforms: [String: String] = [:],
         detailSections: [SourceModuleSection] = [], pages: [SourceModulePage] = [],
         actions: [SourceModuleAction] = [], extra: [String: ModuleJSONValue] = [:]) {
        self.id = id
        self.title = title
        self.sourceId = sourceId
        self.enabled = enabled
        self.icon = icon
        self.description = description
        self.version = version
        self.revision = revision
        self.script = script
        self.transforms = transforms
        self.detailSections = detailSections
        self.pages = pages
        self.actions = actions
        self.extra = extra
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: ModuleJSONValue].self)
        func text(_ keys: [String]) -> String {
            for key in keys {
                if case .string(let value)? = raw[key] { return value }
                if case .number(let value)? = raw[key] {
                    return SourceModuleRow.numberText(value)
                }
            }
            return ""
        }
        func decodeValue<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            guard let value = raw[key],
                  let data = try? JSONEncoder().encode(value) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        id = text(["id"]).trimmingCharacters(in: .whitespaces)
        title = text(["title", "name"]).trimmingCharacters(in: .whitespaces)
        let scope = text(["sourceId", "sourceID"]).trimmingCharacters(in: .whitespaces)
        sourceId = scope.isEmpty ? nil : scope
        if case .bool(let flag)? = raw["enabled"] { enabled = flag }
        let iconText = text(["icon"]).trimmingCharacters(in: .whitespaces)
        icon = iconText.isEmpty ? nil : iconText
        let desc = text(["description", "desc"])
        description = desc.isEmpty ? nil : desc
        let ver = text(["version"])
        version = ver.isEmpty ? nil : ver
        if case .number(let value)? = raw["revision"] { revision = max(1, Int(value)) }
        script = text(["script"])
        // transforms 值可写函数名字符串或 { "call": "函数名" }；键容忍别名。
        if case .object(let map)? = raw["transforms"] {
            for (key, value) in map {
                guard let operation = SourceModuleOperation.normalized(key) else { continue }
                switch value {
                case .string(let name):
                    transforms[operation.rawValue] = name
                case .object(let dict):
                    if case .string(let name)? = dict["call"] {
                        transforms[operation.rawValue] = name
                    }
                default:
                    break
                }
            }
        }
        detailSections = decodeValue([SourceModuleSection].self, "detailSections") ?? []
        pages = decodeValue([SourceModulePage].self, "pages") ?? []
        actions = decodeValue([SourceModuleAction].self, "actions") ?? []
        extra = raw.filter { !Self.knownKeys.contains($0.key) }
    }

    func encode(to encoder: Encoder) throws {
        var dict = extra
        dict["id"] = .string(id)
        dict["title"] = .string(title)
        if let sourceId, !sourceId.isEmpty { dict["sourceId"] = .string(sourceId) }
        dict["enabled"] = .bool(enabled)
        if let icon, !icon.isEmpty { dict["icon"] = .string(icon) }
        if let description, !description.isEmpty { dict["description"] = .string(description) }
        if let version, !version.isEmpty { dict["version"] = .string(version) }
        dict["revision"] = .number(Double(revision))
        if !script.isEmpty { dict["script"] = .string(script) }
        if !transforms.isEmpty {
            dict["transforms"] = .object(transforms.mapValues { .string($0) })
        }
        func putEncoded<T: Encodable>(_ key: String, _ value: T) {
            if let data = try? JSONEncoder().encode(value),
               let decoded = try? JSONDecoder().decode(ModuleJSONValue.self, from: data) {
                dict[key] = decoded
            }
        }
        if !detailSections.isEmpty { putEncoded("detailSections", detailSections) }
        if !pages.isEmpty { putEncoded("pages", pages) }
        if !actions.isEmpty { putEncoded("actions", actions) }
        var container = encoder.singleValueContainer()
        try container.encode(dict)
    }

    /// 规范字典（MCP / 导出 / revision 哈希共用）。
    var jsonObject: [String: Any] {
        guard let data = try? JSONEncoder().encode(self),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return ["id": id, "title": title] }
        return dict
    }

    // MARK: 校验

    static func isValidFunctionName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(
            of: "^[A-Za-z_$][A-Za-z0-9_$]*$", options: .regularExpression) != nil
    }

    func validationErrors() -> [String] {
        var errors: [String] = []
        let label = title.isEmpty ? (id.isEmpty ? "未命名模块" : id) : title
        if id.isEmpty {
            errors.append("模块缺 id")
        } else if id.contains("/") {
            errors.append("模块「\(label)」的 id 不能含 /")
        } else if id.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            errors.append("模块「\(label)」的 id 不能含空白")
        }
        if title.isEmpty { errors.append("模块「\(id)」缺 title") }
        if let icon, !icon.isEmpty, UIImage(systemName: icon) == nil {
            errors.append("模块「\(label)」的 icon 不是有效的 SF Symbol：\(icon)")
        }
        for (operation, function) in transforms {
            if SourceModuleOperation.normalized(operation) == nil {
                errors.append("模块「\(label)」的 transforms 有未知 operation：\(operation)")
            }
            if !Self.isValidFunctionName(function) {
                errors.append("模块「\(label)」的 transforms.\(operation) 不是合法函数名：\(function)")
            }
        }
        func checkIDs(_ kind: String, _ ids: [String]) {
            var seen = Set<String>()
            for itemID in ids {
                if itemID.isEmpty {
                    errors.append("模块「\(label)」有\(kind)缺 id")
                } else if itemID.contains("/") {
                    errors.append("模块「\(label)」的\(kind) id 不能含 /：\(itemID)")
                } else if !seen.insert(itemID).inserted {
                    errors.append("模块「\(label)」的\(kind) id 重复：\(itemID)")
                }
            }
        }
        checkIDs("页面", pages.map(\.id))
        checkIDs("动作", actions.map(\.id))
        checkIDs("详情板块", detailSections.map(\.id).filter { !$0.isEmpty })
        for page in pages where !page.call.isEmpty && !Self.isValidFunctionName(page.call) {
            errors.append("模块「\(label)」页面「\(page.title)」的 call 不是合法函数名")
        }
        for action in actions {
            if action.title.isEmpty {
                errors.append("模块「\(label)」有动作缺 title")
            }
            if !Self.isValidFunctionName(action.call) {
                errors.append("模块「\(label)」动作「\(action.title)」的 call 不是合法函数名")
            }
        }
        for section in detailSections
        where !section.call.isEmpty && !Self.isValidFunctionName(section.call) {
            errors.append("模块「\(label)」详情板块的 call 不是合法函数名")
        }
        let needsScript = !transforms.isEmpty || !actions.isEmpty
            || pages.contains { !$0.call.isEmpty }
            || detailSections.contains { !$0.call.isEmpty }
        if needsScript, script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("模块「\(label)」引用了脚本函数但 script 为空")
        }
        return errors
    }

    /// 一批模块的整体校验：逐个校验 + 同源 id 唯一。
    static func validationErrors(for modules: [SourceModule]) -> [String] {
        var errors = modules.flatMap { $0.validationErrors() }
        var seen = Set<String>()
        for module in modules where !seen.insert(module.scopeKey).inserted {
            errors.append("同源模块 id 重复：\(module.id)"
                + (module.sourceId.map { "（sourceId \($0)）" } ?? ""))
        }
        return errors
    }
}

enum SourceModuleError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

// MARK: - 存储

@MainActor
final class SourceModuleStore: ObservableObject {
    static let shared = SourceModuleStore()

    /// 导入上限 2MB。
    static let maxImportBytes = 2 * 1024 * 1024

    @Published private(set) var modules: [SourceModule] = []
    /// 最近一次 transform 失败（已回退原结果）；详情页/管理页展示用。
    @Published var lastTransformError: String?

    private var folder: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("PanghuReader/SourceModules", isDirectory: true)
    }
    private var fileURL: URL { folder.appendingPathComponent("modules.json") }

    private init() {
        load()
    }

    private func load() {
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return }
        if let list = try? JSONDecoder().decode([SourceModule].self, from: data) {
            modules = list
            return
        }
        // 损坏：坏文件改名备份，回退空列表，不白屏不崩。
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = folder.appendingPathComponent("modules-corrupt-\(stamp).json")
        try? FileManager.default.moveItem(at: fileURL, to: backup)
        modules = []
        Diagnostics.shared.record("模块", "modules.json 损坏，已备份为 \(backup.lastPathComponent) 并回退为空")
    }

    private func save() {
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(modules) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// 列表 revision（规范 JSON 的 SHA-256 前 16 位，MCP 防覆盖用）。
    var listRevision: String {
        let items = modules.map(\.jsonObject)
        let data = (try? JSONSerialization.data(
            withJSONObject: items, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    func applicableModules(sourceID: String) -> [SourceModule] {
        modules.filter { $0.applies(toSourceID: sourceID) }
    }

    /// 页面链接解析：优先同源范围精确匹配，其次任意同 id（页面链接只带 moduleID）。
    func module(id: String, sourceID: String?, enabledOnly: Bool = true) -> SourceModule? {
        let pool = enabledOnly ? modules.filter(\.enabled) : modules
        if let sourceID,
           let exact = pool.first(where: { $0.id == id && $0.sourceId == sourceID }) {
            return exact
        }
        if let unscoped = pool.first(where: { $0.id == id && ($0.sourceId ?? "").isEmpty }) {
            return unscoped
        }
        return pool.first { $0.id == id }
    }

    func module(scopeKey: String) -> SourceModule? {
        modules.first { $0.scopeKey == scopeKey }
    }

    // MARK: 增删改排

    /// 新建或替换（同身份替换保留位置；preserveEnabled 时保留原启用状态）。
    /// 替换时 revision 在旧值上递增。返回是否替换了已有模块。
    @discardableResult
    func upsert(_ module: SourceModule, preserveEnabled: Bool = false) -> Bool {
        var incoming = module
        if let index = modules.firstIndex(where: { $0.scopeKey == module.scopeKey }) {
            if preserveEnabled { incoming.enabled = modules[index].enabled }
            incoming.revision = modules[index].revision + 1
            modules[index] = incoming
            save()
            return true
        }
        incoming.revision = max(1, module.revision)
        modules.append(incoming)
        save()
        return false
    }

    /// 导入一批：同 ID（同源范围）替换保留位置与启用状态，其余追加。
    func importModules(_ incoming: [SourceModule]) -> (added: Int, replaced: Int) {
        var added = 0
        var replaced = 0
        for module in incoming {
            if upsert(module, preserveEnabled: true) {
                replaced += 1
            } else {
                added += 1
            }
        }
        return (added, replaced)
    }

    func delete(scopeKey: String) {
        modules.removeAll { $0.scopeKey == scopeKey }
        save()
    }

    func setEnabled(scopeKey: String, enabled: Bool) {
        guard let index = modules.firstIndex(where: { $0.scopeKey == scopeKey }) else { return }
        modules[index].enabled = enabled
        save()
    }

    func move(fromOffsets: IndexSet, toOffset: Int) {
        modules.move(fromOffsets: fromOffsets, toOffset: toOffset)
        save()
    }

    /// 全量替换（备份恢复 / MCP modules_put）：内容变了的模块 revision 递增，
    /// 没变的保留原 revision；顺序以传入为准。
    func replaceAll(_ incoming: [SourceModule]) {
        let old = Dictionary(modules.map { ($0.scopeKey, $0) },
                             uniquingKeysWith: { first, _ in first })
        modules = incoming.map { module in
            var copy = module
            if let previous = old[module.scopeKey] {
                var a = previous
                var b = module
                a.revision = 0
                b.revision = 0
                copy.revision = a == b
                    ? max(previous.revision, module.revision)
                    : previous.revision + 1
            } else {
                copy.revision = max(1, module.revision)
            }
            return copy
        }
        save()
    }

    /// 清私有数据连带：删全部模块与落盘文件。
    /// （脚本私有 store 按命名空间隔离，随模块一起失效；当前无全局清私有数据入口接它。）
    func clearAllPrivateData() {
        modules = []
        lastTransformError = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: 导入导出

    /// 解析 .cay 数据：单对象、数组或 { "modules": [...] }，≤2MB，全量校验后才返回。
    static func parseImport(_ data: Data) throws -> [SourceModule] {
        guard data.count <= maxImportBytes else {
            throw SourceModuleError.message(
                "模块文件超过 2MB（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))）")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw SourceModuleError.message("不是有效的 JSON：\(error.localizedDescription)")
        }
        let list: [Any]
        if let array = object as? [Any] {
            list = array
        } else if let dict = object as? [String: Any] {
            if let array = dict["modules"] as? [Any] {
                list = array
            } else {
                list = [dict]
            }
        } else {
            throw SourceModuleError.message("模块文件应是对象或对象数组")
        }
        guard !list.isEmpty else {
            throw SourceModuleError.message("文件里没有模块")
        }
        let normalized = try JSONSerialization.data(withJSONObject: list)
        let modules: [SourceModule]
        do {
            modules = try JSONDecoder().decode([SourceModule].self, from: normalized)
        } catch {
            throw SourceModuleError.message("模块格式不对：\(error.localizedDescription)")
        }
        let errors = SourceModule.validationErrors(for: modules)
        if let first = errors.first {
            throw SourceModuleError.message(first)
        }
        return modules
    }

    func exportData(modules exportModules: [SourceModule]? = nil) -> Data {
        let list = exportModules ?? modules
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // 单个模块导出单对象，多个导出数组（与导入两种形态对应）。
        if list.count == 1, let data = try? encoder.encode(list[0]) { return data }
        return (try? encoder.encode(list)) ?? Data("[]".utf8)
    }

    /// 恢复书源自带模块：书源 JSON 的 modules 字段（若有）复制进模块库，
    /// sourceId 缺省时限定为该书源；同 ID 替换保留位置与启用。
    func restoreBundledModules() -> (imported: Int, sources: Int) {
        var imported = 0
        var sourceCount = 0
        for source in OfflineSourceStore.shared.sources {
            guard let data = source.rawJSON.data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let rawModules = dict["modules"] as? [Any], !rawModules.isEmpty,
                  let normalized = try? JSONSerialization.data(withJSONObject: rawModules),
                  var bundled = try? JSONDecoder().decode([SourceModule].self, from: normalized)
            else { continue }
            bundled = bundled.filter { $0.validationErrors().isEmpty }
            guard !bundled.isEmpty else { continue }
            for index in bundled.indices where (bundled[index].sourceId ?? "").isEmpty {
                bundled[index].sourceId = source.bookSourceUrl
            }
            _ = importModules(bundled)
            imported += bundled.count
            sourceCount += 1
        }
        return (imported, sourceCount)
    }
}

// MARK: - 已解析板块（带归属模块，UI 渲染用）

struct ResolvedSourceModuleSection: Identifiable, Hashable {
    var moduleScopeKey: String
    var moduleID: String
    var moduleTitle: String
    var section: SourceModuleSection
    /// 板块 id 可能为空/重复，用序号兜底保证列表身份唯一。
    var ordinal: Int

    var id: String { "\(moduleScopeKey)#\(ordinal)#\(section.id)" }
}

struct SourceModuleActionOutcome {
    var message: String?
    /// 成功后调用方应刷新（详情板块/书籍信息）。
    var refresh: Bool = true
    /// app.open 指令指向模块页面时，交给调用方导航。
    var openedPage: SourceModulePageRef?
}

// MARK: - 引擎

/// 模块脚本执行与结果合并。全部 @MainActor：书架快照、指令执行都碰 UI 状态。
@MainActor
enum SourceModuleEngine {

    // MARK: ctx 构建

    static func bookObject(_ book: OfflineSearchBook) -> [String: Any] {
        [
            "name": book.name, "author": book.author, "bookUrl": book.bookUrl,
            "tocUrl": book.tocUrl, "coverUrl": book.coverUrl, "intro": book.intro,
            "kind": book.kind, "lastChapter": book.lastChapter,
            "sourceId": book.sourceID, "sourceName": book.sourceName,
            "mediaType": book.mediaType,
        ]
    }

    /// 只读宿主快照：cay.app.info / cay.shelf.list / get / contains。
    /// 是数据不是函数——脚本拿不到宿主能力，写操作只能返回指令对象。
    static func hostSnapshot(book: OfflineSearchBook?) -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        let shelf = LocalSourceShelf.shared
        let list: [[String: Any]] = shelf.books.prefix(200).map { item in
            [
                "name": item.name, "author": item.author, "bookUrl": item.bookUrl,
                "tocUrl": item.tocUrl, "coverUrl": item.coverUrl,
                "sourceId": item.sourceID, "sourceName": item.sourceName,
                "group": item.group ?? "", "progressIndex": item.progressIndex,
                "chapterCount": item.chapterCount,
            ]
        }
        var shelfObject: [String: Any] = ["list": list, "count": shelf.books.count]
        if let book {
            shelfObject["contains"] = shelf.contains(book.bookUrl)
            if let found = shelf.book(byUrl: book.bookUrl) {
                shelfObject["get"] = [
                    "name": found.name, "author": found.author,
                    "bookUrl": found.bookUrl, "tocUrl": found.tocUrl,
                    "coverUrl": found.coverUrl, "sourceId": found.sourceID,
                    "sourceName": found.sourceName, "group": found.group ?? "",
                    "progressIndex": found.progressIndex,
                    "chapterCount": found.chapterCount,
                ] as [String: Any]
            } else {
                shelfObject["get"] = NSNull()
            }
        } else {
            shelfObject["contains"] = false
            shelfObject["get"] = NSNull()
        }
        return [
            "app": [
                "info": [
                    "name": "胖虎阅读",
                    "version": info["CFBundleShortVersionString"] as? String ?? "",
                    "build": info["CFBundleVersion"] as? String ?? "",
                    "platform": "ios",
                ] as [String: Any],
            ] as [String: Any],
            "shelf": shelfObject,
        ]
    }

    static func makeContext(module: SourceModule, operation: String,
                            book: OfflineSearchBook?, result: Any?,
                            extra: [String: Any] = [:]) -> [String: Any] {
        var ctx: [String: Any] = [
            "operation": operation,
            "module": [
                "id": module.id, "title": module.title,
                "sourceId": module.sourceId ?? "", "revision": module.revision,
            ] as [String: Any],
            "book": book.map { bookObject($0) as Any } ?? NSNull(),
            "cay": hostSnapshot(book: book),
        ]
        if let result { ctx["result"] = result }
        for (key, value) in extra { ctx[key] = value }
        return ctx
    }

    /// 跑模块脚本里的一个函数。script 是函数定义，宿主包一层函数体再调用
    /// （ScriptRuntime 的形态判定对「多函数定义 + 调用」会误判为表达式，
    /// 必须自带 var/return 走函数体路径）。
    /// cay.store 的 key 自动加模块命名空间前缀，模块间互不可见；
    /// ctx.cay 是只读宿主快照，全局 cay 是运行时（store/http）。
    /// ScriptRuntime.evaluate 是同步阻塞（信号量等超时），挪到后台队列跑，
    /// 不卡主线程。
    static func runFunction(module: SourceModule, function: String,
                            ctx: [String: Any], timeout: TimeInterval = 10) async throws -> Any? {
        guard SourceModule.isValidFunctionName(function) else {
            throw SourceModuleError.message("函数名不合法：\(function)")
        }
        let prefix = "sourceModule:\(module.scopeKey):"
        let prefixLiteral = (try? JSONSerialization.data(withJSONObject: [prefix]))
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { String($0.dropFirst().dropLast()) } ?? "\"sourceModule:\""
        let script = """
        var __panghuModuleResult = (function(ctx) {
          (function() {
            var __get = cay.store.get, __set = cay.store.set;
            cay.store.get = function(k) { return __get(\(prefixLiteral) + k); };
            cay.store.set = function(k, v) { __set(\(prefixLiteral) + k, v); };
          })();
        \(module.script)
          ;
          return \(function)(ctx);
        })(ctx);
        return __panghuModuleResult;
        """
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try ScriptRuntime.evaluate(
                        script: script, ctx: ctx, timeout: timeout,
                        allowHTTP: true, store: [:])
                })
            }
        }
    }

    // MARK: transforms 后处理

    /// 本地书源 operation 成功出口的统一后处理：按模块顺序逐个跑，
    /// 任一失败标模块名、后续不跑、回退到链开始前的原结果（不白屏）。
    /// 返回 (结果, 错误文案?)；无适用模块时原样返回。
    static func applyTransforms(operation: SourceModuleOperation, sourceID: String,
                                book: OfflineSearchBook?, result: Any,
                                extra: [String: Any] = [:]) async -> (result: Any, error: String?) {
        let chain = SourceModuleStore.shared.applicableModules(sourceID: sourceID)
            .filter { $0.transformFunction(for: operation) != nil }
        guard !chain.isEmpty else { return (result, nil) }
        var current = result
        for module in chain {
            guard let function = module.transformFunction(for: operation) else { continue }
            do {
                let ctx = makeContext(module: module, operation: operation.rawValue,
                                      book: book, result: current, extra: extra)
                let output = try await runFunction(module: module, function: function, ctx: ctx)
                current = try merge(operation: operation, original: current, output: output)
            } catch {
                let message = "模块「\(module.title)」\(operation.rawValue) 处理失败，已回退原结果：\(error.localizedDescription)"
                SourceModuleStore.shared.lastTransformError = message
                Diagnostics.shared.record("模块", message)
                return (result, message)
            }
        }
        SourceModuleStore.shared.lastTransformError = nil
        return (current, nil)
    }

    private static let paginationKeys: Set<String> = [
        "page", "pageSize", "total", "totalPage", "totalPages", "hasMore",
        "nextPage", "count", "isLast", "lastPage",
    ]
    private static let listKeys = ["list", "books", "items", "data", "results", "chapters"]

    /// 单个模块输出与当前结果的合并口径：
    /// - 返回 null/undefined：不改。
    /// - detail：返回对象做部分字段合并，空串/null 清除该字段。
    /// - content：返回字符串替换正文；返回对象取 content/text/body。
    /// - 列表（toc/search/explore）：返回数组替换列表、保留原分页字段；
    ///   返回对象合并，缺失的分页字段从原结果补回。
    static func merge(operation: SourceModuleOperation, original: Any, output: Any?) throws -> Any {
        guard let output, !(output is NSNull) else { return original }
        switch operation {
        case .detail:
            guard var base = original as? [String: Any] else { return original }
            guard let patch = output as? [String: Any] else {
                throw SourceModuleError.message("detail 应返回对象（部分字段），实际是 \(typeName(output))")
            }
            for (key, value) in patch {
                if value is NSNull {
                    base.removeValue(forKey: key)
                } else if let text = value as? String, text.isEmpty {
                    base.removeValue(forKey: key)
                } else {
                    base[key] = value
                }
            }
            return base
        case .content:
            if let text = output as? String { return text }
            if let dict = output as? [String: Any] {
                for key in ["content", "text", "body"] {
                    if let text = dict[key] as? String { return text }
                }
                throw SourceModuleError.message("content 返回对象里没有 content/text 字符串")
            }
            throw SourceModuleError.message("content 应返回字符串或对象，实际是 \(typeName(output))")
        case .toc, .search, .explore:
            return try mergeList(original: original, output: output)
        }
    }

    private static func mergeList(original: Any, output: Any) throws -> Any {
        if let outputList = output as? [Any] {
            if var dict = original as? [String: Any] {
                // 保留分页字段，只换列表本体。
                let key = listKeys.first { dict[$0] is [Any] } ?? "list"
                dict[key] = outputList
                return dict
            }
            return outputList
        }
        if let outputDict = output as? [String: Any] {
            if var dict = original as? [String: Any] {
                for (key, value) in outputDict { dict[key] = value }
                for key in paginationKeys where outputDict[key] == nil {
                    if let kept = (original as? [String: Any])?[key] { dict[key] = kept }
                }
                return dict
            }
            // 原结果是数组、返回带列表的对象：取列表本体。
            for key in listKeys {
                if let list = outputDict[key] as? [Any] { return list }
            }
            throw SourceModuleError.message("列表应返回数组或带 list/books 的对象")
        }
        throw SourceModuleError.message("列表应返回数组或对象，实际是 \(typeName(output))")
    }

    private static func typeName(_ value: Any) -> String {
        switch value {
        case is String: return "字符串"
        case is [Any]: return "数组"
        case is [String: Any]: return "对象"
        case is NSNumber: return "数字"
        default: return String(describing: type(of: value))
        }
    }

    // MARK: 类型化出口（供 LocalReaderDataProvider / 详情页直接挂）

    /// 目录：result = [{index,title,url}]。变换后为空视为失败回退原目录。
    static func transformTOC(chapters: [OfflineChapter], sourceID: String,
                             book: OfflineSearchBook) async -> [OfflineChapter] {
        let input: [[String: Any]] = chapters.map {
            ["index": $0.index, "title": $0.title, "url": $0.url]
        }
        let (output, _) = await applyTransforms(
            operation: .toc, sourceID: sourceID, book: book, result: input)
        guard let list = listItems(output) else { return chapters }
        let mapped: [OfflineChapter] = list.enumerated().compactMap { offset, item in
            guard let dict = item as? [String: Any] else { return nil }
            let title = string(dict, ["title", "name"])
            let url = string(dict, ["url", "chapterUrl", "chapterId"])
            guard !url.isEmpty else { return nil }
            return OfflineChapter(
                index: offset,
                title: title.isEmpty ? "第 \(offset + 1) 章" : title,
                url: url)
        }
        guard !mapped.isEmpty else {
            let message = "模块 toc 处理后目录为空，已回退原目录"
            SourceModuleStore.shared.lastTransformError = message
            Diagnostics.shared.record("模块", message)
            return chapters
        }
        return mapped
    }

    /// 正文：result = 解析后的正文文本，ctx.raw 附带书源原始返回，
    /// ctx.chapter 附带章节信息。变换后为空回退原文。
    static func transformContent(text: String, raw: String, chapter: Chapter,
                                 sourceID: String,
                                 book: OfflineSearchBook) async -> String {
        let (output, _) = await applyTransforms(
            operation: .content, sourceID: sourceID, book: book, result: text,
            extra: [
                "raw": raw,
                "chapter": ["index": chapter.index, "title": chapter.title,
                            "url": chapter.url] as [String: Any],
            ])
        guard let transformed = output as? String, !transformed.isEmpty else {
            if (output as? String)?.isEmpty == true, !text.isEmpty {
                let message = "模块 content 处理后正文为空，已回退原文"
                SourceModuleStore.shared.lastTransformError = message
                Diagnostics.shared.record("模块", message)
            }
            return text
        }
        return transformed
    }

    /// 详情：info 字典部分合并（空串/null 清除字段）。
    static func transformDetail(info: [String: Any], sourceID: String,
                                book: OfflineSearchBook?) async -> [String: Any] {
        let (output, _) = await applyTransforms(
            operation: .detail, sourceID: sourceID, book: book, result: info)
        return (output as? [String: Any]) ?? info
    }

    /// 搜索/发现书单：result = 书籍对象数组；映射回 OfflineSearchBook 时
    /// sourceId 缺省沿用变换前同 bookUrl 的书、再缺省用当前书源。
    static func transformBookList(books: [OfflineSearchBook],
                                  operation: SourceModuleOperation,
                                  sourceID: String) async -> [OfflineSearchBook] {
        guard operation == .search || operation == .explore else { return books }
        let input = books.map { bookObject($0) }
        let (output, _) = await applyTransforms(
            operation: operation, sourceID: sourceID, book: nil, result: input)
        guard let list = listItems(output) else { return books }
        let byURL = Dictionary(books.map { ($0.bookUrl, $0) },
                               uniquingKeysWith: { first, _ in first })
        let sourceName = OfflineSourceStore.shared.sources
            .first { $0.id == sourceID }?.name ?? ""
        return list.compactMap { item in
            guard let dict = item as? [String: Any] else { return nil }
            let bookUrl = string(dict, ["bookUrl", "url"])
            let name = string(dict, ["name", "bookName", "title"])
            guard !bookUrl.isEmpty, !name.isEmpty else { return nil }
            let previous = byURL[bookUrl]
            let itemSourceID = string(dict, ["sourceId", "sourceID", "origin"])
            return OfflineSearchBook(
                name: name,
                author: string(dict, ["author", "authorName"]),
                bookUrl: bookUrl,
                tocUrl: string(dict, ["tocUrl", "toc"]),
                coverUrl: string(dict, ["coverUrl", "cover", "img"]),
                intro: string(dict, ["intro", "desc", "description"]),
                kind: string(dict, ["kind", "category", "class"]),
                lastChapter: string(dict, ["lastChapter", "latestChapter", "latestChapterTitle"]),
                sourceID: itemSourceID.isEmpty ? (previous?.sourceID ?? sourceID) : itemSourceID,
                sourceName: string(dict, ["sourceName"]).isEmpty
                    ? (previous?.sourceName ?? sourceName)
                    : string(dict, ["sourceName"]),
                referer: previous?.referer ?? "",
                mediaType: previous?.mediaType ?? 0)
        }
    }

    static func listItems(_ value: Any) -> [Any]? {
        if let list = value as? [Any] { return list }
        if let dict = value as? [String: Any] {
            for key in listKeys {
                if let list = dict[key] as? [Any] { return list }
            }
        }
        return nil
    }

    static func string(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            if let value = dict[key] as? NSNumber { return value.stringValue }
        }
        return ""
    }

    // MARK: 详情板块（静态 + 脚本生成，随模块启停与排序）

    static func detailSections(sourceID: String,
                               book: OfflineSearchBook) async -> [ResolvedSourceModuleSection] {
        var resolved: [ResolvedSourceModuleSection] = []
        var ordinal = 0
        for module in SourceModuleStore.shared.applicableModules(sourceID: sourceID) {
            for section in module.detailSections where section.enabled {
                if section.call.isEmpty {
                    if !section.isEmptyContent {
                        resolved.append(ResolvedSourceModuleSection(
                            moduleScopeKey: module.scopeKey, moduleID: module.id,
                            moduleTitle: module.title, section: section, ordinal: ordinal))
                        ordinal += 1
                    }
                    continue
                }
                do {
                    let ctx = makeContext(module: module, operation: "detailSection",
                                          book: book, result: nil,
                                          extra: ["section": ["id": section.id,
                                                              "title": section.title]])
                    let output = try await runFunction(
                        module: module, function: section.call, ctx: ctx)
                    for generated in try parseSections(output) where generated.enabled {
                        var merged = generated
                        if merged.id.isEmpty { merged.id = section.id }
                        if merged.title.isEmpty { merged.title = section.title }
                        if !merged.isEmptyContent {
                            resolved.append(ResolvedSourceModuleSection(
                                moduleScopeKey: module.scopeKey, moduleID: module.id,
                                moduleTitle: module.title, section: merged, ordinal: ordinal))
                            ordinal += 1
                        }
                    }
                } catch {
                    // 失败标模块名、不白屏：出一个错误板块，其余模块照常。
                    var errorSection = SourceModuleSection()
                    errorSection.id = section.id
                    errorSection.title = section.title.isEmpty ? module.title : section.title
                    errorSection.text = "模块「\(module.title)」生成板块失败：\(error.localizedDescription)"
                    resolved.append(ResolvedSourceModuleSection(
                        moduleScopeKey: module.scopeKey, moduleID: module.id,
                        moduleTitle: module.title, section: errorSection, ordinal: ordinal))
                    ordinal += 1
                    Diagnostics.shared.record(
                        "模块", "模块「\(module.title)」详情板块生成失败：\(error.localizedDescription)")
                }
            }
        }
        return resolved
    }

    /// 脚本返回 → 板块数组：接受板块对象、数组、{sections:[...]}、字符串（当 text）。
    static func parseSections(_ output: Any?) throws -> [SourceModuleSection] {
        guard let output, !(output is NSNull) else { return [] }
        if let text = output as? String {
            var section = SourceModuleSection()
            section.text = text
            return [section]
        }
        let value: Any
        if let dict = output as? [String: Any], let sections = dict["sections"] {
            value = sections
        } else {
            value = output
        }
        let list = (value as? [Any]) ?? [value]
        let data = try JSONSerialization.data(withJSONObject: list)
        return try JSONDecoder().decode([SourceModuleSection].self, from: data)
    }

    // MARK: 自定义页面（不触发 transforms）

    static func loadPage(module: SourceModule, page: SourceModulePage,
                         book: OfflineSearchBook?) async throws -> [ResolvedSourceModuleSection] {
        let sections: [SourceModuleSection]
        if page.call.isEmpty {
            sections = page.sections
        } else {
            let ctx = makeContext(module: module, operation: "page", book: book,
                                  result: nil,
                                  extra: ["page": ["id": page.id, "title": page.title]])
            let output = try await runFunction(
                module: module, function: page.call, ctx: ctx, timeout: 15)
            sections = try parseSections(output)
        }
        return sections.enumerated().compactMap { offset, section in
            guard section.enabled, !section.isEmptyContent else { return nil }
            return ResolvedSourceModuleSection(
                moduleScopeKey: module.scopeKey, moduleID: module.id,
                moduleTitle: module.title, section: section, ordinal: offset)
        }
    }

    // MARK: 动作（原生按钮；写操作只在此处按指令对象执行）

    static func runAction(module: SourceModule, action: SourceModuleAction,
                          book: OfflineSearchBook?) async throws -> SourceModuleActionOutcome {
        let ctx = makeContext(module: module, operation: "action", book: book,
                              result: nil,
                              extra: ["action": ["id": action.id, "title": action.title]])
        let output = try await runFunction(
            module: module, function: action.call, ctx: ctx, timeout: 15)
        return try executeActionOutput(output, module: module, book: book)
    }

    /// 动作返回：字符串=提示；对象={message, commands:[...]} 或单个指令；
    /// 数组=指令数组。指令只认 shelf.add/remove、app.open、clipboard.writeText。
    static func executeActionOutput(_ output: Any?, module: SourceModule,
                                    book: OfflineSearchBook?) throws -> SourceModuleActionOutcome {
        var outcome = SourceModuleActionOutcome()
        guard let output, !(output is NSNull) else { return outcome }
        if let text = output as? String {
            outcome.message = text.isEmpty ? nil : text
            return outcome
        }
        var commands: [[String: Any]] = []
        if let dict = output as? [String: Any] {
            if let message = dict["message"] as? String, !message.isEmpty {
                outcome.message = message
            } else if let message = dict["text"] as? String, !message.isEmpty {
                outcome.message = message
            }
            if let list = dict["commands"] as? [[String: Any]] {
                commands = list
            } else if commandType(dict) != nil {
                commands = [dict]
            }
        } else if let list = output as? [[String: Any]] {
            commands = list
        } else {
            throw SourceModuleError.message("动作应返回字符串或指令对象，实际是 \(typeName(output))")
        }
        for command in commands {
            try executeCommand(command, module: module, book: book, outcome: &outcome)
        }
        return outcome
    }

    private static func commandType(_ dict: [String: Any]) -> String? {
        for key in ["type", "command", "action"] {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func executeCommand(_ command: [String: Any], module: SourceModule,
                                       book: OfflineSearchBook?,
                                       outcome: inout SourceModuleActionOutcome) throws {
        guard let type = commandType(command) else {
            throw SourceModuleError.message("指令缺 type")
        }
        switch type {
        case "shelf.add":
            let dict = (command["book"] as? [String: Any]) ?? command
            let bookUrl = string(dict, ["bookUrl", "url"]).isEmpty
                ? (book?.bookUrl ?? "") : string(dict, ["bookUrl", "url"])
            let name = string(dict, ["name", "bookName", "title"]).isEmpty
                ? (book?.name ?? "") : string(dict, ["name", "bookName", "title"])
            guard !bookUrl.isEmpty, !name.isEmpty else {
                throw SourceModuleError.message("shelf.add 缺书籍 bookUrl/name")
            }
            let sourceID = string(dict, ["sourceId", "sourceID", "origin"]).isEmpty
                ? (book?.sourceID ?? module.sourceId ?? "")
                : string(dict, ["sourceId", "sourceID", "origin"])
            guard !sourceID.isEmpty else {
                throw SourceModuleError.message("shelf.add 缺 sourceId（本地书源地址）")
            }
            let sourceName = string(dict, ["sourceName"]).isEmpty
                ? (OfflineSourceStore.shared.sources.first { $0.id == sourceID }?.name
                    ?? book?.sourceName ?? "")
                : string(dict, ["sourceName"])
            LocalSourceShelf.shared.add(OfflineSearchBook(
                name: name,
                author: string(dict, ["author"]),
                bookUrl: bookUrl,
                tocUrl: string(dict, ["tocUrl", "toc"]),
                coverUrl: string(dict, ["coverUrl", "cover", "img"]),
                intro: string(dict, ["intro", "desc"]),
                kind: string(dict, ["kind", "category"]),
                lastChapter: string(dict, ["lastChapter", "latestChapterTitle"]),
                sourceID: sourceID,
                sourceName: sourceName,
                referer: book?.referer ?? "",
                mediaType: book?.mediaType ?? 0))
            if outcome.message == nil { outcome.message = "已加入书架" }
        case "shelf.remove":
            let bookUrl = string(command, ["bookUrl", "url"]).isEmpty
                ? (book?.bookUrl ?? "") : string(command, ["bookUrl", "url"])
            guard !bookUrl.isEmpty,
                  let target = LocalSourceShelf.shared.book(byUrl: bookUrl) else {
                throw SourceModuleError.message("shelf.remove 找不到这本书")
            }
            LocalSourceShelf.shared.remove(target)
            if outcome.message == nil { outcome.message = "已从书架移除" }
        case "app.open":
            let moduleID = string(command, ["moduleID", "moduleId", "module"])
            let pageID = string(command, ["pageID", "pageId"])
            if !pageID.isEmpty {
                outcome.openedPage = SourceModulePageRef(
                    moduleID: moduleID.isEmpty ? module.id : moduleID,
                    pageID: pageID, book: book)
                return
            }
            let page = string(command, ["page"])
            if !page.isEmpty {
                let tabs = ["shelf": 0, "explore": 1, "stats": 2, "me": 3, "settings": 3]
                guard let tab = tabs[page] else {
                    throw SourceModuleError.message("app.open 不认识的页面：\(page)")
                }
                MCPNavigator.shared.openTab(tab)
                return
            }
            let urlText = string(command, ["url", "link"])
            guard let url = URL(string: urlText),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                throw SourceModuleError.message("app.open 只支持 http/https 地址")
            }
            UIApplication.shared.open(url)
        case "clipboard.writeText":
            let text = string(command, ["text", "value"])
            UIPasteboard.general.string = text
            if outcome.message == nil { outcome.message = "已复制" }
        default:
            throw SourceModuleError.message("不认识的指令：\(type)")
        }
    }

    // MARK: 编辑器测试运行（dryRun：只跑脚本看结果，不执行指令对象）

    static func dryRun(module: SourceModule, function: String,
                       sampleContext: [String: Any]) async throws -> String {
        var ctx = sampleContext
        if ctx["module"] == nil {
            ctx["module"] = ["id": module.id, "title": module.title,
                             "sourceId": module.sourceId ?? ""]
        }
        if ctx["cay"] == nil { ctx["cay"] = hostSnapshot(book: nil) }
        let output = try await runFunction(
            module: module, function: function, ctx: ctx, timeout: 15)
        guard let output, !(output is NSNull) else { return "（返回 null / 无返回值）" }
        if let text = output as? String { return text }
        if JSONSerialization.isValidJSONObject(output),
           let data = try? JSONSerialization.data(
               withJSONObject: output, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(describing: output)
    }

    /// 示例 ctx（编辑器测试运行预填）。
    static func sampleContext(operation: String) -> String {
        let result: Any
        switch SourceModuleOperation.normalized(operation) {
        case .content:
            result = "第一章 示例\n这是正文示例，含广告字样。"
        case .toc:
            result = [["index": 0, "title": "第一章", "url": "https://example.com/1"]]
        case .search, .explore:
            result = [["name": "示例书", "author": "作者",
                       "bookUrl": "https://example.com/book/1"]]
        default:
            result = ["name": "示例书", "author": "作者", "intro": "简介示例"]
        }
        let ctx: [String: Any] = [
            "result": result,
            "operation": operation,
            "book": ["name": "示例书", "author": "作者",
                     "bookUrl": "https://example.com/book/1"],
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: ctx, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
