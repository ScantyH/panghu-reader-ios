import SwiftUI
import AVFoundation
import WebKit

/// 段评 / 本章说 / 热评面板：对齐网页版的「全部 / 配图 / 配音 + 排序 + 楼中楼」，
/// 拿不到 JSON 时退回后端代理的原网页（WKWebView），保证起点面板的交互仍然可用。
@MainActor
struct DpPanelView: View {
    @Environment(\.dismiss) private var dismiss

    let provider: any ReaderDataProvider
    let book: Book
    let index: Int
    let marker: DpMarker
    let quote: String
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    var cards: [DpCard] = []

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    private struct ReplyState {
        var items: [DpReply] = []
        var total = 0
        var page = 1
        var hasMore = false
        var open = false
        var loading = false
        /// 优化2：楼中楼拉取失败原因。失败显式提示+重试，
        /// 不用「暂无回复」冒充真空。
        var error: String?
    }

    @State private var comments: [DpComment] = []
    @State private var total = 0
    @State private var counts: DpCounts = .zero
    @State private var hasMore = false
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?
    /// 优化2：error 来自加载更多（重试续拉下一页）还是首屏/
    /// 刷新（重试整页重拉）；已有评论时失败只提示不清空。
    @State private var loadMoreFailed = false
    @State private var tab = "all"
    @State private var sort = "default"
    @State private var panelHTML = ""
    @State private var panelURL = ""
    @State private var panelReloadToken = 0
    @State private var webLoaded = false
    @State private var replies: [String: ReplyState] = [:]
    @State private var rawFetchedCount = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration = 0

