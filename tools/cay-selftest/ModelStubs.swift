// 只为 Linux 自测提供项目模型的等价声明（字段与初始化签名严格照 ios/PanghuReader/Core/Models.swift、
// Features/Reader/ReaderExtras.swift 抄录）。iOS 构建不会用到这个文件。
import Foundation

struct DpMarker: Identifiable, Hashable {
    let paragraph: Int
    let count: Int
    let url: String?
    let hot: Bool
    let key: String?
    var id: Int { paragraph }
    init(paragraph: Int, count: Int, url: String? = nil, hot: Bool = false, key: String? = nil) {
        self.paragraph = paragraph; self.count = count; self.url = url
        self.hot = hot; self.key = key
    }
    static func normalized(_ markers: [DpMarker]) -> [DpMarker] { markers }
}
struct DpCard: Identifiable, Hashable {
    let paragraph: Int
    let src: String
    let alt: String
    var id: String { "\(paragraph)-\(src)" }
    static func normalized(_ cards: [DpCard]) -> [DpCard] { cards }
}
struct DpCommentsResult {
    let markers: [DpMarker]
    let cards: [DpCard]
    var cacheSavedAt: TimeInterval?
    init(markers: [DpMarker], cards: [DpCard], cacheSavedAt: TimeInterval? = nil) {
        self.markers = markers; self.cards = cards; self.cacheSavedAt = cacheSavedAt
    }
}
struct DpComment: Identifiable, Hashable {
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
    let replies: [DpReply]
    let isAuthor: Bool
    let replyTo: String
    let timeText: String
    let location: String
    let paragraph: Int?
    init(id: String, user: String, avatar: String, content: String, quote: String,
         agree: Int, disagree: Int, ip: String, time: Int, images: [String],
         audio: String, audioTime: Int, floor: Int, replyCount: Int, titles: [String],
         replies: [DpReply] = [], isAuthor: Bool = false, replyTo: String = "",
         timeText: String = "", location: String = "", paragraph: Int? = nil) {
        self.id = id; self.user = user; self.avatar = avatar; self.content = content
        self.quote = quote; self.agree = agree; self.disagree = disagree; self.ip = ip
        self.time = time; self.images = images; self.audio = audio; self.audioTime = audioTime
        self.floor = floor; self.replyCount = replyCount; self.titles = titles
        self.replies = replies; self.isAuthor = isAuthor; self.replyTo = replyTo
        self.timeText = timeText; self.location = location; self.paragraph = paragraph
    }
    static func normalized(_ comments: [DpComment]) -> [DpComment] { comments }
    static func stableID(user: String, content: String, time: Int, floor: Int,
                         images: [String], audio: String) -> String { "\(user)\(content)\(time)" }
}
struct DpReply: Identifiable, Hashable {
    let id: String
    let user: String
    let avatar: String
    let content: String
    let quote: String
    let agree: Int
    let time: Int
    let floor: Int
    let titles: [String]
    let isAuthor: Bool
    let replyTo: String
    let timeText: String
    let location: String
    let ip: String
    let images: [String]
    let audio: String
    let audioTime: Int
    init(id: String, user: String, avatar: String, content: String, quote: String,
         agree: Int, time: Int, floor: Int, titles: [String],
         isAuthor: Bool = false, replyTo: String = "", timeText: String = "",
         location: String = "", ip: String = "", images: [String] = [],
         audio: String = "", audioTime: Int = 0) {
        self.id = id; self.user = user; self.avatar = avatar; self.content = content
        self.quote = quote; self.agree = agree; self.time = time; self.floor = floor
        self.titles = titles; self.isAuthor = isAuthor; self.replyTo = replyTo
        self.timeText = timeText; self.location = location; self.ip = ip
        self.images = images; self.audio = audio; self.audioTime = audioTime
    }
    static func normalized(_ replies: [DpReply]) -> [DpReply] { replies }
}
struct DpRepliesResult {
    let replies: [DpReply]
    let total: Int
    let hasMore: Bool
    init(replies: [DpReply] = [], total: Int = 0, hasMore: Bool = false) {
        self.replies = replies; self.total = total; self.hasMore = hasMore
    }
}
struct ChapterCommentsPage {
    let comments: [DpComment]
    let total: Int
    let page: Int
    let hasMoreFlag: Bool?
    let isEnd: Bool?
    let cursor: String?
    let failedParagraphs: [Int]
    init(comments: [DpComment] = [], total: Int = 0, page: Int = 1,
         hasMore: Bool? = nil, isEnd: Bool? = nil, cursor: String? = nil,
         failedParagraphs: [Int] = []) {
        self.comments = comments; self.total = total; self.page = page
        self.hasMoreFlag = hasMore; self.isEnd = isEnd; self.cursor = cursor
        self.failedParagraphs = failedParagraphs
    }
    var hasMore: Bool { hasMoreFlag ?? !(isEnd ?? false) }
}
struct ChapterHotCommentsResult {
    let discussions: [ParagraphDiscussion]
    let failedParagraphs: [Int]
    init(discussions: [ParagraphDiscussion], failedParagraphs: [Int]) {
        self.discussions = discussions; self.failedParagraphs = failedParagraphs
    }
}
struct AuthorNote {
    let text: String
    let time: Int
    let timeText: String
    let images: [String]
    let user: String
    let avatar: String
    init(text: String = "", time: Int = 0, timeText: String = "",
         images: [String] = [], user: String = "", avatar: String = "") {
        self.text = text; self.time = time; self.timeText = timeText
        self.images = images; self.user = user; self.avatar = avatar
    }
    var isEmpty: Bool { text.isEmpty && images.isEmpty }
}
struct ChapterInteractionResult {
    var authorNote: AuthorNote?
    var authorNoteComments: ChapterCommentsPage?
    var authorError: String?
    static let empty = ChapterInteractionResult()
}
struct ParagraphDiscussion: Identifiable, Hashable {
    let marker: DpMarker
    let comments: [DpComment]
    var id: Int { marker.paragraph }
    static func normalized(_ list: [ParagraphDiscussion]) -> [ParagraphDiscussion] { list }
}
struct DpCounts: Hashable {
    let all: Int
    let img: Int
    let audio: Int
    init(all: Int, img: Int, audio: Int) { self.all = all; self.img = img; self.audio = audio }
}
struct DpPanelResult {
    let comments: [DpComment]
    let total: Int
    let offset: Int
    let limit: Int
    let hasMore: Bool
    let panelURL: String
    let html: String
    let counts: DpCounts
    var unavailableReason: String
    var isStaleCache: Bool
    init(comments: [DpComment] = [], total: Int = 0, offset: Int = 0, limit: Int = 10,
         hasMore: Bool = false, panelURL: String = "", html: String = "", counts: DpCounts,
         unavailableReason: String = "", isStaleCache: Bool = false) {
        self.comments = comments; self.total = total; self.offset = offset; self.limit = limit
        self.hasMore = hasMore; self.panelURL = panelURL; self.html = html; self.counts = counts
        self.unavailableReason = unavailableReason; self.isStaleCache = isStaleCache
    }
}
struct DpEmojiConfig: Hashable {
    var pattern: String = #"\[fn=(\d+)\]"#
    var map: [String: String] = [:]
    var imageTemplate: String = ""
    static let qidianFn = DpEmojiConfig()
}
enum DpEmojiText {
    static func convert(_ text: String, config: DpEmojiConfig = .qidianFn) -> String { text }
}
