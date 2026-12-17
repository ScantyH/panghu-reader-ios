import SwiftUI

/// 孤岛 `ReplyThread`：楼中楼。
/// E1 字段：runner / book / chapter / comment / paragraph / inlineCount / fontSize / css /
/// avatarSize / pager / expanded / isVisible；Style：fontSize / avatarSize。
/// 口径：父评论 `replyCount > 0` 且书源声明了 `comments.replies` 才创建；
/// 默认先展示 `inlineCount` 条，点击“查看全部”才加载独立回复接口的分页。
@MainActor
final class CayReplyModel: ObservableObject {
    @Published var replies: [CayComment] = []
    @Published var hasMore = false
    @Published var loading = false
    @Published var error: String?
    @Published var expanded = false

    private let engine: CaySourceEngine
    private let book: CayBookMeta
    private let chapter: CayChapterMeta
    private let parent: CayComment
    private let paragraph: Int?
    private var pager: CayCommentPager?

    init(engine: CaySourceEngine, book: CayBookMeta, chapter: CayChapterMeta,
         parent: CayComment, paragraph: Int?) {
        self.engine = engine
        self.book = book
        self.chapter = chapter
        self.parent = parent
        self.paragraph = paragraph
        self.replies = parent.replies
        self.hasMore = parent.replyCount > parent.replies.count
    }

    var visibleReplies: [CayComment] {
        replies
    }

    func toggle(inlineCount: Int) async {
        if expanded {
            expanded = false
            return
        }
        expanded = true
        if pager == nil {
            let engine = self.engine
            let book = self.book
            let chapter = self.chapter
            let parent = self.parent
            let paragraph = self.paragraph
            let pager = CayCommentPager { page, _ in
                await engine.replies(book: book, chapter: chapter, parent: parent,
                                     paragraph: paragraph, page: page)
            }
            pager.passesCursor = false
            pager.onChange = { [weak self] in
                Task { @MainActor in self?.sync(pager) }
            }
            self.pager = pager
            await pager.refresh()
        } else if let pager, pager.comments.isEmpty, !pager.isLoading {
            await pager.refresh()
        }
    }

    func loadMore() async {
        await pager?.loadMore()
    }

    private func sync(_ pager: CayCommentPager) {
        replies = pager.comments
        hasMore = pager.hasMore
        loading = pager.isLoading
        error = pager.error
    }
}

@MainActor
struct CayReplyThreadView: View {
    @StateObject private var model: CayReplyModel
    private let theme: CayTheme
    private let emoji: CayEmojiSpec?
    private let inlineCount: Int
    private let fontSize: Double
    private let avatarSize: Double
    private let showsAvatar: Bool
    private let parent: CayComment

    init(engine: CaySourceEngine, book: CayBookMeta, chapter: CayChapterMeta,
         parent: CayComment, paragraph: Int?, theme: CayTheme, emoji: CayEmojiSpec?,
         inlineCount: Int, fontSize: Double, avatarSize: Double, showsAvatar: Bool) {
        _model = StateObject(wrappedValue: CayReplyModel(
            engine: engine, book: book, chapter: chapter, parent: parent, paragraph: paragraph
        ))
        self.theme = theme
        self.emoji = emoji
        self.inlineCount = max(0, inlineCount)
        self.fontSize = fontSize
        self.avatarSize = avatarSize
        self.showsAvatar = showsAvatar
        self.parent = parent
    }

    private var visible: [CayComment] {
        if model.expanded { return model.replies }
        return Array(model.replies.prefix(inlineCount))
    }

    private var remainingCount: Int {
        max(parent.replyCount, model.replies.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(visible) { reply in
                CayCommentRowView(
                    comment: reply,
                    style: CayCommentRowStyle(fontSize: fontSize, weight: "regular",
                                              showsAvatar: showsAvatar, showsBadge: false,
                                              avatarSize: avatarSize),
                    theme: theme,
                    emoji: emoji
                )
            }
            if model.loading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("加载中…").font(.system(size: fontSize - 1)).foregroundStyle(theme.secondary)
                }
            }
            if let error = model.error, !error.isEmpty {
                Text(error).font(.system(size: fontSize - 1)).foregroundStyle(.red)
            }
            HStack(spacing: 12) {
                if parent.replyCount > 0 {
                    Button(model.expanded ? "收起" : "查看全部 \(remainingCount) 条回复") {
                        Task { await model.toggle(inlineCount: inlineCount) }
                    }
                    .font(.system(size: fontSize - 1, weight: .medium))
                    .foregroundStyle(theme.accent)
                }
                if model.expanded && model.hasMore && !model.loading {
                    Button("加载更多回复") {
                        Task { await model.loadMore() }
                    }
                    .font(.system(size: fontSize - 1, weight: .medium))
                    .foregroundStyle(theme.accent)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 6)
        .overlay(alignment: .leading) {
            Rectangle().fill(theme.secondary.opacity(0.2)).frame(width: 2)
        }
    }
}