    var body: some View {
        NavigationStack {
            Group {
                if !panelHTML.isEmpty || !panelURL.isEmpty {
                    webPanel
                } else if provider.commentCapabilityState == .unsupported, comments.isEmpty {
                    // 优化6：书源不支持段评就明说原因，不套「连不上
                    // 服务」+重试冒充可恢复（重试永远不会有数据）。
                    EmptyStateView(
                        icon: "text.bubble",
                        title: "该书源不支持段评",
                        message: provider.commentsUnsupportedReason
                            ?? provider.commentsUnavailableMessage
                    )
                } else if let error, comments.isEmpty {
                    ErrorState(message: error) { startLoad(reset: true) }
                } else {
                    nativePanel
                }
            }
            .navigationTitle("段评")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        startLoad(reset: true, force: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .background { PanghuGlassBackground() }
            .toolbarBackground(.hidden, for: .navigationBar)
            .scrollContentBackground(.hidden)
            .task { startLoad(reset: true) }
            .onDisappear {
                loadGeneration += 1
                loadTask?.cancel()
                loadTask = nil
            }
        }
        // 1.9.153：纯液态玻璃底，不再用 sheetFill 实色盖住玻璃。
        .presentationBackground { PanghuGlassBackground() }
        .preferredColorScheme(resolvedPalette.isDark ? .dark : .light)
        .tint(resolvedPalette.accent)
    }

    private func startLoad(reset: Bool, force: Bool = false) {
        if !reset {
            guard !loading, !loadingMore, hasMore else { return }
        }
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        loadTask = Task {
            await load(reset: reset, force: force, generation: generation)
            if loadGeneration == generation { loadTask = nil }
        }
    }

    // MARK: - 网页兜底

    private var webPanel: some View {
        Group {
            if let url = provider.dpPageURL(panelURL: panelURL,
                                            theme: resolvedPalette.isDark ? "dark" : "light",
                                            background: resolvedPalette.sheetFill.hexString) {
                ZStack {
                    if let snapshot = DpWebPrefetcher.shared.snapshot(for: url) {
                        Image(uiImage: snapshot)
                            .resizable()
                            .scaledToFill()
                            .clipped()
                    } else {
                        Rectangle().fill(resolvedPalette.sheetFill)
                    }
                    DpWebView(
                        url: url,
                        injectTheme: provider.kind == .local,
                        dark: resolvedPalette.isDark,
                        backgroundHex: resolvedPalette.sheetFill.hexString,
                        textHex: resolvedPalette.text.hexString,
                        reloadToken: panelReloadToken,
                        onLoaded: { webLoaded = true }
                    )
                    .opacity(webLoaded ? 1 : 0)
                }
            } else if !panelHTML.isEmpty {
                DpWebView(html: panelHTML)
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .onChange(of: panelURL) { _ in webLoaded = false }
        .onChange(of: panelReloadToken) { _ in webLoaded = false }
    }

    // MARK: - 原生面板

    private var nativePanel: some View {
        ScrollView {
            // 六期 comment 区域：无自定义文档时 fallback 原生逐字不变；
            // 网页兜底面板（webPanel）不在布局内，照常走原路。
            LayoutAreaHost(
                area: .comment,
                slots: [
                    LayoutSlot("header") { header },
                    LayoutSlot.when(!quote.isEmpty, "quote") {
                        QuoteOriginalCard(text: quote, theme: theme, palette: resolvedPalette)
                    },
                    LayoutSlot("list") { commentList },
                ],
                context: commentLayoutContext,
                nightOverride: resolvedPalette.isDark
            ) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    header
                    if !quote.isEmpty {
                        QuoteOriginalCard(text: quote, theme: theme, palette: resolvedPalette)
                    }
                    commentList
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
            .readerCSSRegion(.comment, part: "body", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "count": String(total), "tab": tab, "paragraph": String(marker.paragraph)])
        }
        .scrollContentBackground(.hidden)
    }

    private var commentLayoutContext: LayoutContext {
        var context = LayoutContext(area: .comment)
        context.book = LayoutContext.bookObject(book)
        context.chapter = ["index": .number(Double(index))]
        context.params = [
            "quote": .string(quote),
            "total": .number(Double(total)),
            "tab": .string(tab),
        ]
        return context
    }

    @ViewBuilder
    private var commentList: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
                if loading, comments.isEmpty {
                    Text("正在加载评论…")
                        .font(.footnote)
                        .foregroundStyle(resolvedPalette.secondaryText)
                }
                if !loading || !comments.isEmpty {
                    Text("共 \(total) 条 · 已显示 \(comments.count) 条")
                        .font(.caption2)
                        .foregroundStyle(resolvedPalette.secondaryText)
                }

                if comments.isEmpty, let error {
                    Text(error).font(.footnote).foregroundStyle(resolvedPalette.secondaryText)
                }
                if !comments.isEmpty, let error {
                    // 优化2：刷新/加载更多失败保留已有段评，
                    // 显式提示这一页没拉到并可重试，不静默。
                    HStack(spacing: 8) {
                        Text("段评加载失败：\(error)")
                            .font(.footnote)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Button("重试") {
                            if loadMoreFailed {
                                startLoad(reset: false)
                            } else {
                                startLoad(reset: true, force: true)
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                        .disabled(loading || loadingMore)
                    }
                }
                if !loading, comments.isEmpty, error == nil {
                    // 真空态（接口成功返回 0 条，如配图/配音类
                    // 本就 0 条）：明说暂无，不套加载失败。
                    Text(tab == "all" ? "暂无段评" : "这一类暂无段评")
                        .font(.footnote)
                        .foregroundStyle(resolvedPalette.secondaryText)
                }

                ForEach(comments) { comment in
                    DpCommentCard(
                        comment: comment,
                        theme: theme,
                        palette: resolvedPalette,
                        mediaURL: { provider.mediaURL($0) },
                        // 孤岛口径：replyCount>0 才建楼中楼区（内嵌回复同理）；
                        // 0 回复不给可点空入口。
                        onReplies: ((comment.replyCount > 0 || !comment.replies.isEmpty)
                            && (provider.supportsCommentReplies || !comment.replies.isEmpty))
                            ? { Task { await toggleReplies(comment) } }
                            : nil
                    )
                    .readerCSSRegion(.comment, part: "card", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "user": comment.user, "likes": String(comment.agree), "replies": String(comment.replyCount), "author": comment.isAuthor ? "1" : "0"])
                    .onAppear {
                        if comment.id == comments.last?.id, hasMore, !loadingMore, !loading {
                            startLoad(reset: false)
                        }
                    }
                    if let state = replies[comment.id], state.open {
                        replyList(comment: comment, state: state)
                    }
                }

                if loadingMore {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 8)
                } else if hasMore {
                    Button {
                        startLoad(reset: false)
                    } label: {
                        Text("加载更多段评")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                tabButton("all", "全部", counts.all)
                tabButton("img", "配图", counts.img)
                tabButton("audio", "配音", counts.audio)
                Spacer()
                Menu {
                    sortButton("default", "推荐排序")
                    sortButton("hot", "按热度")
                    sortButton("new", "按时间")
                    sortButton("floor", "按楼层")
                } label: {
                    HStack(spacing: 3) {
                        Text(sortLabel).font(.caption)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(resolvedPalette.text.opacity(0.07), in: Capsule())
                }
            }
        }
    }

    private func tabButton(_ value: String, _ title: String, _ count: Int) -> some View {
        Button {
            guard tab != value else { return }
            tab = value
            startLoad(reset: true)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if count > 0 { Text("\(count)").opacity(0.65) }
            }
            .font(.caption.weight(tab == value ? .semibold : .regular))
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(tab == value ? resolvedPalette.accent.opacity(0.20) : resolvedPalette.text.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func sortButton(_ value: String, _ title: String) -> some View {
        Button {
            guard sort != value else { return }
            sort = value
            startLoad(reset: true)
        } label: {
            Label(title, systemImage: sort == value ? "checkmark" : "")
        }
    }

    private var sortLabel: String {
        switch sort {
        case "hot": return "按热度"
        case "new": return "按时间"
        case "floor": return "按楼层"
        default: return "推荐排序"
        }
    }

    private func replyList(comment: DpComment, state: ReplyState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.loading && state.items.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                if let replyError = state.error {
                    // 优化2：楼中楼失败显式提示+重试，已有回复
                    // 保留；不用「暂无回复」冒充真空。
                    HStack(spacing: 8) {
                        Text("回复加载失败：\(replyError)")
                            .font(.caption2)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Button("重试") {
                            Task {
                                await fetchReplies(
                                    comment: comment,
                                    page: state.items.isEmpty
                                        ? 1 : state.page + 1,
                                    replace: state.items.isEmpty)
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if state.items.isEmpty, state.error == nil {
                    // 1.9.131：直拉拿不到回复时如实显示空态，不留空白。
                    Text("暂无回复")
                        .font(.caption2)
                        .foregroundStyle(resolvedPalette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(Array(DpReply.normalized(state.items).enumerated()), id: \.offset) { _, reply in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(reply.user).font(.caption2.weight(.semibold))
                                // 优化4 replies 子选择器：用户名 .user。
                                .readerCSSRegion(.replies, part: "user", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "text": reply.user, "user": reply.user, "likes": String(reply.agree), "author": reply.isAuthor ? "1" : "0", "replyTo": reply.replyTo])
                            if reply.isAuthor { authorBadge }
                            ForEach(reply.titles, id: \.self) { title in
                                Text(title).font(.system(size: 9)).padding(.horizontal, 4)
                                    .background(resolvedPalette.text.opacity(0.1), in: Capsule())
                            }
                            Spacer()
                            HStack(spacing: 2) {
                                Image(systemName: "hand.thumbsup").font(.system(size: 9))
                                Text(SharedNumberFormatters.likes(reply.agree))
                            }
                            .font(.system(size: 10))
                            .foregroundStyle(resolvedPalette.secondaryText)
                        }
                        if !reply.replyTo.isEmpty {
                            Text("回复 @\(reply.replyTo)")
                                .font(.caption2).foregroundStyle(resolvedPalette.accent)
                        }
                        if !reply.quote.isEmpty {
                            Text("「\(DpEmojiText.convert(reply.quote))」").font(.caption2).foregroundStyle(resolvedPalette.secondaryText).lineLimit(2)
                        }
                        Text(reply.displayText).font(.footnote).foregroundStyle(resolvedPalette.text)
                            // 优化4 replies 子选择器：正文 .text。
                            .readerCSSRegion(.replies, part: "text", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "text": reply.displayText, "user": reply.user, "likes": String(reply.agree), "author": reply.isAuthor ? "1" : "0", "replyTo": reply.replyTo])
                        if !reply.images.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(reply.images.enumerated()), id: \.offset) { _, image in
                                        AsyncImage(url: provider.mediaURL(image)) { phase in
                                            if let image = phase.image {
                                                image.resizable().scaledToFill()
                                            } else {
                                                resolvedPalette.text.opacity(0.06)
                                            }
                                        }
                                        .frame(width: 96, height: 76)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                }
                            }
                        }
                        if !reply.audio.isEmpty, let url = provider.mediaURL(reply.audio) {
                            DpAudioButton(url: url, seconds: reply.audioTime, tint: resolvedPalette.accent)
                        }
                        replyMeta(reply)
                    }
                    .padding(.vertical, 4)
                    .readerCSSRegion(.replies, part: "card", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "user": reply.user, "likes": String(reply.agree), "author": reply.isAuthor ? "1" : "0", "replyTo": reply.replyTo])
                }
                if state.hasMore, state.error == nil {
                    Button {
                        Task { await loadMoreReplies(comment) }
                    } label: {
                        Text("加载更多回复").font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.leading, 34)
        .padding(.vertical, 4)
    }

    private var authorBadge: some View {
        Text("作者")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(resolvedPalette.accent)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
    }

    @ViewBuilder
    private func replyMeta(_ reply: DpReply) -> some View {
        let parts = [reply.displayLocation,
                     reply.timeText.isEmpty ? DpCommentCard.timeText(reply.time) : reply.timeText]
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.system(size: 10))
                .foregroundStyle(resolvedPalette.secondaryText)
        }
    }

    // MARK: - 数据

    private func load(reset: Bool, force: Bool = false, generation: Int) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && loadGeneration == generation
        }
        let identity = provider.commentCacheIdentity
        let snapshotTab = tab
        let snapshotSort = sort
        if reset {
            loading = true
            error = nil
            loadMoreFailed = false
            comments = []
            rawFetchedCount = 0
            total = 0
            counts = .zero
            hasMore = false
            panelHTML = ""
            panelURL = ""
            webLoaded = false
            panelReloadToken += 1
            replies = [:]
            if !force,
               let cached = await ReaderCache.loadDpPanelAsync(
                   bookUrl: book.bookUrl, index: index,
                   paragraph: marker.paragraph, tab: snapshotTab, sort: snapshotSort,
                   identity: identity, panelURL: marker.url
               ) {
                guard isCurrent() else { return }
                comments = DpComment.normalized(cached.comments)
                rawFetchedCount = cached.comments.count
                total = cached.total
                counts = DpCounts(all: cached.all, img: cached.img, audio: cached.audio).normalized
                hasMore = cached.hasMore
                if cached.isFresh(tab: snapshotTab) {
                    loading = false
                    loadingMore = false
                    return
                }
                // 过期缓存先显示，下面静默刷新第一页。
            }
        } else {
            guard !loading, !loadingMore else { return }
            loadingMore = true
            error = nil
            loadMoreFailed = false
        }
        defer {
            if isCurrent() {
                loading = false
                loadingMore = false
            }
        }
        guard await CommentRequestLimiter.shared.acquire(priority: .current) else { return }
        let result: DpPanelResult
        do {
            // 面板请求 8 秒超时，不无限转圈；超时走错误态可重试。
            result = try await withThrowingTaskGroup(of: DpPanelResult.self) { group in
                group.addTask {
                    try await provider.paragraphCommentPanel(
                index: index,
                paragraph: marker.paragraph,
                offset: reset ? 0 : rawFetchedCount,
                limit: reset ? 10 : 6,
                tab: snapshotTab,
                sort: snapshotSort,
                panelURLHint: marker.url,
                forceRefresh: force,
                priority: .current
                    )
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 8_000_000_000)
                    throw URLError(.timedOut)
                }
                guard let first = try await group.next() else { throw URLError(.timedOut) }
                group.cancelAll()
                return first
            }
        } catch {
            CommentRequestLimiter.shared.release()
            if isCurrent() {
                // 优化2：首屏/刷新/加载更多任一失败都显式
                // 记错；已有评论保留（过期缓存先上屏时刷新
                // 失败不再静默装新鲜），界面提示+重试。
                self.error = error.localizedDescription
                loadMoreFailed = !reset
            }
            return
        }
        CommentRequestLimiter.shared.release()
        guard isCurrent() else { return }
        if !result.comments.isEmpty || result.total == 0 && result.unavailableReason.isEmpty {
            let page = DpComment.normalized(result.comments)
            comments = reset ? page : DpComment.normalized(comments + page)
            rawFetchedCount = reset ? result.comments.count : rawFetchedCount + result.comments.count
            total = max(result.total, comments.count)
            if reset { counts = result.counts.normalized }
            hasMore = result.hasMore
            panelHTML = ""
            panelURL = ""
            ReaderCache.saveDpPanel(
                bookUrl: book.bookUrl, index: index,
                paragraph: marker.paragraph, tab: snapshotTab, sort: snapshotSort,
                comments: comments, total: total, counts: counts, hasMore: hasMore,
                identity: identity, panelURL: marker.url
            )
            // 接口成功返回 0 条是真空态（配图/配音类可为 0），
            // 不再套「没有取到段评内容」假失败。
            error = nil
            loadMoreFailed = false
        } else if !result.html.isEmpty {
            panelHTML = result.html
            panelURL = result.panelURL
        } else if !result.panelURL.isEmpty {
            panelURL = result.panelURL
        } else if reset, comments.isEmpty {
            error = provider.commentsUnavailableMessage
            loadMoreFailed = false
        } else if !comments.isEmpty {
            // 优化2：这一页拿不到原生段评（htmlOnly/不支持等）
            // 且无网页兜底时显式提示，已有评论保留可重试。
            error = provider.commentsUnavailableMessage
            loadMoreFailed = !reset
        }
    }

    private func toggleReplies(_ comment: DpComment) async {
        var state = replies[comment.id] ?? ReplyState()
        if state.open {
            state.open = false
            replies[comment.id] = state
            return
        }
        state.open = true
        if !comment.replies.isEmpty {
            state.items = DpReply.normalized(comment.replies)
            state.total = comment.replies.count
            state.hasMore = false
            state.loading = false
            replies[comment.id] = state
            return
        }
        if !state.items.isEmpty {
            // 1.9.131：前面点开拉过的回复还在内存里，直接展开，不重复请求。
            state.loading = false
            replies[comment.id] = state
            return
        }
        state.loading = true
        replies[comment.id] = state
        await fetchReplies(comment: comment, page: 1, replace: true)
    }

    private func loadMoreReplies(_ comment: DpComment) async {
        let state = replies[comment.id] ?? ReplyState()
        await fetchReplies(comment: comment, page: state.page + 1, replace: false)
    }

    private func fetchReplies(comment: DpComment, page: Int, replace: Bool) async {
        var state = replies[comment.id] ?? ReplyState()
        state.loading = true
        replies[comment.id] = state
        do {
            let result = try await provider.commentReplies(
                index: index,
                paragraph: marker.paragraph,
                rootReviewId: comment.id,
                page: page
            )
            state.items = DpReply.normalized(replace ? result.replies : state.items + result.replies)
            state.total = result.total
            state.hasMore = result.hasMore
            state.page = page
            state.open = true
            state.error = nil
        } catch {
            // 优化2：失败记原因供显式提示+重试，已有回复
            // 保留；不再 hasMore=false 后显示「暂无回复」。
            state.error = error.localizedDescription
            state.open = true
        }
        state.loading = false
        replies[comment.id] = state
    }
}

