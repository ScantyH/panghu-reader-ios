import Foundation

struct APIEnvelope<T: Decodable>: Decodable {
    let isSuccess: Bool?
    let errorMsg: String?
    let data: T?
}

struct APIError: LocalizedError {
    let message: String
    /// 失败时对应的 HTTP 状态码（无状态码的失败为 nil）。
    /// 回退逻辑靠它判断：新端点在老后端（2.0.15）上不存在会返回 404，
    /// 调用方据此走旧接口。
    let statusCode: Int?

    init(message: String, statusCode: Int? = nil) {
        self.message = message
        self.statusCode = statusCode
    }

    /// 新端点是否“不存在于老后端”（HTTP 404），调用方据此回退到旧接口。
    var isNotFound: Bool { statusCode == 404 }

    /// LocalizedError 必须显式给出 errorDescription，否则
    /// localizedDescription 只显示通用文案、具体原因全丢。
    var errorDescription: String? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let statusCode { return "请求失败（HTTP \(statusCode)）" }
        return "请求失败"
    }
}

/// POST /reader3/saveBookGroupIds 的返回：事务写完，moved 为成功移组的本数，
/// notFound 为书架上找不到的 bookUrl（调用方保留这些书的选择并提示）。
struct SaveBookGroupIdsResult: Decodable {
    var moved: Int = 0
    var notFound: [String] = []
    var groupId: Int = 0

    enum CodingKeys: String, CodingKey { case moved, notFound, groupId }

    // 合成 Decodable 不认属性默认值、缺键即抛错；后端可能不返回
    // 某些键，统一 decodeIfPresent 给默认值（下同）。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        moved = container.flexInt(.moved) ?? 0
        notFound = (try? container.decodeIfPresent([String].self, forKey: .notFound)) ?? []
        groupId = container.flexInt(.groupId) ?? 0
    }
}

/// POST /reader3/getBookSourceLite 的返回：与 getBookSourceList 同款元数据，
/// 不含 html；编辑书源仍走旧 getBookSource 拿全文。
struct BookSourceLite: Decodable {
    var bookSourceUrl: String = ""
    var bookSourceName: String = ""
    var bookSourceGroup: String?
    var bundle: String?
    var enabled: Bool = true
    // 注意：后端 liteSource 里 type 是字符串（"webview"/"rule"），不是数字，
    // 与 BookSourceRow 一致；写成 Int 会让整条解码失败。
    var type: String = "rule"
    var invalid: Bool = false
    var hasKey: Bool = false
    var keyHint: String?
    var keyCheck: BookSourceKeyCheck?
    var hasExplore: Bool = false
    var requiresKey: Bool = false

    enum CodingKeys: String, CodingKey {
        case bookSourceUrl, bookSourceName, bookSourceGroup, bundle, enabled
        case type, invalid, hasKey, keyHint, keyCheck, hasExplore, requiresKey
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookSourceUrl = container.flexString(.bookSourceUrl) ?? ""
        bookSourceName = container.flexString(.bookSourceName) ?? ""
        bookSourceGroup = container.flexString(.bookSourceGroup)
        bundle = container.flexString(.bundle)
        enabled = container.flexBool(.enabled) ?? true
        type = container.flexString(.type) ?? "rule"
        invalid = container.flexBool(.invalid) ?? false
        hasKey = container.flexBool(.hasKey) ?? false
        keyHint = container.flexString(.keyHint)
        keyCheck = try? container.decodeIfPresent(BookSourceKeyCheck.self, forKey: .keyCheck)
        hasExplore = container.flexBool(.hasExplore) ?? false
        requiresKey = container.flexBool(.requiresKey) ?? false
    }
}

/// POST /reader3/getBookSourceKey 的返回（2.0.18）：只回这一份书源的密钥。
/// hasKey 为 false 或 key 为空时 App 不写本地变量、不覆盖已有密钥。
struct BookSourceKeyResult: Decodable {
    var bookSourceUrl: String = ""
    var hasKey: Bool = false
    var key: String = ""

    enum CodingKeys: String, CodingKey { case bookSourceUrl, hasKey, key }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookSourceUrl = container.flexString(.bookSourceUrl) ?? ""
        hasKey = container.flexBool(.hasKey) ?? false
        key = container.flexString(.key) ?? ""
    }
}

/// 书源密钥检测结果（getBookSourceLite 里 keyCheck 的形态；
/// 后端 _keyCheck 是 {valid, message, checkedAt: 毫秒时间戳}）。
struct BookSourceKeyCheck: Decodable {
    var valid: Bool = false
    var message: String?
    var checkedAt: Int?

    enum CodingKeys: String, CodingKey { case valid, message, checkedAt }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        valid = container.flexBool(.valid) ?? false
        message = container.flexString(.message)
        checkedAt = container.flexInt(.checkedAt)
    }
}

/// POST /reader3/checkSourceKeys 的返回（新后端，分片/进度/取消）：
/// 同步跑完才返回；runId 由客户端生成传入，用于轮询进度与取消。
struct CheckSourceKeysResult: Decodable {
    var runId: String?
    var checked: Int = 0
    var cancelled: Bool = false
    var results: [CheckSourceKeyResult] = []

    enum CodingKeys: String, CodingKey { case runId, checked, cancelled, results }

    // 后端 2.0.20 实际只回 {checked, results}，不回 runId/cancelled；
    // 合成解码缺键即失败，密钥检测整单解码报错，故全部容缺。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runId = container.flexString(.runId)
        checked = container.flexInt(.checked) ?? 0
        cancelled = container.flexBool(.cancelled) ?? false
        results = (try? container.decodeIfPresent([CheckSourceKeyResult].self, forKey: .results)) ?? []
    }
}

struct CheckSourceKeyResult: Decodable {
    var bookSourceUrl: String = ""
    var valid: Bool = false
    var message: String?
    // 后端 _keyCheck.checkedAt 是毫秒时间戳（数字），不是字符串。
    var checkedAt: Int?

    enum CodingKeys: String, CodingKey { case bookSourceUrl, valid, message, checkedAt }

    // 后端缓存命中时展开 _keyCheck，该字段缺失时条目只有 bookSourceUrl。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookSourceUrl = container.flexString(.bookSourceUrl) ?? ""
        valid = container.flexBool(.valid) ?? false
        message = container.flexString(.message)
        checkedAt = container.flexInt(.checkedAt)
    }
}

/// GET /reader3/checkSourceKeysProgress?runId= 的返回。
struct CheckSourceKeysProgress: Decodable {
    var runId: String?
    var done: Int = 0
    var total: Int = 0
    var cancelled: Bool = false
    var finished: Bool = false

    enum CodingKeys: String, CodingKey { case runId, done, total, cancelled, finished }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runId = container.flexString(.runId)
        done = container.flexInt(.done) ?? 0
        total = container.flexInt(.total) ?? 0
        cancelled = container.flexBool(.cancelled) ?? false
        finished = container.flexBool(.finished) ?? false
    }
}

extension KeyedDecodingContainer {
    /// Double 转 Int 的安全入口：NaN/无穷直接视为无值，超大数钳制到 Int
    /// 范围内，避免异常书源/后端数据让解码过程 trap。
    static func safeInt(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        if value >= Double(Int.max) { return Int.max }
        if value <= Double(Int.min) { return Int.min }
        return Int(value)
    }

    /// Date 转毫秒时间戳的安全入口，远未来/远过去日期不溢出。
    static func safeMilliseconds(_ date: Date) -> Int? {
        safeInt(date.timeIntervalSince1970 * 1000)
    }

