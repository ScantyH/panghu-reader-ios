import SwiftUI

/// 弹出式段评面板（对齐孤岛 `CommentPanel`：不跳页、不用系统 sheet，
/// 阅读页内覆盖层 + 半屏/全屏两档 + 下滑关闭/上滑展开 + 点背景关闭）。
@MainActor
struct CayCommentPopupView: View {
    @ObservedObject private var styleStore = CayStyleStore.shared
    @StateObject private var model: CayCommentModel
    let onClose: () -> Void

    @State private var expanded: Bool
    @State private var dragY: CGFloat = 0
    @State private var closing = false

    init(engine: CaySourceEngine, book: CayBookMeta, chapter: CayChapterMeta,
         target: CayCommentTarget, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: CayCommentModel(
            engine: engine, book: book, chapter: chapter, target: target
        ))
        self.onClose = onClose
        let style = CayStyleStore.shared.style
        let size: CayCommentPanelSize
        switch target {
        case .paragraph: size = style.paragraphPanelSize
        case .chapter: size = style.chapterPanelSize
        case .authorNote: size = style.authorPanelSize
        }
        _expanded = State(initialValue: size == .full)
    }

    private var style: CayStyle { styleStore.style }
    private var theme: CayTheme { CayTheme(style: style) }
    private var emoji: CayEmojiSpec? { model.engine.emojiSpec }
    private var swipeToClose: Bool { style.commentSwipeClose }

    private var title: String {
        switch model.target {
        case .paragraph: return "段评"
        case .chapter: return "本章说"
        case .authorNote: return "作者的话"
        }
    }

    var body: some View {
        GeometryReader { geo in
            let fullHeight = geo.size.height * 0.92
            let halfHeight = min(max(geo.size.height * 0.5, 280), fullHeight)
            let height = expanded ? fullHeight : halfHeight
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { if swipeToClose { close() } }
                    .transition(.opacity)
                VStack(spacing: 0) {
                    handle
                    header
                    Divider().opacity(0.25)
                    content
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .frame(height: height, alignment: .top)
                .background(
                    UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous)
                        .fill(theme.background)
                        .ignoresSafeArea(edges: .bottom)
                )
                .offset(y: max(0, dragY))
                .gesture(dragGesture(full: fullHeight, half: halfHeight))
                .transition(.move(edge: .bottom))
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .task { await model.start() }
    }

    private var handle: some View {
        Capsule()
            .fill(theme.secondary.opacity(0.35))
            .frame(width: 36, height: 5)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    expanded.toggle()
                }
            }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.text)
            if let total = model.total, total > 0 {
                Text("\(total)")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondary)
            }
            Spacer()
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    expanded.toggle()
                }
            } label: {
                Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.secondary)
                    .frame(width: 30, height: 28)
            }
            .buttonStyle(.plain)
            Button("关闭", action: close)
                .font(.system(size: 15))
                .foregroundStyle(theme.accent)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if case .paragraph(_, let quote) = model.target, !quote.isEmpty {
                    CayCommentQuoteView(quote: quote, theme: theme)
                        .padding(.bottom, 6)
                }
                if case .authorNote = model.target, let note = model.authorNote {
                    CayAuthorNoteView(note: note, style: style.authorNoteStyle, theme: theme,
                                      emoji: emoji, fontSize: style.commentFontSize)
                        .padding(.bottom, 6)
                }
                if model.loading && model.comments.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("加载中…").foregroundStyle(theme.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
                if let error = model.error, model.comments.isEmpty {
                    VStack(spacing: 10) {
                        Text(error).font(.system(size: 13)).foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await model.loadMore() } }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
                if !model.loading && model.comments.isEmpty && model.error == nil {
                    Text("暂无评论")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.secondary)
                        .frame(maxWidth: .infinity)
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
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .scrollIndicators(.hidden)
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

    private func dragGesture(full: CGFloat, half: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard swipeToClose || value.translation.height > 0 else { return }
                dragY = max(0, value.translation.height)
            }
            .onEnded { value in
                let drag = value.translation.height
                if drag > 110 {
                    close()
                } else if drag < -40 && !expanded {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        expanded = true
                        dragY = 0
                    }
                } else {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                        dragY = 0
                    }
                }
            }
    }

    private func close() {
        guard !closing else { return }
        closing = true
        onClose()
    }
}