// MARK: - 评论卡片

/// 单条评论卡片：DpPanelView 与 AllChapterCommentsSheet 共用（需求 3 抽出，
/// 不要各写一套）。onReplies 为 nil 时只显示回复数，不可点开楼中楼。
@MainActor
struct DpCommentCard: View {
    let comment: DpComment
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    let mediaURL: (String) -> URL?
    var onReplies: (() -> Void)? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 9) {
                avatar
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(comment.user).font(.caption.weight(.semibold))
                            // 优化4 comment 子选择器：用户名 .user
                            // （.comment .user / .card .user）。
                            .readerCSSRegion(.comment, part: "user", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "text": comment.user, "user": comment.user, "likes": String(comment.agree), "replies": String(comment.replyCount), "author": comment.isAuthor ? "1" : "0"])
                        if comment.isAuthor {
                            Text("作者")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(resolvedPalette.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
                        }
                        ForEach(Array(comment.titles.enumerated()), id: \.offset) { _, title in
                            Text(title)
                                .font(.system(size: 9))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(resolvedPalette.text.opacity(0.1), in: Capsule())
                        }
                    }
                    HStack(spacing: 4) {
                        if comment.floor > 0 { Text("第 \(comment.floor) 楼 · ") }
                        if !comment.displayLocation.isEmpty {
                            Text(comment.displayLocation)
                            Text("·")
                        }
                        // timeText 非空优先（上游格式化文字），否则按 time 算。
                        Text(comment.timeText.isEmpty ? Self.timeText(comment.time) : comment.timeText)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(resolvedPalette.secondaryText)
                }
                Spacer()
            }

            if !comment.replyTo.isEmpty {
                Text("回复 @\(comment.replyTo)")
                    .font(.caption2)
                    .foregroundStyle(resolvedPalette.accent)
            }
            if !comment.quote.isEmpty {
                Text("「\(DpEmojiText.convert(comment.quote))」")
                    .font(.caption2)
                    .foregroundStyle(resolvedPalette.secondaryText)
                    .lineLimit(2)
            }
            Text(comment.displayText)
                .font(.callout)
                .foregroundStyle(resolvedPalette.text)
                .textSelection(.enabled)
                // 优化4 comment 子选择器：正文 .text。
                .readerCSSRegion(.comment, part: "text", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "text": comment.displayText, "user": comment.user, "likes": String(comment.agree), "replies": String(comment.replyCount), "author": comment.isAuthor ? "1" : "0"])
            if !comment.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(comment.images.enumerated()), id: \.offset) { _, image in
                            AsyncImage(url: mediaURL(image)) { phase in
                                if let image = phase.image {
                                    image.resizable().scaledToFill()
                                } else {
                                    resolvedPalette.text.opacity(0.06)
                                }
                            }
                            .frame(width: 120, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            if !comment.audio.isEmpty, let url = mediaURL(comment.audio) {
                DpAudioButton(url: url, seconds: comment.audioTime, tint: resolvedPalette.accent)
            }

            HStack(spacing: 16) {
                Label(SharedNumberFormatters.likes(comment.agree), systemImage: "hand.thumbsup")
                    .foregroundStyle(resolvedPalette.secondaryText)
                Label("\(comment.disagree)", systemImage: "hand.thumbsdown")
                if comment.replyCount > 0 {
                    if let onReplies {
                        Button(action: onReplies) {
                            Label("\(comment.replyCount)", systemImage: "text.bubble")
                        }
                        .buttonStyle(.plain)
                    } else {
                        Label("\(comment.replyCount)", systemImage: "text.bubble")
                    }
                }
                Spacer()
            }
            .font(.system(size: 11))
            .foregroundStyle(resolvedPalette.secondaryText)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panghuGlass(cornerRadius: 14, tint: resolvedPalette.glassTint)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(resolvedPalette.text.opacity(0.10))
        )
    }

    private var avatar: some View {
        Group {
            if let url = mediaURL(comment.avatar), !comment.avatar.isEmpty {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(resolvedPalette.secondaryText)
                    }
                }
            } else {
                Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(resolvedPalette.secondaryText)
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(Circle())
    }

    static func timeText(_ stamp: Int) -> String {
        guard stamp > 0 else { return "" }
        let seconds = stamp > 10_000_000_000 ? Double(stamp) / 1000 : Double(stamp)
        return SharedDateFormatters.relativeDayTime(Date(timeIntervalSince1970: seconds))
    }
}