    /// 后端有些字段可能是数字也可能是字符串（历史数据），统一宽容解析。
    func flexInt(_ key: Key) -> Int? {
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return value }
        if let value = try? decodeIfPresent(Double.self, forKey: key) {
            return Self.safeInt(value)
        }
        if let value = try? decodeIfPresent(String.self, forKey: key) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let int = Int(trimmed) { return int }
            if let double = Double(trimmed) { return Self.safeInt(double) }
        }
        return nil
    }

    /// 布尔宽容解析：Bool / 数字（非 0 为真）/ 字符串（true/1/yes）都认，
    /// 旧后端不返回该字段时为 nil（调用方按 false/空处理，不造假）。
    func flexBool(_ key: Key) -> Bool? {
        if let value = try? decodeIfPresent(Bool.self, forKey: key) { return value }
        if let value = flexInt(key) { return value != 0 }
        if let value = try? decodeIfPresent(String.self, forKey: key) {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes", "y": return true
            case "false", "0", "no", "n", "": return false
            default: return nil
            }
        }
        return nil
    }

    func flexString(_ key: Key) -> String? {
        if let value = try? decodeIfPresent(String.self, forKey: key) { return value }
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return String(value) }
        if let value = try? decodeIfPresent(Double.self, forKey: key), value.isFinite {
            if value.rounded() == value, let int = Self.safeInt(value) {
                return String(int)
            }
            return String(value)
        }
        return nil
    }

    /// CT-B08：后端段评 time 是 Number(CreateTime)。CreateTime 为数字字符串时
    /// flexInt 已能读；为 ISO 日期或 /Date(毫秒)/ 字符串时 Number() 得 NaN，
    /// iOS 会读到 0、评论时间显示空白。这里把字符串时间也解析成毫秒时间戳
    ///（展示层 timeText 对毫秒/秒自适应）。CreateTime 的真实形态未抓包确认，
    /// 若后端实际返回的是数字时间戳，本函数不会改变任何行为。
    func flexTime(_ key: Key) -> Int? {
        if let value = flexInt(key) { return value }
        guard let text = try? decodeIfPresent(String.self, forKey: key) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // /Date(1700000000000)/：取括号里的数字（毫秒或秒都行，展示层自适应）。
        if trimmed.hasPrefix("/Date("),
           let start = trimmed.firstIndex(of: "("),
           let end = trimmed.firstIndex(of: ")") {
            let digits = trimmed[trimmed.index(after: start)..<end]
                .filter { $0.isNumber || $0 == "-" }
            if let value = Int(digits) { return value }
        }
        // ISO 8601（如 2024-01-02T03:04:05Z 或带时区偏移）。
        if let date = ISO8601DateFormatter().date(from: trimmed) {
            return Self.safeMilliseconds(date)
        }
        // 常见日期字符串：yyyy-MM-dd HH:mm:ss / yyyy-MM-dd。
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return Self.safeMilliseconds(date)
            }
        }
        return nil
    }
}

struct Book: Identifiable, Hashable, Codable {
    var bookUrl: String
    var name: String
    var author: String
    var kind: String
    var intro: String
    var coverUrl: String
    var customCoverUrl: String
    var origin: String
    var originName: String
    var tocUrl: String
    var group: Int
    var totalChapterNum: Int
    var durChapterIndex: Int
    var durChapterPos: Int
    var durChapterTime: Int
    var durChapterTitle: String
    var latestChapterTitle: String
    var hasUpdate: Bool
    var newChapterCount: Int

    var id: String { bookUrl }

    /// 后端模式的本地上传书：origin 是 local://txt|epub|docx|mobi|pdf
    ///（与后端 reader3.js 的 isLocalBook 同口径）。这类书的目录来自本地
    /// 文件重识别，没有对应书源，绝不能走书源规则取目录。
    var isLocalUpload: Bool {
        origin.range(of: "^local://(txt|epub|docx|mobi|pdf)$",
                     options: [.regularExpression, .caseInsensitive]) != nil
    }

    enum CodingKeys: String, CodingKey {
        case bookUrl, name, author, kind, intro, coverUrl, customCoverUrl, origin, originName
        case tocUrl, group, totalChapterNum, durChapterIndex, durChapterPos, durChapterTime
        case durChapterTitle, latestChapterTitle, hasUpdate, newChapterCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookUrl = container.flexString(.bookUrl) ?? ""
        name = container.flexString(.name) ?? "未命名"
        author = container.flexString(.author) ?? "未知作者"
        kind = container.flexString(.kind) ?? ""
        intro = container.flexString(.intro) ?? ""
        coverUrl = container.flexString(.coverUrl) ?? ""
        customCoverUrl = container.flexString(.customCoverUrl) ?? ""
        origin = container.flexString(.origin) ?? ""
        originName = container.flexString(.originName) ?? ""
        tocUrl = container.flexString(.tocUrl) ?? ""
        group = container.flexInt(.group) ?? 0
        totalChapterNum = container.flexInt(.totalChapterNum) ?? 0
        durChapterIndex = container.flexInt(.durChapterIndex) ?? 0
        durChapterPos = container.flexInt(.durChapterPos) ?? 0
        durChapterTime = container.flexInt(.durChapterTime) ?? 0
        durChapterTitle = container.flexString(.durChapterTitle) ?? ""
        latestChapterTitle = container.flexString(.latestChapterTitle) ?? ""
        hasUpdate = (try? container.decodeIfPresent(Bool.self, forKey: .hasUpdate)) ?? false
        newChapterCount = container.flexInt(.newChapterCount) ?? 0
    }

    init(bookUrl: String, name: String, author: String = "", kind: String = "", intro: String = "", coverUrl: String = "",
         customCoverUrl: String = "", origin: String = "", originName: String = "", tocUrl: String = "",
         group: Int = 0, totalChapterNum: Int = 0, durChapterIndex: Int = 0, durChapterPos: Int = 0,
         durChapterTime: Int = 0, durChapterTitle: String = "", latestChapterTitle: String = "",
         hasUpdate: Bool = false, newChapterCount: Int = 0) {
        self.bookUrl = bookUrl
        self.name = name
        self.author = author
        self.kind = kind
        self.intro = intro
        self.coverUrl = coverUrl
        self.customCoverUrl = customCoverUrl
        self.origin = origin
        self.originName = originName
        self.tocUrl = tocUrl
        self.group = group
        self.totalChapterNum = totalChapterNum
        self.durChapterIndex = durChapterIndex
        self.durChapterPos = durChapterPos
        self.durChapterTime = durChapterTime
        self.durChapterTitle = durChapterTitle
        self.latestChapterTitle = latestChapterTitle
        self.hasUpdate = hasUpdate
        self.newChapterCount = newChapterCount
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookUrl, forKey: .bookUrl)
        try container.encode(name, forKey: .name)
        try container.encode(author, forKey: .author)
        try container.encode(kind, forKey: .kind)
        try container.encode(intro, forKey: .intro)
        try container.encode(coverUrl, forKey: .coverUrl)
        try container.encode(customCoverUrl, forKey: .customCoverUrl)
        try container.encode(origin, forKey: .origin)
        try container.encode(originName, forKey: .originName)
        try container.encode(tocUrl, forKey: .tocUrl)
        try container.encode(group, forKey: .group)
        try container.encode(totalChapterNum, forKey: .totalChapterNum)
        try container.encode(durChapterIndex, forKey: .durChapterIndex)
        try container.encode(durChapterPos, forKey: .durChapterPos)
        try container.encode(durChapterTime, forKey: .durChapterTime)
        try container.encode(durChapterTitle, forKey: .durChapterTitle)
        try container.encode(latestChapterTitle, forKey: .latestChapterTitle)
        try container.encode(hasUpdate, forKey: .hasUpdate)
        try container.encode(newChapterCount, forKey: .newChapterCount)
    }

    static let sample = Book(bookUrl: "sample", name: "长夜里的灯", author: "林舟", intro: "演示数据",
                             totalChapterNum: 42, durChapterIndex: 17, durChapterPos: 1200,
                             durChapterTime: Int(Date().timeIntervalSince1970 * 1000), durChapterTitle: "第18章")
}

struct Chapter: Identifiable, Hashable, Decodable {
    let index: Int
    let title: String
    let url: String
    let isVolume: Bool
    let tag: String
    var id: Int { index }

    enum CodingKeys: String, CodingKey { case index, title, url, isVolume, tag }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = container.flexInt(.index) ?? 0
        title = container.flexString(.title) ?? ""
        url = container.flexString(.url) ?? ""
        isVolume = (try? container.decodeIfPresent(Bool.self, forKey: .isVolume)) ?? false
        tag = container.flexString(.tag) ?? ""
    }

    init(index: Int, title: String, url: String, isVolume: Bool = false, tag: String = "") {
        self.index = index
        self.title = title
        self.url = url
        self.isVolume = isVolume
        self.tag = tag
    }
}

struct Progress: Decodable {
    let bookUrl: String
    let index: Int
    let position: Int
    let chapterTitle: String
    let updatedAt: Int
    let device: String
    let accepted: Bool?

    enum CodingKeys: String, CodingKey {
        case bookUrl, index, position, chapterTitle, updatedAt, device, accepted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookUrl = container.flexString(.bookUrl) ?? ""
        index = container.flexInt(.index) ?? 0
        position = container.flexInt(.position) ?? 0
        chapterTitle = container.flexString(.chapterTitle) ?? ""
        updatedAt = container.flexInt(.updatedAt) ?? 0
        device = container.flexString(.device) ?? ""
        accepted = try? container.decodeIfPresent(Bool.self, forKey: .accepted)
    }

    init(bookUrl: String, index: Int, position: Int, chapterTitle: String,
         updatedAt: Int, device: String, accepted: Bool? = nil) {
        self.bookUrl = bookUrl
        self.index = index
        self.position = position
        self.chapterTitle = chapterTitle
        self.updatedAt = updatedAt
        self.device = device
        self.accepted = accepted
    }
}

struct BookGroup: Identifiable, Codable, Hashable {
    let groupId: Int
    let groupName: String
    var id: Int { groupId }

    enum CodingKeys: String, CodingKey { case groupId, groupName }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groupId = container.flexInt(.groupId) ?? 0
        groupName = container.flexString(.groupName) ?? "未分组"
    }

    init(groupId: Int, groupName: String) {
        self.groupId = groupId
        self.groupName = groupName
    }
}

