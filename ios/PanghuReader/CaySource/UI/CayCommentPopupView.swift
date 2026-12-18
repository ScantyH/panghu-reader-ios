import SwiftUI

/// 段评面板（起点读书风格）：页面内弹出覆盖层，半屏/全屏两档（上滑展开/下滑关闭/点背景关闭）。
/// 结构：把手 → 居中标题 + 圆形关闭 → 热门/最新 标签 + 共 N 条 → 引用条 → 评论列表 → 装饰输入条。
@MainActor
struct CayCommentPopupView: View {
    enum SortMode { case hot, new }

    @ObservedObject private var styleStore = CayStyleStore.shared
    @StateObject private var model: CayCommentModel
    let onClose: () -> Void

    @State private var expanded: Bool
    @State private var dragY: CGFloat = 0
    @State private var closing = false
    @State private var sortMode: SortMode = .hot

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

    private var sortedComments: [CayComment] {
        switch sortMode {
        case .hot:
            return model.comments
        case .new:
            return model.comments.sorted {
                if $0.time != $1.time { return $0.time > $1.time }
                return $0.id > $1.id
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let fullHeight = geo.size.height * 0.92
            let halfHeight = min(max(geo.size.height * 0.5, 300), fullHeight)
            let height = expanded ? fullHeight : halfHeight
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { if swipeToClose { close() } }
                    .transition(.opacity)
                VStack(spacing: 0) {
                    // 拖拽只绑在把手+标题栏，列表区域滚动手势不会被抢
                    VStack(spacing: 0) {
                        handle
                        header
                    }
                    .contentShape(Rectangle())
                    .gesture(dragGesture(full: fullHeight, half: halfHeight))
                    tabsRow
                    Divider().opacity(0.18)
                    content
                    inputBar
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .frame(height: height, alignment: .top)
                .background(
                    UnevenRoundedRectangle(topLeadingRadius: 14, topTrailingRadius: 14, style: .continuous)
                        .fill(theme.background)
                        .ignoresSafeArea(edges: .bottom)
                )
                .offset(y: max(0, dragY))
                .transition(.move(edge: .bottom))
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .task { await model.start() }
    }

    // MARK: - 头部

    private var handle: some View {
        Capsule()
            .fill(theme.secondary.opacity(0.3))
            .frame(width: 34, height: 4)
            .padding(.top, 7)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    expanded.toggle()
                }
            }
    }

    private var header: some View {
        ZStack {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.text)
            HStack {
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                        .frame(width: 28, height: 28)
                        .background(theme.card, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.trailing, 14)
        }
        .frame(height: 36)
        .padding(.bottom, 2)
    }

    private var tabsRow: some View {
        HStack(spacing: 20) {
            tabButton("热门", .hot)
            tabButton("最新", .new)
            Spacer()
            if let total = model.total, total > 0 {
                Text("共 \(total) 条")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary.opacity(0.85))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    private func tabButton(_ text: String, _ mode: SortMode) -> some View {
        let selected = sortMode == mode
        return Button {
            sortMode = mode
        } label: {
            VStack(spacing: 4) {
                Text(text)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? theme.text : theme.secondary)
                Capsule()
                    .fill(selected ? theme.accent : Color.clear)
                    .frame(width: 16, height: 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 内容

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if case .paragraph(_, let quote) = model.target, !quote.isEmpty {
                    CayCommentQuoteView(quote: quote, theme: theme)
                        .padding(.top, 10)
                        .padding(.bottom, 2)
                }
                if case .authorNote = model.target, let note = model.authorNote {
                    CayAuthorNoteView(note: note, style: style.authorNoteStyle, theme: theme,
                                      emoji: emoji, fontSize: style.commentFontSize)
                        .padding(.top, 10)
                        .padding(.bottom, 2)
                }
                if model.loading && model.comments.isEmpty {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("加载中…").font(.system(size: 13)).foregroundStyle(theme.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                }
                if let error = model.error, model.comments.isEmpty {
                    VStack(spacing: 10) {
                        Text(error).font(.system(size: 13)).foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await model.loadMore() } }
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(theme.accent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
                if !model.loading && model.comments.isEmpty && model.error == nil {
                    Text("还没有人发表段评")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                }
                ForEach(sortedComments) { comment in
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
                        Rectangle()
                            .fill(theme.secondary.opacity(0.10))
                            .frame(height: 0.6)
                            .padding(.leading, style.commentShowsAvatar ? 44 : 0)
                    }
                }
                if model.hasMore && !model.comments.isEmpty {
                    Button {
                        Task { await model.loadMore() }
                    } label: {
                        HStack(spacing: 4) {
                            if model.loading {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("点击查看更多")
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            }
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary.opacity(0.8))
            Text("发条友善的段评…")
                .font(.system(size: 13.5))
                .foregroundStyle(theme.secondary.opacity(0.7))
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(theme.card, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .background(theme.background)
        .overlay(alignment: .top) { Divider().opacity(0.14) }
        .allowsHitTesting(false)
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