// MARK: - 楼中楼（段评面板/本章说/作者说/Top-3 共用）

/// 楼中楼展开区：回复数按钮（可选）+ 回复列表（分页/失败重试）。
/// paragraph 为 nil 表示段号未知，不给入口（不猜段查错回复）；
/// 作者说传哨兵 -11（provider 拼 paragraphId=-10 通道）。
/// 本地源无内嵌回复且不支持直拉时不给空入口，与段评面板同口径。
@MainActor
struct DpRepliesExpander: View {
    let comment: DpComment
    let provider: (any ReaderDataProvider)?
    let chapterIndex: Int
    let paragraph: Int?
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    /// 外部控制展开（如评论卡回复数按钮触发）时传 binding 并关自带按钮。
    var externalOpen: Binding<Bool>? = nil
    var showButton: Bool = true

    @State private var openState = false
    @State private var items: [DpReply] = []
    @State private var page = 1
    @State private var hasMore = false
    @State private var loading = false
    @State private var error: String?

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var canReply: Bool {
        paragraph != nil
            && (comment.replyCount > 0 || !comment.replies.isEmpty)
            && (provider?.supportsCommentReplies == true || !comment.replies.isEmpty)
    }

    private var isOpen: Bool { externalOpen?.wrappedValue ?? openState }