struct AuthMode: Decodable {
    let enabled: Bool
    let userCount: Int?

    enum CodingKeys: String, CodingKey { case enabled, userCount }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        userCount = container.flexInt(.userCount)
    }
}

struct LoginPayload: Decodable {
    let username: String
    let token: String

    enum CodingKeys: String, CodingKey { case username, token }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        username = container.flexString(.username) ?? ""
        token = container.flexString(.token) ?? ""
    }
}

struct UserInfo: Decodable {
    let username: String
    let role: String
    let avatar: String
    let authEnabled: Bool

    enum CodingKeys: String, CodingKey { case username, role, avatar, authEnabled }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        username = container.flexString(.username) ?? ""
        role = container.flexString(.role) ?? "user"
        avatar = container.flexString(.avatar) ?? ""
        authEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .authEnabled)) ?? true
    }
}

struct ReadingDay: Decodable, Identifiable {
    let date: String
    let seconds: Int
    let chapters: Int
    var id: String { date }

    enum CodingKeys: String, CodingKey { case date, seconds, chapters }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = container.flexString(.date) ?? ""
        seconds = container.flexInt(.seconds) ?? 0
        chapters = container.flexInt(.chapters) ?? 0
    }
}

struct ReadingStats: Decodable {
    let days: [ReadingDay]
    let totalSeconds: Int
    let totalChapters: Int
    let books: Int
    let finished: Int

    enum CodingKeys: String, CodingKey { case days, totalSeconds, totalChapters, books, finished }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        days = (try? container.decodeIfPresent([ReadingDay].self, forKey: .days)) ?? []
        totalSeconds = container.flexInt(.totalSeconds) ?? 0
        totalChapters = container.flexInt(.totalChapters) ?? 0
        books = container.flexInt(.books) ?? 0
        finished = container.flexInt(.finished) ?? 0
    }

    static let empty = ReadingStats()
    init() {
        days = []
        totalSeconds = 0
        totalChapters = 0
        books = 0
        finished = 0
    }
}

struct SearchHit: Identifiable, Hashable, Decodable {
    let bookUrl: String
    let name: String
    let author: String
    /// 后端搜索返回的分类（toSearchBook 有 kind，以前这里丢掉了，详情页分类为空）。
    let kind: String
    let coverUrl: String
    let origin: String
    let originName: String
    let intro: String
    /// 后端搜索不返回章节数（toSearchBook 无 totalChapterNum），恒为 0；
    /// 详情页无章节数时不显示该行（BookDetailView 已是此行为），
    /// 不要把 0 当成“共 0 章”显示出来。
    let totalChapterNum: Int
    var id: String { bookUrl + origin }

    enum CodingKeys: String, CodingKey {
        case bookUrl, name, author, kind, coverUrl, origin, originName, intro, totalChapterNum
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookUrl = container.flexString(.bookUrl) ?? ""
        name = container.flexString(.name) ?? ""
        author = container.flexString(.author) ?? ""
        kind = container.flexString(.kind) ?? ""
        coverUrl = container.flexString(.coverUrl) ?? ""
        origin = container.flexString(.origin) ?? ""
        originName = container.flexString(.originName) ?? ""
        intro = container.flexString(.intro) ?? ""
        totalChapterNum = container.flexInt(.totalChapterNum) ?? 0
    }

    init(bookUrl: String, name: String, author: String, kind: String = "",
         coverUrl: String = "", origin: String, originName: String = "",
         intro: String = "", totalChapterNum: Int = 0) {
        self.bookUrl = bookUrl
        self.name = name
        self.author = author
        self.kind = kind
        self.coverUrl = coverUrl
        self.origin = origin
        self.originName = originName
        self.intro = intro
        self.totalChapterNum = totalChapterNum
    }

    var asBook: Book {
        Book(bookUrl: bookUrl, name: name, author: author, kind: kind, intro: intro, coverUrl: coverUrl,
             origin: origin, originName: originName, totalChapterNum: totalChapterNum)
    }
}

struct BookSourceRow: Identifiable, Decodable, Hashable {
    let bookSourceUrl: String
    let bookSourceName: String
    let bookSourceGroup: String
    let bundle: String
    var enabled: Bool
    let type: String
    let invalid: Bool
    let hasKey: Bool
    let requiresKey: Bool
    var id: String { bookSourceUrl }

    enum CodingKeys: String, CodingKey {
        case bookSourceUrl, bookSourceName, bookSourceGroup, bundle, enabled, type, invalid, hasKey, requiresKey
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookSourceUrl = container.flexString(.bookSourceUrl) ?? ""
        bookSourceName = container.flexString(.bookSourceName) ?? "未命名书源"
        bookSourceGroup = container.flexString(.bookSourceGroup) ?? ""
        bundle = container.flexString(.bundle) ?? ""
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        type = container.flexString(.type) ?? "rule"
        invalid = (try? container.decodeIfPresent(Bool.self, forKey: .invalid)) ?? false
        hasKey = (try? container.decodeIfPresent(Bool.self, forKey: .hasKey)) ?? false
        requiresKey = (try? container.decodeIfPresent(Bool.self, forKey: .requiresKey)) ?? false
    }

    init(bookSourceUrl: String, bookSourceName: String, bookSourceGroup: String = "",
         bundle: String = "", enabled: Bool = true, type: String = "rule",
         invalid: Bool = false, hasKey: Bool = false, requiresKey: Bool = false) {
        self.bookSourceUrl = bookSourceUrl
        self.bookSourceName = bookSourceName
        self.bookSourceGroup = bookSourceGroup
        self.bundle = bundle
        self.enabled = enabled
        self.type = type
        self.invalid = invalid
        self.hasKey = hasKey
        self.requiresKey = requiresKey
    }

    var displayGroup: String {
        if !bundle.isEmpty { return bundle }
        if !bookSourceGroup.isEmpty { return bookSourceGroup }
        return "未分组"
    }
}

struct ReplaceRule: Identifiable, Decodable, Hashable {
    let name: String
    let pattern: String
    let replacement: String
    let isRegex: Bool
    var id: String { name }

    enum CodingKeys: String, CodingKey { case name, pattern, replacement, isRegex }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? ""
        pattern = container.flexString(.pattern) ?? ""
        replacement = container.flexString(.replacement) ?? ""
        isRegex = (try? container.decodeIfPresent(Bool.self, forKey: .isRegex)) ?? true
    }

    /// 供书源包、本地规则互转用（自定义 Decodable init 会盖掉 memberwise init）。
    init(name: String, pattern: String, replacement: String, isRegex: Bool) {
        self.name = name
        self.pattern = pattern
        self.replacement = replacement
        self.isRegex = isRegex
    }
}

struct UserRow: Identifiable, Decodable, Hashable {
    let username: String
    let role: String
    let current: Bool
    let hasPassword: Bool
    let note: String
    let bookLimit: Int
    let sourceLimit: Int
    let allowWebdav: Bool
    let allowWarehouse: Bool
    let allowEditSources: Bool
    let allowEditRss: Bool
    var id: String { username }
    var isAdmin: Bool { role == "admin" }

    enum CodingKeys: String, CodingKey {
        case username, role, current, hasPassword, note, bookLimit, sourceLimit
        case allowWebdav, allowWarehouse, allowEditSources, allowEditRss
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        username = container.flexString(.username) ?? ""
        role = container.flexString(.role) ?? "user"
        current = (try? container.decodeIfPresent(Bool.self, forKey: .current)) ?? false
        hasPassword = (try? container.decodeIfPresent(Bool.self, forKey: .hasPassword)) ?? false
        note = container.flexString(.note) ?? ""
        bookLimit = container.flexInt(.bookLimit) ?? 0
        sourceLimit = container.flexInt(.sourceLimit) ?? 0
        allowWebdav = (try? container.decodeIfPresent(Bool.self, forKey: .allowWebdav)) ?? false
        allowWarehouse = (try? container.decodeIfPresent(Bool.self, forKey: .allowWarehouse)) ?? false
        allowEditSources = (try? container.decodeIfPresent(Bool.self, forKey: .allowEditSources)) ?? false
        allowEditRss = (try? container.decodeIfPresent(Bool.self, forKey: .allowEditRss)) ?? false
    }
}

struct RssSource: Identifiable, Decodable, Hashable {
    let sourceUrl: String
    let sourceName: String
    let sourceGroup: String
    var id: String { sourceUrl }

    init(sourceUrl: String, sourceName: String, sourceGroup: String) {
        self.sourceUrl = sourceUrl
        self.sourceName = sourceName
        self.sourceGroup = sourceGroup
    }

    enum CodingKeys: String, CodingKey { case sourceUrl, sourceName, sourceGroup }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceUrl = container.flexString(.sourceUrl) ?? ""
        sourceName = container.flexString(.sourceName) ?? "未命名订阅"
        sourceGroup = container.flexString(.sourceGroup) ?? ""
    }
}

