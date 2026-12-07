import SwiftUI
import AVFoundation
import WebKit

/// 段评 / 本章说 / 神评论面板：对齐网页版的「全部 / 配图 / 配音 + 排序 + 楼中楼」，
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
    var cards: [DpCard] = []

    private struct ReplyState {
        var items: [DpReply] = []
        var total = 0
        var page = 1
        var hasMore = false
        var open = false
        var loading = false
    }

    @State private var comments: [DpComment] = []
    @State private var total = 0
    @State private var counts: DpCounts = .zero
    @State private var hasMore = false
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?
    @State private var tab = "all"
    @State private var sort = "default"
    @State private var panelHTML = ""
    @State private var panelURL = ""
    @State private var panelReloadToken = 0
    @State private var webLoaded = false
    @State private var replies: [String: ReplyState] = [:]

    var body: some View {
        NavigationStack {
            Group {
                if !panelHTML.isEmpty || !panelURL.isEmpty {
                    webPanel
                } else if let error, comments.isEmpty {
                    ErrorState(message: error) { Task { await load(reset: true) } }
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
                        Task { await load(reset: true, force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .task { await load(reset: true) }
        }
    }

    // MARK: - 网页兜底

    private var webPanel: some View {
        Group {
            if let url = provider.dpPageURL(panelURL: panelURL,
                                            theme: theme == .dark ? "dark" : "light",
                                            background: theme.hex) {
                ZStack {
                    if let snapshot = DpWebPrefetcher.shared.snapshot(for: url) {
                        Image(uiImage: snapshot)
                            .resizable()
                            .scaledToFill()
                            .clipped()
                    } else {
                        Rectangle().fill(theme.background)
                    }
                    DpWebView(
                        url: url,
                        injectTheme: provider.kind == .local,
                        dark: theme.isDark,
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
            LazyVStack(alignment: .leading, spacing: 14) {
                header
                if !quote.isEmpty {
                    QuoteOriginalCard(text: quote, theme: theme)
                }
                if loading, comments.isEmpty {
                    Text("正在加载评论…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !loading || !comments.isEmpty {
                    Text("共 \(total) 条 · 已显示 \(comments.count) 条")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if comments.isEmpty, let error {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }

                ForEach(comments) { comment in
                    DpCommentCard(
                        comment: comment,
                        theme: theme,
                        mediaURL: { provider.mediaURL($0) }
                    ) {
                        Task { await toggleReplies(comment) }
                    }
                    .onAppear {
                        if comment.id == comments.last?.id, hasMore, !loadingMore {
                            Task { await load(reset: false) }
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
                        Task { await load(reset: false) }
                    } label: {
                        Text("加载更多段评")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.background)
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
                    .background(theme.text.opacity(0.07), in: Capsule())
                }
            }
        }
    }

    private func tabButton(_ value: String, _ title: String, _ count: Int) -> some View {
        Button {
            guard tab != value else { return }
            tab = value
            Task { await load(reset: true) }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if count > 0 { Text("\(count)").opacity(0.65) }
            }
            .font(.caption.weight(tab == value ? .semibold : .regular))
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(tab == value ? theme.text.opacity(0.14) : theme.text.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func sortButton(_ value: String, _ title: String) -> some View {
        Button {
            guard sort != value else { return }
            sort = value
            Task { await load(reset: true) }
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
                ForEach(state.items) { reply in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(reply.user).font(.caption2.weight(.semibold))
                            ForEach(reply.titles, id: \.self) { title in
                                Text(title).font(.system(size: 9)).padding(.horizontal, 4)
                                    .background(theme.text.opacity(0.1), in: Capsule())
                            }
                            Spacer()
                            HStack(spacing: 2) {
                                Image(systemName: "hand.thumbsup.fill").font(.system(size: 9))
                                Text(SharedNumberFormatters.likes(reply.agree))
                            }
                            .font(.system(size: 10))
                            .foregroundStyle(theme.accentPurple)
                        }
                        if !reply.quote.isEmpty {
                            Text("「\(reply.quote)」").font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Text(reply.content).font(.footnote).foregroundStyle(theme.text)
                    }
                    .padding(.vertical, 4)
                }
                if state.hasMore {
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

    // MARK: - 数据

    private func load(reset: Bool, force: Bool = false) async {
        if reset {
            loading = true
            error = nil
            comments = []
            total = 0
            counts = .zero
            hasMore = false
            panelHTML = ""
            panelURL = ""
            webLoaded = false
            panelReloadToken += 1
            replies = [:]
            if !force,
               let cached = ReaderCache.loadDpPanel(
                   bookUrl: book.bookUrl,
                   index: index,
                   paragraph: marker.paragraph,
                   tab: tab,
                   sort: sort
               ) {
                comments = cached.comments
                total = cached.total
                counts = DpCounts(all: cached.all, img: cached.img, audio: cached.audio)
                hasMore = cached.hasMore
                loading = false
                loadingMore = false
                return
            }
        } else {
            loadingMore = true
        }
        do {
            let result = try await provider.paragraphCommentPanel(
                index: index,
                paragraph: marker.paragraph,
                offset: reset ? 0 : comments.count,
                limit: reset ? 10 : 6,
                tab: tab,
                sort: sort,
                panelURLHint: marker.url
            )
            if !result.comments.isEmpty {
                comments = reset ? result.comments : comments + result.comments
                total = max(result.total, comments.count)
                if reset { counts = result.counts }
                hasMore = result.hasMore
                panelHTML = ""
                panelURL = ""
                ReaderCache.saveDpPanel(
                    bookUrl: book.bookUrl,
                    index: index,
                    paragraph: marker.paragraph,
                    tab: tab,
                    sort: sort,
                    comments: comments,
                    total: total,
                    counts: counts,
                    hasMore: hasMore
                )
            } else if !result.html.isEmpty {
                panelHTML = result.html
                panelURL = result.panelURL
            } else if !result.panelURL.isEmpty {
                panelURL = result.panelURL
            } else if reset {
                error = provider.commentsUnavailableMessage
            }
        } catch {
            if reset { self.error = error.localizedDescription }
        }
        loading = false
        loadingMore = false
    }

    private func toggleReplies(_ comment: DpComment) async {
        var state = replies[comment.id] ?? ReplyState()
        if state.open {
            state.open = false
            replies[comment.id] = state
            return
        }
        state.open = true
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
            state.items = replace ? result.replies : state.items + result.replies
            state.total = result.total
            state.hasMore = result.hasMore
            state.page = page
            state.open = true
        } catch {
            state.hasMore = false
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
    let mediaURL: (String) -> URL?
    var onReplies: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 9) {
                avatar
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(comment.user).font(.caption.weight(.semibold))
                        ForEach(comment.titles, id: \.self) { title in
                            Text(title)
                                .font(.system(size: 9))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(theme.text.opacity(0.1), in: Capsule())
                        }
                    }
                    HStack(spacing: 4) {
                        if comment.floor > 0 { Text("第 \(comment.floor) 楼 · ") }
                        Text(comment.ip)
                        if !comment.ip.isEmpty { Text("·") }
                        Text(Self.timeText(comment.time))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !comment.content.isEmpty {
                Text(comment.content)
                    .font(.callout)
                    .foregroundStyle(theme.text)
                    .textSelection(.enabled)
            }
            if !comment.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(comment.images.enumerated()), id: \.offset) { _, image in
                            AsyncImage(url: mediaURL(image)) { phase in
                                if let image = phase.image {
                                    image.resizable().scaledToFill()
                                } else {
                                    theme.text.opacity(0.06)
                                }
                            }
                            .frame(width: 120, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            if !comment.audio.isEmpty, let url = mediaURL(comment.audio) {
                DpAudioButton(url: url, seconds: comment.audioTime, tint: theme.text)
            }

            HStack(spacing: 16) {
                Label(SharedNumberFormatters.likes(comment.agree), systemImage: "hand.thumbsup.fill")
                    .foregroundStyle(theme.accentPurple)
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
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private var avatar: some View {
        Group {
            if let url = mediaURL(comment.avatar), !comment.avatar.isEmpty {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
                    }
                }
            } else {
                Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(Circle())
    }

    private static func timeText(_ stamp: Int) -> String {
        guard stamp > 0 else { return "" }
        let seconds = stamp > 10_000_000_000 ? Double(stamp) / 1000 : Double(stamp)
        return SharedDateFormatters.relativeDayTime(Date(timeIntervalSince1970: seconds))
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
    var reloadToken = 0
    var onLoaded: () -> Void = {}

    init(url: URL, injectTheme: Bool = false, dark: Bool = false, reloadToken: Int = 0,
         onLoaded: @escaping () -> Void = {}) {
        self.url = url
        self.html = nil
        self.injectTheme = injectTheme
        self.dark = dark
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
            let css = dark
                ? "document.documentElement.style.colorScheme='dark';document.documentElement.style.background='#111';document.body.style.background='#111';document.body.style.color='#ddd';"
                : "document.documentElement.style.colorScheme='light';"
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