    var body: some View {
        if canReply {
            VStack(alignment: .leading, spacing: 8) {
                if showButton {
                    Button {
                        toggle()
                    } label: {
                        Label(isOpen ? "收起回复" : "\(comment.replyCount) 条回复",
                              systemImage: "text.bubble")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(resolvedPalette.accent)
                    }
                    .buttonStyle(.plain)
                }
                if isOpen {
                    replyList
                }
            }
            .onChange(of: externalOpen?.wrappedValue) { _, newValue in
                if newValue == true { loadIfNeeded() }
            }
        }
    }

    private func toggle() {
        if isOpen {
            externalOpen?.wrappedValue = false
            openState = false
        } else {
            externalOpen?.wrappedValue = true
            openState = true
            loadIfNeeded()
        }
    }

    private func loadIfNeeded() {
        if !comment.replies.isEmpty {
            items = DpReply.normalized(comment.replies)
            hasMore = false
            return
        }
        guard items.isEmpty, !loading else { return }
        Task { await fetch(page: 1, replace: true) }
    }

    private func fetch(page targetPage: Int, replace: Bool) async {
        guard let provider, let paragraph else { return }
        loading = true
        do {
            let result = try await provider.commentReplies(
                index: chapterIndex, paragraph: paragraph,
                rootReviewId: comment.id, page: targetPage)
            items = DpReply.normalized(replace ? result.replies : items + result.replies)
            hasMore = result.hasMore
            page = targetPage
            error = nil
        } catch {
            // 失败显式提示+重试，已有回复保留，不冒充真空。
            error = error.localizedDescription
        }
        loading = false
    }