struct RssArticle: Identifiable, Decodable, Hashable {
    let title: String
    let link: String
    let description: String
    let pubDate: String
    let sourceName: String
    var id: String { link.isEmpty ? title : link }

    init(title: String, link: String, description: String,
         pubDate: String, sourceName: String) {
        self.title = title
        self.link = link
        self.description = description
        self.pubDate = pubDate
        self.sourceName = sourceName
    }

    enum CodingKeys: String, CodingKey { case title, link, description, pubDate, sourceName }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = container.flexString(.title) ?? "(无标题)"
        link = container.flexString(.link) ?? ""
        description = container.flexString(.description) ?? ""
        pubDate = container.flexString(.pubDate) ?? ""
        sourceName = container.flexString(.sourceName) ?? ""
    }

    /// CT-B07：后端 getRssArticles 永不返回 sourceName（rss.js 的 parseFeed
    /// 只给 title/link/description/pubDate）。iOS 本地有订阅源名时补上，
    /// 否则文章详情里的来源永远空白；后端按订阅源补 sourceName 才是彻底修法。
    func fillingSourceName(_ name: String) -> RssArticle {
        guard sourceName.isEmpty, !name.isEmpty else { return self }
        return RssArticle(title: title, link: link, description: description,
                          pubDate: pubDate, sourceName: name)
    }

    init(title: String, link: String, description: String, pubDate: String, sourceName: String) {
        self.title = title
        self.link = link
        self.description = description
        self.pubDate = pubDate
        self.sourceName = sourceName
    }
}

struct RssFeed: Decodable {
    let first: [RssArticle]
    let cached: Bool?

    enum CodingKeys: String, CodingKey { case first, cached }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        first = (try? container.decodeIfPresent([RssArticle].self, forKey: .first)) ?? []
        cached = try? container.decodeIfPresent(Bool.self, forKey: .cached)
    }
}

struct WebdavBackupResult: Decodable {
    let uploaded: Bool
    let bytes: Int

    enum CodingKeys: String, CodingKey { case uploaded, bytes }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        uploaded = (try? container.decodeIfPresent(Bool.self, forKey: .uploaded)) ?? false
        bytes = container.flexInt(.bytes) ?? 0
    }
}

struct WebdavRestoreResult: Decodable {
    let books: Int
    let sources: Int
    let groups: Int

    init(books: Int, sources: Int, groups: Int) {
        self.books = books
        self.sources = sources
        self.groups = groups
    }

    enum CodingKeys: String, CodingKey { case restored }
    enum RestoredKeys: String, CodingKey { case books, sources, groups }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let restored = try container.nestedContainer(keyedBy: RestoredKeys.self, forKey: .restored)
        books = restored.flexInt(.books) ?? 0
        sources = restored.flexInt(.sources) ?? 0
        groups = restored.flexInt(.groups) ?? 0
    }
}

struct WarehouseCategory: Identifiable, Decodable, Hashable {
    let name: String
    let path: String
    let bookCount: Int
    var id: String { path }

    enum CodingKeys: String, CodingKey { case name, path, bookCount }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? ""
        path = container.flexString(.path) ?? ""
        bookCount = container.flexInt(.bookCount) ?? 0
    }
}

struct WarehouseFile: Identifiable, Decodable, Hashable {
    let name: String
    let path: String
    let size: Int
    var id: String { path }

    enum CodingKeys: String, CodingKey { case name, path, size }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? ""
        path = container.flexString(.path) ?? ""
        size = container.flexInt(.size) ?? 0
    }
}

struct WarehouseListing: Decodable {
    let path: String
    let categories: [WarehouseCategory]
    let files: [WarehouseFile]

    enum CodingKeys: String, CodingKey { case path, categories, files }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = container.flexString(.path) ?? ""
        categories = (try? container.decodeIfPresent([WarehouseCategory].self, forKey: .categories)) ?? []
        files = (try? container.decodeIfPresent([WarehouseFile].self, forKey: .files)) ?? []
    }
}

struct ExploreKind: Identifiable, Decodable, Hashable {
    let title: String
    let url: String
    var id: String { url.isEmpty ? title : url }

    /// 1.9.99：缓存快照还原用；Decodable init 会压掉系统合成的 memberwise init。
    init(title: String, url: String) {
        self.title = title
        self.url = url
    }

    enum CodingKeys: String, CodingKey { case title, url }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = container.flexString(.title) ?? "分类"
        url = container.flexString(.url) ?? ""
    }
}

struct ExploreBook: Identifiable, Decodable, Hashable {
    let name: String
    let author: String
    let bookUrl: String
    let coverUrl: String
    let intro: String
    var id: String { bookUrl }

    /// 本地直连探索结果构造用。
    init(name: String, author: String, bookUrl: String,
         coverUrl: String, intro: String) {
        self.name = name
        self.author = author
        self.bookUrl = bookUrl
        self.coverUrl = coverUrl
        self.intro = intro
    }

    enum CodingKeys: String, CodingKey { case name, author, bookUrl, coverUrl, intro }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? "未命名"
        author = container.flexString(.author) ?? ""
        bookUrl = container.flexString(.bookUrl) ?? ""
        coverUrl = container.flexString(.coverUrl) ?? ""
        intro = container.flexString(.intro) ?? ""
    }

    /// CT-B09：探索结果入书架时也带上来源名，否则 saveBook 的新书缺 originName。
    func asBook(origin: String, originName: String = "") -> Book {
        Book(bookUrl: bookUrl, name: name, author: author, intro: intro, coverUrl: coverUrl,
             origin: origin, originName: originName)
    }
}

struct SwitchCandidate: Identifiable, Decodable, Hashable {
    let name: String
    let author: String
    let bookUrl: String
    let tocUrl: String
    let origin: String
    let originName: String
    let coverUrl: String
    var id: String { bookUrl + "#" + origin }

    enum CodingKeys: String, CodingKey { case name, author, bookUrl, tocUrl, origin, originName, coverUrl }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? "未命名"
        author = container.flexString(.author) ?? ""
        bookUrl = container.flexString(.bookUrl) ?? ""
        tocUrl = container.flexString(.tocUrl) ?? ""
        origin = container.flexString(.origin) ?? ""
        originName = container.flexString(.originName) ?? "书源"
        coverUrl = container.flexString(.coverUrl) ?? ""
    }

    init(name: String, author: String, bookUrl: String, tocUrl: String,
         origin: String, originName: String, coverUrl: String) {
        self.name = name
        self.author = author
        self.bookUrl = bookUrl
        self.tocUrl = tocUrl
        self.origin = origin
        self.originName = originName
        self.coverUrl = coverUrl
    }
}

struct DpMarker: Identifiable, Codable, Hashable {
    let paragraph: Int
    let count: Int
    /// 本地书源的段评网页地址；后端返回的 marker 没有这个字段。
    let url: String?
    /// 该段是否有热评（孤岛 paragraphCounts.hot）；旧后端不返回为 false。
    let hot: Bool
    /// 段落哈希 key（孤岛 paragraphCounts.key，列表请求用它定位段）；
    /// 旧后端不返回为 nil，不强转整数、不造假。
    let key: String?
    var id: Int { paragraph }

    enum CodingKeys: String, CodingKey { case paragraph, count, url, hot, key }

    init(paragraph: Int, count: Int, url: String? = nil, hot: Bool = false, key: String? = nil) {
        self.paragraph = paragraph
        self.count = count
        self.url = url
        self.hot = hot
        self.key = key
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        paragraph = container.flexInt(.paragraph) ?? 0
        count = container.flexInt(.count) ?? 0
        url = try? container.decodeIfPresent(String.self, forKey: .url)
        hot = container.flexBool(.hot) ?? false
        let rawKey = container.flexString(.key)?.trimmingCharacters(in: .whitespacesAndNewlines)
        key = (rawKey?.isEmpty == true) ? nil : rawKey
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(paragraph, forKey: .paragraph)
        try container.encode(count, forKey: .count)
        try container.encodeIfPresent(url, forKey: .url)
        if hot { try container.encode(true, forKey: .hot) }
        try container.encodeIfPresent(key, forKey: .key)
    }
}

struct DpCard: Identifiable, Decodable, Hashable {
    let paragraph: Int
    let src: String
    let alt: String
    var id: String { "\(paragraph)-\(src)" }

    enum CodingKeys: String, CodingKey { case paragraph, src, alt }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        paragraph = container.flexInt(.paragraph) ?? 0
        src = container.flexString(.src) ?? ""
        alt = container.flexString(.alt) ?? ""
    }
}

struct DpCommentsResult: Decodable {
    let markers: [DpMarker]
    let cards: [DpCard]
    /// 本地 provider 从 DP 缓存返回时带原始写入时间；调用方不得把同一份
    /// 缓存重新 save 成“新鲜”结果（自续期）。后端/新解析结果为 nil。
    var cacheSavedAt: TimeInterval? = nil

