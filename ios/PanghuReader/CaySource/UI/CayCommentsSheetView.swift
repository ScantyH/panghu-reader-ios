import SwiftUI

/// 孤岛 `CommentsSheet`（E1 字段：runner / book / chapter / target / embedded / pager /
/// isVisible / model / panelActive）的 SwiftUI 落地。
/// `target` 对应孤岛 `CommentTarget`：段评（paragraph）/ 本章说（chapter）/ 作者说（authorNote）。
@MainActor
final class CayCommentModel: ObservableObject {
    @Published var comments: [CayComment] = []
    @Published var total: Int?
    @Published var hasMore = false
    @Published var loading = false
    @Published var error: String?
    @Published var authorNote: CayAuthorNote?

    let engine: CaySourceEngine
    let book: CayBookMeta
    let chapter: CayChapterMeta
    let target: CayCommentTarget
    private var pager: CayCommentPager?
    private var started = false

    init(engine: CaySourceEngine, book: CayBookMeta, chapter: CayChapterMeta, target: CayCommentTarget) {
        self.engine = engine
        self.book = book
        self.chapter = chapter
        self.target = target
    }

    func start() async {
        guard !started else { return }
        started = true
        let engine = self.engine
        let book = self.book
        let chapter = self.chapter
        let pager: CayCommentPager
        switch target {
        case .paragraph(let index, _):
            pager = CayCommentPager { page, cursor in
                await engine.paragraphList(book: book, chapter: chapter, paragraph: index,
                                          key: nil, page: page, cursor: cursor)
            }
            pager.passesCursor = true
        case .chapter:
            pager = CayCommentPager { page, _ in
                await engine.chapterComments(book: book, chapter: chapter, page: page)
            }
            pager.passesCursor = false
        case .authorNote:
            pager = CayCommentPager { page, _ in
                await engine.authorNoteComments(book: book, chapter: chapter, page: page) ?? CayCommentPage()
            }
            pager.passesCursor = false
            authorNote = await engine.authorNote(book: book, chapter: chapter)
        }
        self.pager = pager
        pager.onChange = { [weak self] in
            Task { @MainActor in self?.sync() }
        }
        await pager.refresh()
    }

    func loadMore() async {
        await pager?.loadMore()
    }

    private func sync() {
        guard let pager else { return }
        comments = pager.comments
        total = pager.total
        hasMore = pager.hasMore
        loading = pager.isLoading
        error = pager.error
    }
}

@MainActor
struct CayCommentsSheetView: View {
    @ObservedObject private var styleStore = CayStyleStore.shared
    @StateObject private var model: CayCommentModel
    let onClose: () -> Void

    init(engine: CaySourceEngine, book: CayBookMeta, chapter: CayChapterMeta,
         target: CayCommentTarget, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: CayCommentModel(
            engine: engine, book: book, chapter: chapter, target: target
        ))
        self.onClose = onClose
    }

    private var style: CayStyle { styleStore.style }
    private var theme: CayTheme { CayTheme(style: style) }
    private var emoji: CayEmojiSpec? { model.engine.emojiSpec }

    private var panelSize: CayCommentPanelSize {
        switch model.target {
        case .paragraph: return style.paragraphPanelSize
        case .chapter: return style.chapterPanelSize
        case .authorNote: return style.authorPanelSize
        }
    }

    private var title: String {
        switch model.target {
        case .paragraph: return "段评"
        case .chapter: return "本章说"
        case .authorNote: return "作者的话"
        }
    }

    var body: some View {
        CayCommentPanelView(title: title, panelSize: panelSize,
                            swipeToClose: style.commentSwipeClose, theme: theme,
                            onClose: onClose) {
            content
        }
        .task { await model.start() }
    }

    @ViewBuilder
    private var content: some View {
        if case .paragraph(_, let quote) = model.target, !quote.isEmpty {
            CayCommentQuoteView(quote: quote, theme: theme)
                .padding(.bottom, 4)
        }
        if case .authorNote = model.target, let note = model.authorNote {
            CayAuthorNoteView(note: note, style: style.authorNoteStyle, theme: theme,
                              emoji: emoji, fontSize: style.commentFontSize)
                .padding(.bottom, 4)
        }
        if model.loading && model.comments.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                Text("加载中…").foregroundStyle(theme.secondary)
            }.padding(.vertical, 20)
        }
        if let error = model.error, model.comments.isEmpty {
            VStack(spacing: 10) {
                Text(error).font(.system(size: 13)).foregroundStyle(.red)
                Button("重试") { Task { await model.loadMore() } }
            }.padding(.vertical, 20)
        }
        if !model.loading && model.comments.isEmpty && model.error == nil {
            Text("暂无评论").font(.system(size: 14)).foregroundStyle(theme.secondary)
                .padding(.vertical, 24)
        }
        ForEach(model.comments) { comment in
            VStack(spacing: 0) {
                CayCommentRowView(
                    comment: comment,
                    style: CayCommentRowStyle(
                        fontSize: style.commentFontSize,
                        weight: style.commentWeight,
                        showsAvatar: style.commentShowsAvatar,
                        showsBadge: style.commentShowsBadge
                    ),
                    theme: theme,
                    emoji: emoji,
                    replyContent: replyContent(for: comment)
                )
                Divider().opacity(0.25)
            }
        }
        if model.hasMore && !model.comments.isEmpty {
            Button {
                Task { await model.loadMore() }
            } label: {
                if model.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Text("加载更多").font(.system(size: 14, weight: .medium))
                }
            }
            .foregroundStyle(theme.accent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .buttonStyle(.plain)
        }
    }

    private func replyContent(for comment: CayComment) -> (() -> AnyView)? {
        guard model.engine.hasReplies, comment.replyCount > 0 else { return nil }
        let engine = model.engine
        let book = model.book
        let chapter = model.chapter
        let paragraph: Int? = {
            if case .paragraph(let index, _) = model.target { return index }
            return comment.paragraph
        }()
        let style = self.style
        let theme = self.theme
        let emoji = self.emoji
        return {
            AnyView(CayReplyThreadView(
                engine: engine, book: book, chapter: chapter, parent: comment,
                paragraph: paragraph, theme: theme, emoji: emoji,
                inlineCount: style.inlineReplies, fontSize: style.replyFontSize,
                avatarSize: style.replyAvatarSize, showsAvatar: style.replyShowsAvatar
            ))
        }
    }
}