    @ViewBuilder
    private var replyList: some View {
        VStack(alignment: .leading, spacing: 10) {
            if loading && items.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                if let error {
                    HStack(spacing: 8) {
                        Text("回复加载失败：\(error)")
                            .font(.caption2)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Button("重试") {
                            Task {
                                await fetch(page: items.isEmpty ? 1 : page + 1,
                                            replace: items.isEmpty)
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if items.isEmpty, error == nil {
                    Text("暂无回复")
                        .font(.caption2)
                        .foregroundStyle(resolvedPalette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(Array(DpReply.normalized(items).enumerated()), id: \.offset) { _, reply in
                    replyRow(reply)
                }
                if hasMore, error == nil {
                    Button {
                        Task { await fetch(page: page + 1, replace: false) }
                    } label: {
                        Text("加载更多回复").font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.leading, 34)
        .padding(.vertical, 4)
        .readerCSSRegion(.replies, part: "body", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "user": comment.user, "replies": String(comment.replyCount)])
    }

    private func replyRow(_ reply: DpReply) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(reply.user).font(.caption2.weight(.semibold))
                    .readerCSSRegion(.replies, part: "user", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "text": reply.user, "user": reply.user, "likes": String(reply.agree), "author": reply.isAuthor ? "1" : "0", "replyTo": reply.replyTo])
                if reply.isAuthor {
                    Text("作者")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(resolvedPalette.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
                }
                ForEach(reply.titles, id: \.self) { title in
                    Text(title).font(.system(size: 9)).padding(.horizontal, 4)
                        .background(resolvedPalette.text.opacity(0.1), in: Capsule())
                }
                Spacer()
                HStack(spacing: 2) {
                    Image(systemName: "hand.thumbsup").font(.system(size: 9))
                    Text(SharedNumberFormatters.likes(reply.agree))
                }
                .font(.system(size: 10))
                .foregroundStyle(resolvedPalette.secondaryText)
            }
            if !reply.replyTo.isEmpty {
                Text("回复 @\(reply.replyTo)")
                    .font(.caption2).foregroundStyle(resolvedPalette.accent)
            }
            if !reply.quote.isEmpty {
                Text("「\(DpEmojiText.convert(reply.quote))」").font(.caption2).foregroundStyle(resolvedPalette.secondaryText).lineLimit(2)
            }
            Text(reply.displayText).font(.footnote).foregroundStyle(resolvedPalette.text)
                .readerCSSRegion(.replies, part: "text", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "text": reply.displayText, "user": reply.user, "likes": String(reply.agree), "author": reply.isAuthor ? "1" : "0", "replyTo": reply.replyTo])
            if !reply.images.isEmpty, let provider {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(reply.images.enumerated()), id: \.offset) { _, image in
                            AsyncImage(url: provider.mediaURL(image)) { phase in
                                if let image = phase.image {
                                    image.resizable().scaledToFill()
                                } else {
                                    resolvedPalette.text.opacity(0.06)
                                }
                            }
                            .frame(width: 96, height: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            if !reply.audio.isEmpty, let provider, let url = provider.mediaURL(reply.audio) {
                DpAudioButton(url: url, seconds: reply.audioTime, tint: resolvedPalette.accent)
            }
            replyMeta(reply)
        }
        .padding(.vertical, 4)
        .readerCSSRegion(.replies, part: "card", extra: ["dark": resolvedPalette.isDark ? "1" : "0", "user": reply.user, "likes": String(reply.agree), "author": reply.isAuthor ? "1" : "0", "replyTo": reply.replyTo])
    }

    @ViewBuilder
    private func replyMeta(_ reply: DpReply) -> some View {
        let parts = [reply.displayLocation,
                     reply.timeText.isEmpty ? DpCommentCard.timeText(reply.time) : reply.timeText]
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.system(size: 10))
                .foregroundStyle(resolvedPalette.secondaryText)
        }
    }
}

/// 评论卡 + 楼中楼：本章说全部列表/作者说共用，回复数可点开。
@MainActor
struct DpCommentCardWithReplies: View {
    let comment: DpComment
    let provider: (any ReaderDataProvider)?
    let chapterIndex: Int
    let paragraph: Int?
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    let mediaURL: (String) -> URL?

    @State private var repliesOpen = false

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        let expander = DpRepliesExpander(
            comment: comment, provider: provider,
            chapterIndex: chapterIndex, paragraph: paragraph,
            theme: theme, palette: resolvedPalette,
            externalOpen: $repliesOpen, showButton: false)
        VStack(alignment: .leading, spacing: 8) {
            DpCommentCard(
                comment: comment, theme: theme, palette: resolvedPalette,
                mediaURL: mediaURL,
                onReplies: expander.canReply ? { repliesOpen.toggle() } : nil)
            expander
        }
    }
}

// MARK: - 配音

private struct DpAudioButton: View {
    let url: URL
    let seconds: Int
    let tint: Color

    @State private var player: AVPlayer?
    @State private var playing = false

    var body: some View {
        Button {
            if playing {
                player?.pause()
                playing = false
                return
            }
            let newPlayer = player ?? AVPlayer(url: url)
            player = newPlayer
            newPlayer.play()
            playing = true
            NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: newPlayer.currentItem,
                queue: .main
            ) { _ in
                playing = false
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                Text(playing ? "播放中" : "播放配音")
                if seconds > 0 { Text("\(seconds)″").opacity(0.6) }
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .onDisappear {
            player?.pause()
        }
    }
}

// MARK: - 网页容器

private struct DpWebView: UIViewRepresentable {
    var url: URL?
    var html: String?
    var injectTheme = false
    var dark = false
    var backgroundHex = "#FFFFFF"
    var textHex = "#111111"
    var reloadToken = 0
    var onLoaded: () -> Void = {}

    init(url: URL, injectTheme: Bool = false, dark: Bool = false,
         backgroundHex: String = "#FFFFFF", textHex: String = "#111111",
         reloadToken: Int = 0, onLoaded: @escaping () -> Void = {}) {
        self.url = url
        self.html = nil
        self.injectTheme = injectTheme
        self.dark = dark
        self.backgroundHex = backgroundHex
        self.textHex = textHex
        self.reloadToken = reloadToken
        self.onLoaded = onLoaded
    }

    init(html: String) {
        self.url = nil
        self.html = html
        self.injectTheme = false
        self.dark = false
        self.reloadToken = 0
        self.onLoaded = {}
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastReloadToken = -1
        var onLoaded: (() -> Void)?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoaded?()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onLoaded?()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onLoaded?()
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        if injectTheme {
            let scheme = dark ? "dark" : "light"
            let css = "document.documentElement.style.colorScheme='\(scheme)';document.documentElement.style.background='\(backgroundHex)';document.body.style.background='\(backgroundHex)';document.body.style.color='\(textHex)';"
            configuration.userContentController.addUserScript(WKUserScript(
                source: css,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.allowsBackForwardNavigationGestures = false
        view.navigationDelegate = context.coordinator
        context.coordinator.onLoaded = onLoaded
        if injectTheme {
            view.overrideUserInterfaceStyle = dark ? .dark : .light
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onLoaded = onLoaded
        if let url {
            if view.url != url || context.coordinator.lastReloadToken != reloadToken {
                context.coordinator.lastReloadToken = reloadToken
                view.load(URLRequest(url: url))
            }
        } else if let html {
            if context.coordinator.lastReloadToken != reloadToken {
                context.coordinator.lastReloadToken = reloadToken
                view.loadHTMLString(html, baseURL: nil)
            }
        }
    }
}