    enum CodingKeys: String, CodingKey { case markers, cards }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        markers = (try? container.decodeIfPresent([DpMarker].self, forKey: .markers)) ?? []
        cards = (try? container.decodeIfPresent([DpCard].self, forKey: .cards)) ?? []
    }

    init(markers: [DpMarker], cards: [DpCard], cacheSavedAt: TimeInterval? = nil) {
        self.markers = DpMarker.normalized(markers)
        self.cards = DpCard.normalized(cards)
        self.cacheSavedAt = cacheSavedAt
    }
}

/// 整章热评批量接口的返回：一次请求带回全部段的热评首条。
/// 老后端没有这个接口时调用方会抛错、回退到逐段拉取。
struct ChapterHotCommentsResult: Decodable {
    let discussions: [ParagraphDiscussion]
    let failedParagraphs: [Int]

    enum CodingKeys: String, CodingKey { case discussions, failedParagraphs }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        discussions = ParagraphDiscussion.normalized(
            (try? container.decodeIfPresent([ParagraphDiscussion].self, forKey: .discussions)) ?? []
        )
        failedParagraphs = (try? container.decodeIfPresent([Int].self, forKey: .failedParagraphs)) ?? []
    }

    init(discussions: [ParagraphDiscussion], failedParagraphs: [Int]) {
        self.discussions = ParagraphDiscussion.normalized(discussions)
        self.failedParagraphs = failedParagraphs
    }
}

struct DpComment: Identifiable, Codable, Hashable {
    let id: String
    let user: String
    let avatar: String
    let content: String
    let quote: String
    let agree: Int
    let disagree: Int
    let ip: String
    let time: Int
    let images: [String]
    let audio: String
    let audioTime: Int
    let floor: Int
    let replyCount: Int
    let titles: [String]
    /// 本地面板首屏若内嵌楼中楼则保留；后端评论通常为空，回复走接口。
    let replies: [DpReply]
    /// 是否作者本人（孤岛 isAuthor）；旧后端不返回为 false，不猜。
    let isAuthor: Bool
    /// 回复对象用户名（孤岛 replyTo，是用户名不是 id）；无为 ""。
    let replyTo: String
    /// 上游格式化时间文字（孤岛 timeText）；非空时展示优先于 time。
    let timeText: String
    /// 地区（孤岛 location）；与 ip 并存，展示取 location 优先、ip 兜底。
    let location: String
    /// 所属段号（本章说独立分页条目带段号时才有；未知为 nil，
    /// 楼中楼入口据此决定给不给，不拿 -1 猜段查错回复）。
    let paragraph: Int?

