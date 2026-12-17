import Foundation

/// 把 Cay 协议结果映射到胖虎现有模型（DpMarker / DpComment / DpReply / ChapterCommentsPage /
/// DpPanelResult / DpRepliesResult / ParagraphDiscussion / AuthorNote / ChapterInteractionResult）。
/// 这样阅读器面板、段评气泡、本章说、作者说、楼中楼 UI 全部复用，不需要再写一套视图。
enum CayCommentAdapter {

    static func markers(_ counts: [CayParagraphCount]) -> [DpMarker] {
        DpMarker.normalized(counts.map {
            DpMarker(paragraph: $0.paragraph, count: $0.count, url: nil, hot: $0.hot, key: $0.key)
        })
    }

    /// 胖虎的 time 统一是毫秒；Cay 协议侧统一转成秒后在这里 ×1000。
    static func milliseconds(_ seconds: Int) -> Int {
        guard seconds > 0 else { return 0 }
        return min(seconds * 1000, 253_402_300_799_000)
    }

    static func content(_ text: String, emoji: DpEmojiConfig) -> String {
        emoji.pattern == DpEmojiConfig().pattern && emoji.map.isEmpty
            ? text : DpEmojiText.convert(text, config: emoji)
    }

    static func comment(_ source: CayComment, emoji: DpEmojiConfig) -> DpComment {
        var titles: [String] = []
        if !source.badge.isEmpty { titles.append(source.badge) }
        return DpComment(
            id: source.id,
            user: source.user,
            avatar: source.avatar,
            content: content(source.content, emoji: emoji),
            quote: "",
            agree: source.likes,
            disagree: 0,
            ip: "",
            time: milliseconds(source.time),
            images: source.images,
            audio: source.audio,
            audioTime: source.audioDuration,
            floor: 0,
            replyCount: source.replyCount,
            titles: titles,
            replies: source.replies.map { reply($0, emoji: emoji) },
            isAuthor: source.isAuthor,
            replyTo: source.replyTo,
            timeText: source.timeText,
            location: source.location,
            paragraph: source.paragraph
        )
    }

    static func reply(_ source: CayComment, emoji: DpEmojiConfig) -> DpReply {
        var titles: [String] = []
        if !source.badge.isEmpty { titles.append(source.badge) }
        return DpReply(
            id: source.id,
            user: source.user,
            avatar: source.avatar,
            content: content(source.content, emoji: emoji),
            quote: "",
            agree: source.likes,
            time: milliseconds(source.time),
            floor: 0,
            titles: titles,
            isAuthor: source.isAuthor,
            replyTo: source.replyTo,
            timeText: source.timeText,
            location: source.location,
            ip: "",
            images: source.images,
            audio: source.audio,
            audioTime: source.audioDuration
        )
    }

    static func comments(_ list: [CayComment], emoji: DpEmojiConfig) -> [DpComment] {
        DpComment.normalized(list.map { comment($0, emoji: emoji) })
    }

    /// 本章说 / 作者说评论分页（孤岛 chapter / authorNoteComments）。
    static func chapterCommentsPage(_ page: CayCommentPage, pageNumber: Int,
                                    emoji: DpEmojiConfig) -> ChapterCommentsPage {
        ChapterCommentsPage(
            comments: comments(page.comments, emoji: emoji),
            total: page.total ?? page.comments.count,
            page: max(1, pageNumber),
            hasMore: page.hasMore(page: pageNumber),
            isEnd: page.isEnd,
            cursor: page.cursor,
            failedParagraphs: []
        )
    }

    static func replies(_ page: CayCommentPage, emoji: DpEmojiConfig) -> DpRepliesResult {
        DpRepliesResult(
            replies: page.comments.map { reply($0, emoji: emoji) },
            total: page.total ?? page.comments.count,
            hasMore: page.hasMore(page: 1)
        )
    }

    static func authorNote(_ note: CayAuthorNote?, emoji: DpEmojiConfig) -> AuthorNote? {
        guard let note else { return nil }
        if note.text.isEmpty && note.images.isEmpty { return nil }
        return AuthorNote(
            text: content(note.text, emoji: emoji),
            time: milliseconds(note.time),
            timeText: note.timeText,
            images: note.images,
            user: note.user,
            avatar: note.avatar
        )
    }

    static func panel(_ page: CayCommentPage, pageNumber: Int, offset: Int, limit: Int,
                      paragraph: Int, emoji: DpEmojiConfig,
                      hasMoreOverride: Bool? = nil) -> DpPanelResult {
        let mapped = comments(page.comments, emoji: emoji)
        let all = page.comments.count
        let images = page.comments.reduce(0) { $0 + ($1.images.isEmpty ? 0 : 1) }
        let audio = page.comments.reduce(0) { $0 + ($1.audio.isEmpty ? 0 : 1) }
        return DpPanelResult(
            comments: mapped,
            total: page.total ?? mapped.count,
            offset: offset,
            limit: limit,
            hasMore: hasMoreOverride ?? page.hasMore(page: pageNumber),
            panelURL: "",
            html: "",
            counts: DpCounts(all: max(page.total ?? all, all), img: images, audio: audio),
            unavailableReason: "",
            isStaleCache: false
        )
    }

    /// 热评：按段聚合为 ParagraphDiscussion（marker + comments），与胖虎的 section/热评卡片对接。
    static func hotDiscussions(_ hot: [CayHotComment], counts: [CayParagraphCount],
                               emoji: DpEmojiConfig) -> [ParagraphDiscussion] {
        let countMap = Dictionary(uniqueKeysWithValues: counts.map { ($0.paragraph, $0) })
        var grouped: [Int: [DpComment]] = [:]
        for item in hot {
            grouped[item.paragraph, default: []].append(comment(item.comment, emoji: emoji))
        }
        let discussions = grouped.map { paragraph, comments -> ParagraphDiscussion in
            let info = countMap[paragraph]
            let marker = DpMarker(paragraph: paragraph,
                                  count: info?.count ?? comments.count,
                                  url: nil, hot: true, key: info?.key)
            return ParagraphDiscussion(marker: marker, comments: DpComment.normalized(comments))
        }
        return ParagraphDiscussion.normalized(discussions)
    }

    static func chapterInteraction(authorNote: CayAuthorNote?,
                                   authorNoteComments: CayCommentPage?,
                                   emoji: DpEmojiConfig,
                                   error: String? = nil) -> ChapterInteractionResult {
        var result = ChapterInteractionResult()
        result.authorNote = self.authorNote(authorNote, emoji: emoji)
        if let authorNoteComments {
            result.authorNoteComments = chapterCommentsPage(authorNoteComments, pageNumber: 1, emoji: emoji)
        }
        result.authorError = error
        return result
    }

    /// 楼中楼回复的 selector 字段：胖虎用 rootReviewId == 父评论 id。
    static func parentComment(id: String, user: String, paragraph: Int?) -> CayComment {
        CayComment(id: id, user: user, paragraph: paragraph)
    }
}