    enum CodingKeys: String, CodingKey {
        case id, user, avatar, content, quote, agree, disagree, ip, time
        case images, audio, audioTime, audioDuration, floor, replyCount, titles, replies
        case isAuthor, authorFlag, replyTo, replyToUser, timeText, location
        case paragraph, paragraphId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedUser = container.flexString(.user) ?? "书友"
        let decodedAvatar = container.flexString(.avatar) ?? ""
        let decodedContent = container.flexString(.content) ?? ""
        let decodedQuote = container.flexString(.quote) ?? ""
        let decodedTime = min(max(0, container.flexTime(.time) ?? 0), 253_402_300_799_000)
        // images 可能是 URL 数组也可能是单串（孤岛字段面），两种都认。
        let decodedImages: [String]
        if let list = try? container.decodeIfPresent([String].self, forKey: .images) {
            decodedImages = list
        } else if let single = container.flexString(.images),
                  !single.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decodedImages = [single]
        } else {
            decodedImages = []
        }
        let decodedAudio = container.flexString(.audio) ?? ""
        let decodedFloor = max(0, container.flexInt(.floor) ?? 0)
        let decodedID = container.flexString(.id)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        id = decodedID.isEmpty
            ? Self.stableID(user: decodedUser, content: decodedContent, time: decodedTime,
                            floor: decodedFloor, images: decodedImages, audio: decodedAudio)
            : decodedID
        user = decodedUser
        avatar = decodedAvatar
        content = decodedContent
        quote = decodedQuote
        agree = container.flexInt(.agree) ?? 0
        disagree = max(0, container.flexInt(.disagree) ?? 0)
        ip = container.flexString(.ip) ?? ""
        time = decodedTime
        images = decodedImages
        audio = decodedAudio
        audioTime = max(0, container.flexInt(.audioTime) ?? container.flexInt(.audioDuration) ?? 0)
        floor = decodedFloor
        replyCount = max(0, container.flexInt(.replyCount) ?? 0)
        titles = (try? container.decodeIfPresent([String].self, forKey: .titles)) ?? []
        replies = DpReply.normalized((try? container.decodeIfPresent([DpReply].self, forKey: .replies)) ?? [])
        isAuthor = container.flexBool(.isAuthor) ?? container.flexBool(.authorFlag) ?? false
        replyTo = (container.flexString(.replyTo) ?? container.flexString(.replyToUser) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        timeText = (container.flexString(.timeText) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        location = (container.flexString(.location) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // paragraph 直接是段号；paragraphId 是起点口径（段号+1，
        // 作者说通道 -10 对应段号哨兵 -11），换算回段号。
        if let value = container.flexInt(.paragraph) {
            paragraph = value
        } else if let value = container.flexInt(.paragraphId) {
            paragraph = value - 1
        } else {
            paragraph = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(user, forKey: .user)
        try container.encode(avatar, forKey: .avatar)
        try container.encode(content, forKey: .content)
        try container.encode(quote, forKey: .quote)
        try container.encode(agree, forKey: .agree)
        try container.encode(disagree, forKey: .disagree)
        try container.encode(ip, forKey: .ip)
        try container.encode(time, forKey: .time)
        try container.encode(images, forKey: .images)
        try container.encode(audio, forKey: .audio)
        try container.encode(audioTime, forKey: .audioTime)
        try container.encode(floor, forKey: .floor)
        try container.encode(replyCount, forKey: .replyCount)
        try container.encode(titles, forKey: .titles)
        try container.encode(replies, forKey: .replies)
        if isAuthor { try container.encode(true, forKey: .isAuthor) }
        if !replyTo.isEmpty { try container.encode(replyTo, forKey: .replyTo) }
        if !timeText.isEmpty { try container.encode(timeText, forKey: .timeText) }
        if !location.isEmpty { try container.encode(location, forKey: .location) }
        if let paragraph { try container.encode(paragraph, forKey: .paragraph) }
    }

    /// 本地面板 HTML 解析用：直接用已解析的字段构造（后端 JSON 解码走上面的 init(from:)）。
    init(id: String, user: String, avatar: String, content: String, quote: String,
         agree: Int, disagree: Int, ip: String, time: Int, images: [String],
         audio: String, audioTime: Int, floor: Int, replyCount: Int, titles: [String],
         replies: [DpReply] = [], isAuthor: Bool = false, replyTo: String = "",
         timeText: String = "", location: String = "", paragraph: Int? = nil) {
        self.id = id
        self.user = user
        self.avatar = avatar
        self.content = content
        self.quote = quote
        self.agree = agree
        self.disagree = disagree
        self.ip = ip
        self.time = time
        self.images = images
        self.audio = audio
        self.audioTime = audioTime
        self.floor = floor
        self.replyCount = replyCount
        self.titles = titles
        self.replies = DpReply.normalized(replies)
        self.isAuthor = isAuthor
        self.replyTo = replyTo
        self.timeText = timeText
        self.location = location
        self.paragraph = paragraph
    }

    /// 展示用地区：location 优先，旧数据只有 ip 时用 ip。
    var displayLocation: String { location.isEmpty ? ip : location }
}

/// 评论表情标记转换层（孤岛 emoji 配置的胖虎落点）：pattern 第 1 捕获组
/// 是表情编号，map 映射文字表情、image 模板映射图片表情（image 优先）。
/// 起点系 `[fn=N]` 先行：编号与具体表情的对应表上游未给全，未知编号
/// 显示为「[表情N]」而不是原样露出标记，也不编造具体表情；将来后端/
/// 书源下发 map/image 时只填配置、不改展示代码。content 是文字，
/// 不接受 HTML（与孤岛口径一致）。
struct DpEmojiConfig: Codable, Hashable {
    var pattern: String = #"\[fn=(\d+)\]"#
    var map: [String: String] = [:]
    /// 图片表情模板，`{n}` 占位编号；非空时优先于 map（孤岛口径）。
    var imageTemplate: String = ""

    static let qidianFn = DpEmojiConfig()
}

enum DpEmojiText {
    /// 把文本里的表情标记换成可读文字；图片模板命中时先落为
    /// 「[表情N]」占位文字（图片渲染层未接前不假装已显示图片，
    /// 模板地址由 imageURL(for:in:) 供后续图片层取用）。
    static func convert(_ text: String, config: DpEmojiConfig = .qidianFn) -> String {
        guard text.contains("[fn=") || !config.map.isEmpty else { return text }
        guard let regex = try? NSRegularExpression(pattern: config.pattern) else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 1 else { continue }
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let code = ns.substring(with: match.range(at: 1))
            if let mapped = config.map[code], !mapped.isEmpty {
                result += mapped
            } else {
                result += "[表情\(code)]"
            }
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    static func imageURL(forCode code: String, config: DpEmojiConfig = .qidianFn) -> URL? {
        guard !config.imageTemplate.isEmpty else { return nil }
        return URL(string: config.imageTemplate.replacingOccurrences(of: "{n}", with: code))
    }
}

/// 本章说分页（孤岛 chapter 操作）模型预留：后端新接口未到前不造假
/// 数据、不占 UI；接口到位后 provider 直接解码这一份。hasMore 判定
/// 顺序照孤岛：hasMore → !isEnd → 条数×page<total → 非空。
struct ChapterCommentsPage: Decodable {
    let comments: [DpComment]
    let total: Int
    let page: Int
    let hasMoreFlag: Bool?
    let isEnd: Bool?
    let cursor: String?
    /// 后端逐段合并时失败的段号（1.9.181 接通）：部分段失败要
    /// 显示提示并可重试，不能解码时丢弃装作整章齐全。
    let failedParagraphs: [Int]

    enum CodingKeys: String, CodingKey {
        case comments, total, page, hasMore, isEnd, cursor, failedParagraphs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        comments = DpComment.normalized(
            (try? container.decodeIfPresent([DpComment].self, forKey: .comments)) ?? [])
        total = max(0, container.flexInt(.total) ?? 0)
        page = max(1, container.flexInt(.page) ?? 1)
        hasMoreFlag = container.flexBool(.hasMore)
        isEnd = container.flexBool(.isEnd)
        cursor = container.flexString(.cursor)
        failedParagraphs = Array(Set(
            (try? container.decodeIfPresent([Int].self, forKey: .failedParagraphs)) ?? []
        )).sorted()
    }

    init(comments: [DpComment] = [], total: Int = 0, page: Int = 1,
         hasMore: Bool? = nil, isEnd: Bool? = nil, cursor: String? = nil,
         failedParagraphs: [Int] = []) {
        self.comments = DpComment.normalized(comments)
        self.total = max(0, total)
        self.page = max(1, page)
        self.hasMoreFlag = hasMore
        self.isEnd = isEnd
        self.cursor = cursor
        self.failedParagraphs = Array(Set(failedParagraphs)).sorted()
    }

    var hasMore: Bool {
        if let hasMoreFlag { return hasMoreFlag }
        if let isEnd { return !isEnd }
        if total > 0 { return comments.count * page < total }
        return !comments.isEmpty
    }
}

/// 作者说（孤岛 authorNote）模型预留：text 非空才算有作者说，
/// time/images/user/avatar 可选；后端接口未到前恒为空、不占位。
struct AuthorNote: Decodable, Hashable {
    let text: String
    let time: Int
    let timeText: String
    let images: [String]
    let user: String
    let avatar: String

    enum CodingKeys: String, CodingKey { case text, time, timeText, images, user, avatar }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = (container.flexString(.text) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        time = max(0, container.flexTime(.time) ?? 0)
        timeText = (container.flexString(.timeText) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let list = try? container.decodeIfPresent([String].self, forKey: .images) {
            images = list
        } else if let single = container.flexString(.images), !single.isEmpty {
            images = [single]
        } else {
            images = []
        }
        user = container.flexString(.user) ?? ""
        avatar = container.flexString(.avatar) ?? ""
    }

    init(text: String = "", time: Int = 0, timeText: String = "",
         images: [String] = [], user: String = "", avatar: String = "") {
        self.text = text
        self.time = time
        self.timeText = timeText
        self.images = images
        self.user = user
        self.avatar = avatar
    }

    var isEmpty: Bool { text.isEmpty && images.isEmpty }
}

/// 作者说接口返回：分页评论 + 作者说正文（后端 2.0.19
/// getAuthorNoteComments，图片型作者说 text 可空、images 有图）。
struct AuthorNoteCommentsPage: Decodable {
    let page: ChapterCommentsPage
    let authorNote: AuthorNote?
    init(from decoder: Decoder) throws {
        page = try ChapterCommentsPage(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        authorNote = try c.decodeIfPresent(AuthorNote.self, forKey: .authorNote)
    }
    enum CodingKeys: String, CodingKey { case authorNote }
}

/// 四组互动里「本章说/作者说」组的结果：单项失败留空，
/// 不阻塞整章交付（孤岛 parallel 口径）。
struct ChapterInteractionResult {
    var authorNote: AuthorNote? = nil
    var authorNoteComments: ChapterCommentsPage? = nil
    /// 作者说失败原因。失败与真空必须可区分——失败只空那一块并
    /// 显式提示可重试，不许用空结果冒充「本章没有作者说」。
    /// 无接口/不支持不算失败，仍为 nil，界面按能力标注明说不支持。
    var authorError: String? = nil
    static let empty = ChapterInteractionResult()

    var hasAuthorContent: Bool {
        (authorNote.map { !$0.isEmpty } ?? false)
            || !(authorNoteComments?.comments ?? []).isEmpty
    }
}

struct DpCounts: Decodable, Hashable {
    let all: Int
    let img: Int
    let audio: Int

    enum CodingKeys: String, CodingKey { case all, allCap = "All", img, imgCap = "Img", image, audio, audioCap = "Audio" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        all = container.flexInt(.all) ?? container.flexInt(.allCap) ?? 0
        img = container.flexInt(.img) ?? container.flexInt(.imgCap) ?? container.flexInt(.image) ?? 0
        audio = container.flexInt(.audio) ?? container.flexInt(.audioCap) ?? 0
    }

    static let zero = DpCounts()

    init(all: Int, img: Int, audio: Int) {
        self.all = all
        self.img = img
        self.audio = audio
    }

    private init() {
        all = 0
        img = 0
        audio = 0
    }
}

struct DpPanelResult: Decodable {
    let comments: [DpComment]
    let total: Int
    let offset: Int
    let limit: Int
    let hasMore: Bool
    let panelURL: String
    let html: String
    let counts: DpCounts
    /// 本地链路状态："" 正常；"unsupported" 无面板；"htmlOnly" 只有网页；
    /// "staleCache" 刷新失败后用过期缓存。用于区分无评论与不完整结果。
    var unavailableReason: String = ""
    var isStaleCache: Bool = false

    enum CodingKeys: String, CodingKey {
        case comments, total, offset, limit, hasMore, panelUrl, html, counts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        comments = (try? container.decodeIfPresent([DpComment].self, forKey: .comments)) ?? []
        total = container.flexInt(.total) ?? 0
        offset = container.flexInt(.offset) ?? 0
        limit = container.flexInt(.limit) ?? 10
        hasMore = (try? container.decodeIfPresent(Bool.self, forKey: .hasMore)) ?? false
        panelURL = container.flexString(.panelUrl) ?? ""
        html = container.flexString(.html) ?? ""
        counts = (try? container.decodeIfPresent(DpCounts.self, forKey: .counts)) ?? .zero
        unavailableReason = ""
        isStaleCache = false
    }

    init(comments: [DpComment] = [], total: Int = 0, offset: Int = 0, limit: Int = 10,
         hasMore: Bool = false, panelURL: String = "", html: String = "", counts: DpCounts = .zero,
         unavailableReason: String = "", isStaleCache: Bool = false) {
        self.comments = DpComment.normalized(comments)
        self.total = max(0, total)
        self.offset = max(0, offset)
        self.limit = max(0, limit)
        self.hasMore = hasMore
        self.panelURL = panelURL
        self.html = html
        self.counts = counts.normalized
        self.unavailableReason = unavailableReason
        self.isStaleCache = isStaleCache
    }
}

struct DpReply: Identifiable, Codable, Hashable {
    let id: String
    let user: String
    let avatar: String
    let content: String
    let quote: String
    let agree: Int
    let time: Int
    let floor: Int
    let titles: [String]
    /// 与父评论同字段面（孤岛 replies）：作者标记/回复对象/时间文字/地区/媒体。
    /// 旧后端不返回为空/false，不造假。
    let isAuthor: Bool
    let replyTo: String
    let timeText: String
    let location: String
    let ip: String
    let images: [String]
    let audio: String
    let audioTime: Int

    enum CodingKeys: String, CodingKey {
        case id, user, avatar, content, quote, agree, time, floor, titles
        case isAuthor, authorFlag, replyTo, replyToUser, timeText, location, ip
        case images, audio, audioTime, audioDuration
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedUser = container.flexString(.user) ?? "书友"
        let decodedAvatar = container.flexString(.avatar) ?? ""
        let decodedContent = container.flexString(.content) ?? ""
        let decodedQuote = container.flexString(.quote) ?? ""
        let decodedTime = min(max(0, container.flexTime(.time) ?? 0), 253_402_300_799_000)
        let decodedFloor = max(0, container.flexInt(.floor) ?? 0)
        let decodedID = container.flexString(.id)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        id = decodedID.isEmpty
            ? DpComment.stableID(user: decodedUser, content: decodedContent, time: decodedTime,
                                 floor: decodedFloor, images: [], audio: "")
            : decodedID
        user = decodedUser
        avatar = decodedAvatar
        content = decodedContent
        quote = decodedQuote
        agree = container.flexInt(.agree) ?? 0
        time = decodedTime
        floor = decodedFloor
        titles = (try? container.decodeIfPresent([String].self, forKey: .titles)) ?? []
        isAuthor = container.flexBool(.isAuthor) ?? container.flexBool(.authorFlag) ?? false
        replyTo = (container.flexString(.replyTo) ?? container.flexString(.replyToUser) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        timeText = (container.flexString(.timeText) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        location = (container.flexString(.location) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        ip = container.flexString(.ip) ?? ""
        if let list = try? container.decodeIfPresent([String].self, forKey: .images) {
            images = list
        } else if let single = container.flexString(.images),
                  !single.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            images = [single]
        } else {
            images = []
        }
        audio = container.flexString(.audio) ?? ""
        audioTime = max(0, container.flexInt(.audioTime) ?? container.flexInt(.audioDuration) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(user, forKey: .user)
        try container.encode(avatar, forKey: .avatar)
        try container.encode(content, forKey: .content)
        try container.encode(quote, forKey: .quote)
        try container.encode(agree, forKey: .agree)
        try container.encode(time, forKey: .time)
        try container.encode(floor, forKey: .floor)
        try container.encode(titles, forKey: .titles)
        if isAuthor { try container.encode(true, forKey: .isAuthor) }
        if !replyTo.isEmpty { try container.encode(replyTo, forKey: .replyTo) }
        if !timeText.isEmpty { try container.encode(timeText, forKey: .timeText) }
        if !location.isEmpty { try container.encode(location, forKey: .location) }
        if !ip.isEmpty { try container.encode(ip, forKey: .ip) }
        if !images.isEmpty { try container.encode(images, forKey: .images) }
        if !audio.isEmpty { try container.encode(audio, forKey: .audio) }
        if audioTime > 0 { try container.encode(audioTime, forKey: .audioTime) }
    }

    init(id: String, user: String, avatar: String, content: String, quote: String,
         agree: Int, time: Int, floor: Int, titles: [String],
         isAuthor: Bool = false, replyTo: String = "", timeText: String = "",
         location: String = "", ip: String = "", images: [String] = [],
         audio: String = "", audioTime: Int = 0) {
        self.id = id
        self.user = user
        self.avatar = avatar
        self.content = content
        self.quote = quote
        self.agree = agree
        self.time = time
        self.floor = floor
        self.titles = titles
        self.isAuthor = isAuthor
        self.replyTo = replyTo
        self.timeText = timeText
        self.location = location
        self.ip = ip
        self.images = images
        self.audio = audio
        self.audioTime = audioTime
    }

    var displayLocation: String { location.isEmpty ? ip : location }
    var displayText: String {
        let trimmed = DpEmojiText.convert(content.trimmingCharacters(in: .whitespacesAndNewlines))
        if !trimmed.isEmpty { return trimmed }
        if !images.isEmpty && !audio.isEmpty { return "[图片 · 语音]" }
        if !images.isEmpty { return "[图片]" }
        if !audio.isEmpty { return "[语音]" }
        return "[空回复]"
    }
}

struct DpRepliesResult: Decodable {
    let replies: [DpReply]
    let total: Int
    let hasMore: Bool

    enum CodingKeys: String, CodingKey { case replies, total, hasMore }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        replies = (try? container.decodeIfPresent([DpReply].self, forKey: .replies)) ?? []
        total = container.flexInt(.total) ?? 0
        hasMore = (try? container.decodeIfPresent(Bool.self, forKey: .hasMore)) ?? false
    }

    init(replies: [DpReply] = [], total: Int = 0, hasMore: Bool = false) {
        self.replies = replies
        self.total = total
        self.hasMore = hasMore
    }
}


// MARK: - 段评数据规范化

extension DpMarker {
    /// 所有入口统一规范化：精确重复先去掉；同段同 URL 取最大条数，
    /// 同段多个不同面板 URL 才把各面板条数相加。结果按段号升序，
    /// 标题段固定为 -1，条数不为负。预加载、缓存、后端与本地解析
    /// 都走这里，避免重复 marker 保存后在字典构建时崩溃或把条数翻倍。
    static func normalized(_ markers: [DpMarker]) -> [DpMarker] {
        var exact = Set<DpMarker>()
        var byParagraph: [Int: [DpMarker]] = [:]
        for marker in markers {
            let cleanURL = marker.url?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanKey = marker.key?.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = DpMarker(
                paragraph: max(-1, marker.paragraph),
                count: max(0, marker.count),
                url: (cleanURL?.isEmpty == true) ? nil : cleanURL,
                hot: marker.hot,
                key: (cleanKey?.isEmpty == true) ? nil : cleanKey
            )
            guard exact.insert(value).inserted else { continue }
            byParagraph[value.paragraph, default: []].append(value)
        }
        return byParagraph.keys.sorted().map { paragraph in
            let group = byParagraph[paragraph] ?? []
            var maxByURL: [String: Int] = [:]
            for marker in group {
                let key = marker.url ?? ""
                maxByURL[key] = max(maxByURL[key] ?? 0, marker.count)
            }
            let distinctURLs = maxByURL.keys.filter { !$0.isEmpty }
            let count: Int
            if distinctURLs.count > 1 {
                count = distinctURLs.reduce(0) { $0 + (maxByURL[$1] ?? 0) }
            } else {
                count = maxByURL.values.max() ?? 0
            }
            let url = distinctURLs.max { (maxByURL[$0] ?? 0) < (maxByURL[$1] ?? 0) }
            return DpMarker(
                paragraph: paragraph, count: count, url: url,
                hot: group.contains { $0.hot },
                key: group.compactMap(\.key).first
            )
        }
    }
}

extension DpCard {
    /// 卡片去重：同段同图只留一张，alt 取较完整的一份。
    static func normalized(_ cards: [DpCard]) -> [DpCard] {
        var order: [String] = []
        var byKey: [String: DpCard] = [:]
        for card in cards {
            let paragraph = max(-1, card.paragraph)
            let key = "\(paragraph)|\(card.src)"
            if let existing = byKey[key] {
                if card.alt.count > existing.alt.count {
                    byKey[key] = DpCard(paragraph: paragraph, src: card.src, alt: card.alt)
                }
            } else {
                order.append(key)
                byKey[key] = DpCard(paragraph: paragraph, src: card.src, alt: card.alt)
            }
        }
        // 热评/图卡按段稳定进版（整章交付工单）：同段多卡按
        // src/alt 确定性排序，不随来源输入序漂移、分页不跳。
        return order.compactMap { byKey[$0] }.sorted {
            if $0.paragraph != $1.paragraph { return $0.paragraph < $1.paragraph }
            if $0.src != $1.src { return $0.src < $1.src }
            return $0.alt < $1.alt
        }
    }

    init(paragraph: Int, src: String, alt: String) {
        self.paragraph = paragraph
        self.src = src
        self.alt = alt
    }
}

extension DpCommentsResult {
    var normalized: DpCommentsResult {
        DpCommentsResult(markers: DpMarker.normalized(markers), cards: DpCard.normalized(cards),
                         cacheSavedAt: cacheSavedAt)
    }
}

extension DpComment {
    /// 缺失 ID 时的确定性 ID：同一条评论重复拉取/进缓存后 ID 不变，
    /// 不再每次生成 UUID 导致去重失效、ForEach 身份漂移。
    static func stableID(user: String, content: String, time: Int, floor: Int,
                         images: [String], audio: String) -> String {
        let seed = [user, content, String(time), String(floor), images.joined(separator: ","), audio]
            .joined(separator: "\u{1f}")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "stable-\(String(hash, radix: 16))"
    }

    func withStableIDIfNeeded() -> DpComment {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty else { return self }
        return DpComment(
            id: Self.stableID(user: user, content: content, time: time, floor: floor,
                              images: images, audio: audio),
            user: user, avatar: avatar, content: content, quote: quote,
            agree: agree, disagree: disagree, ip: ip, time: time,
            images: images, audio: audio, audioTime: audioTime, floor: floor,
            replyCount: replyCount, titles: titles, replies: replies,
            isAuthor: isAuthor, replyTo: replyTo, timeText: timeText, location: location
        )
    }

    /// 纯图片/纯音频/空正文评论也是有效评论，Top-3 与查看全部不得丢弃。
    var displayText: String {
        let trimmed = DpEmojiText.convert(content.trimmingCharacters(in: .whitespacesAndNewlines))
        if !trimmed.isEmpty { return trimmed }
        if !images.isEmpty && !audio.isEmpty { return "[图片 · 语音]" }
        if !images.isEmpty { return "[图片]" }
        if !audio.isEmpty { return "[语音]" }
        return "[空评论]"
    }

    var hasMedia: Bool { !images.isEmpty || !audio.isEmpty }

    /// 楼中楼入口派生（单一口径）：内嵌 replies 与接口 replyCount
    /// 取大；>0 才展示「N 条回复」入口，点开走
    /// provider.commentReplies 分页（后端已通、本地仅内嵌）。
    var replyEntryCount: Int { max(replyCount, replies.count) }
    var hasReplyEntry: Bool { replyEntryCount > 0 }

    /// 同 ID 合并字段并保留首次出现顺序；不同段的同 ID 由调用方在
    /// 段维度上再区分（见 AllChapterCommentsSheet 的条目身份）。
    static func normalized(_ comments: [DpComment]) -> [DpComment] {
        var order: [String] = []
        var byID: [String: DpComment] = [:]
        for raw in comments {
            let comment = raw.withStableIDIfNeeded()
            if let existing = byID[comment.id] {
                byID[comment.id] = existing.merged(with: comment)
            } else {
                order.append(comment.id)
                byID[comment.id] = comment
            }
        }
        return order.compactMap { byID[$0] }
    }

    func merged(with other: DpComment) -> DpComment {
        func richer(_ a: String, _ b: String) -> String { b.count > a.count ? b : a }
        var images = self.images
        for image in other.images where !images.contains(image) { images.append(image) }
        var titles = self.titles
        for title in other.titles where !titles.contains(title) { titles.append(title) }
        return DpComment(
            id: id,
            user: richer(user, other.user),
            avatar: avatar.isEmpty ? other.avatar : avatar,
            content: richer(content, other.content),
            quote: richer(quote, other.quote),
            agree: max(agree, other.agree),
            disagree: max(disagree, other.disagree),
            ip: ip.isEmpty ? other.ip : ip,
            time: max(time, other.time),
            images: images,
            audio: audio.isEmpty ? other.audio : audio,
            audioTime: max(audioTime, other.audioTime),
            floor: max(floor, other.floor),
            replyCount: max(replyCount, other.replyCount),
            titles: titles,
            replies: DpReply.normalized(replies + other.replies),
            isAuthor: isAuthor || other.isAuthor,
            replyTo: replyTo.isEmpty ? other.replyTo : replyTo,
            timeText: timeText.isEmpty ? other.timeText : timeText,
            location: location.isEmpty ? other.location : location
        )
    }
}

extension DpReply {
    /// 同 ID 合并字段（后到的媒体/作者标记/replyTo 不被先到的空值挡住），
    /// 保留首次出现顺序；多层回复已在上游拍平一层，不递归。
    static func normalized(_ replies: [DpReply]) -> [DpReply] {
        var order: [String] = []
        var byID: [String: DpReply] = [:]
        for reply in replies {
            let key = reply.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? DpComment.stableID(user: reply.user, content: reply.content, time: reply.time,
                                     floor: reply.floor, images: reply.images, audio: reply.audio)
                : reply.id
            if let existing = byID[key] {
                var images = existing.images
                for image in reply.images where !images.contains(image) { images.append(image) }
                var titles = existing.titles
                for title in reply.titles where !titles.contains(title) { titles.append(title) }
                byID[key] = DpReply(
                    id: existing.id,
                    user: reply.user.count > existing.user.count ? reply.user : existing.user,
                    avatar: existing.avatar.isEmpty ? reply.avatar : existing.avatar,
                    content: reply.content.count > existing.content.count ? reply.content : existing.content,
                    quote: reply.quote.count > existing.quote.count ? reply.quote : existing.quote,
                    agree: max(existing.agree, reply.agree),
                    time: max(existing.time, reply.time),
                    floor: max(existing.floor, reply.floor),
                    titles: titles,
                    isAuthor: existing.isAuthor || reply.isAuthor,
                    replyTo: existing.replyTo.isEmpty ? reply.replyTo : existing.replyTo,
                    timeText: existing.timeText.isEmpty ? reply.timeText : existing.timeText,
                    location: existing.location.isEmpty ? reply.location : existing.location,
                    ip: existing.ip.isEmpty ? reply.ip : existing.ip,
                    images: images,
                    audio: existing.audio.isEmpty ? reply.audio : existing.audio,
                    audioTime: max(existing.audioTime, reply.audioTime)
                )
            } else {
                order.append(key)
                byID[key] = reply
            }
        }
        return order.compactMap { byID[$0] }
    }
}

extension DpCounts {
    var normalized: DpCounts {
        DpCounts(all: max(0, all), img: max(0, img), audio: max(0, audio))
    }
}


struct SourceLine: Identifiable, Decodable, Hashable {
    let name: String
    let url: String
    let latency: Int
    let ok: Bool

    var id: String { url }

    enum CodingKeys: String, CodingKey { case name, url, latency, ok }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? ""
        url = container.flexString(.url) ?? ""
        latency = container.flexInt(.latency) ?? -1
        ok = (try? container.decodeIfPresent(Bool.self, forKey: .ok)) ?? false
    }

    init(name: String, url: String, latency: Int, ok: Bool) {
        self.name = name
        self.url = url
        self.latency = latency
        self.ok = ok
    }
}

struct SourceLinesResult: Decodable {
    let sourceName: String
    let current: String
    let lines: [SourceLine]

    enum CodingKeys: String, CodingKey { case sourceName, current, lines }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceName = container.flexString(.sourceName) ?? ""
        current = container.flexString(.current) ?? ""
        lines = (try? container.decodeIfPresent([SourceLine].self, forKey: .lines)) ?? []
    }

    init(sourceName: String, current: String, lines: [SourceLine]) {
        self.sourceName = sourceName
        self.current = current
        self.lines = lines
    }
}

struct SourceKeyResult: Decodable {
    let hasKey: Bool
    let keyHint: String

    enum CodingKeys: String, CodingKey { case hasKey, keyHint }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hasKey = (try? container.decodeIfPresent(Bool.self, forKey: .hasKey)) ?? false
        keyHint = container.flexString(.keyHint) ?? ""
    }
}

struct SimpleResult: Decodable {
    let ok: Bool
    init(from decoder: Decoder) throws { ok = true }
}

struct ChapterNote: Identifiable, Codable, Hashable {
    let id: String
    let chapterIndex: Int
    let quote: String
    let note: String
    let createdAt: Int

    enum CodingKeys: String, CodingKey { case id, chapterIndex, quote, note, createdAt }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.flexString(.id) ?? UUID().uuidString
        chapterIndex = container.flexInt(.chapterIndex) ?? 0
        quote = container.flexString(.quote) ?? ""
        note = container.flexString(.note) ?? ""
        createdAt = container.flexInt(.createdAt) ?? 0
    }

    init(id: String = UUID().uuidString, chapterIndex: Int, quote: String,
         note: String, createdAt: Int = Int(Date().timeIntervalSince1970)) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.quote = quote
        self.note = note
        self.createdAt = createdAt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(chapterIndex, forKey: .chapterIndex)
        try container.encode(quote, forKey: .quote)
        try container.encode(note, forKey: .note)
        try container.encode(createdAt, forKey: .createdAt)
    }
}

struct UpdateStarted: Decodable {
    let started: Bool
    let total: Int
    let reason: String?

    enum CodingKeys: String, CodingKey { case started, total, reason }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        started = (try? container.decodeIfPresent(Bool.self, forKey: .started)) ?? false
        total = container.flexInt(.total) ?? 0
        reason = container.flexString(.reason)
    }
}

struct UpdatedBook: Decodable, Hashable {
    let name: String
    let before: Int
    let after: Int

    enum CodingKeys: String, CodingKey { case name, before, after }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? "未命名"
        before = container.flexInt(.before) ?? 0
        after = container.flexInt(.after) ?? 0
    }

    var added: Int { max(0, after - before) }
}

struct UpdateFailure: Decodable, Hashable {
    let name: String
    let error: String

    enum CodingKeys: String, CodingKey { case name, error }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = container.flexString(.name) ?? "未命名"
        error = container.flexString(.error) ?? ""
    }
}

struct UpdateStatus: Decodable {
    let running: Bool
    let total: Int
    let checked: Int
    let updatedBooks: [UpdatedBook]
    let failedBooks: [UpdateFailure]
    let lastCheckTime: Int

    enum CodingKeys: String, CodingKey { case running, total, checked, updatedBooks, failedBooks, lastCheckTime }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        running = (try? container.decodeIfPresent(Bool.self, forKey: .running)) ?? false
        total = container.flexInt(.total) ?? 0
        checked = container.flexInt(.checked) ?? 0
        updatedBooks = (try? container.decodeIfPresent([UpdatedBook].self, forKey: .updatedBooks)) ?? []
        failedBooks = (try? container.decodeIfPresent([UpdateFailure].self, forKey: .failedBooks)) ?? []
        lastCheckTime = container.flexInt(.lastCheckTime) ?? 0
    }
}
