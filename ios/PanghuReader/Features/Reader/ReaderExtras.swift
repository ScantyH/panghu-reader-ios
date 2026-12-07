import SwiftUI

@MainActor
struct DpSheet: View {
    let book: Book
    let index: Int
    let markers: [DpMarker]
    let paragraphs: [String]
    let chapterTitle: String
    let focus: Int?
    let theme: ReaderTheme
    let provider: any ReaderDataProvider

    @Environment(\.dismiss) private var dismiss

    private var orderedMarkers: [DpMarker] {
        markers.sorted { $0.paragraph < $1.paragraph }
    }

    private func quote(for marker: DpMarker) -> String {
        if marker.paragraph < 0 { return chapterTitle }
        return paragraphs.indices.contains(marker.paragraph) ? paragraphs[marker.paragraph] : ""
    }

    var body: some View {
        NavigationStack {
            Group {
                if orderedMarkers.isEmpty {
                    EmptyStateView(icon: "text.bubble", title: "本章没有段评", message: "这个书源没有提供段评数据。")
                } else {
                    List(orderedMarkers) { marker in
                        NavigationLink {
                            DpPanelView(
                                provider: provider,
                                book: book,
                                index: index,
                                marker: marker,
                                quote: quote(for: marker),
                                theme: theme
                            )
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(marker.paragraph < 0 ? "章节标题" : "第 \(marker.paragraph + 1) 段")
                                        .font(.subheadline.weight(marker.paragraph == focus ? .semibold : .regular))
                                    Text(quote(for: marker))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text("\(marker.count) 条")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("段评")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

@MainActor
struct NotesSheet: View {
    let provider: any ReaderDataProvider
    let book: Book
    let currentIndex: Int
    let currentQuote: String

    @Environment(\.dismiss) private var dismiss
    @State private var notes: [ChapterNote] = []
    @State private var loading = true

    var body: some View {
        NavigationStack {
            Group {
                if loading && notes.isEmpty {
                    ProgressView()
                } else if notes.isEmpty {
                    EmptyStateView(icon: "note.text", title: "还没有笔记", message: "右上角 + 记一条，可引用当前段落。")
                } else {
                    List {
                        ForEach(notes) { note in
                            VStack(alignment: .leading, spacing: 5) {
                                Text("第 \(note.chapterIndex + 1) 章")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if !note.quote.isEmpty {
                                    Text("「\(note.quote)」")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Text(note.note).font(.callout)
                            }
                            .padding(.vertical, 2)
                            .swipeActions {
                                Button(role: .destructive) {
                                    Task { await remove(note) }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink {
                        AddNoteView(provider: provider, book: book, chapterIndex: currentIndex, quote: currentQuote) {
                            await load()
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        loading = true
        notes = (try? await provider.chapterNotes()) ?? []
        loading = false
    }

    private func remove(_ note: ChapterNote) async {
        try? await provider.deleteChapterNote(id: note.id)
        notes.removeAll { $0.id == note.id }
    }
}

@MainActor
struct AddNoteView: View {
    @Environment(\.dismiss) private var dismiss

    let provider: any ReaderDataProvider
    let book: Book
    let chapterIndex: Int
    let quote: String
    let onSaved: () async -> Void

    @State private var noteText = ""

    var body: some View {
        Form {
            Section("原文") {
                Text(quote.isEmpty ? "（本章开头）" : quote)
                    .font(.callout)
                    .lineLimit(4)
                    .foregroundStyle(.secondary)
            }
            Section("笔记") {
                TextEditor(text: $noteText)
                    .frame(minHeight: 140)
                // CT-B06：后端只存前 1000 字（超长静默截断），输入时就告诉用户。
                // 只有后端模式有这个上限，本地模式不截断，所以提示只在后端模式显示。
                if provider.kind == .server {
                    HStack {
                        Text("已输入 \(noteText.count) 字")
                        Spacer()
                        if noteText.count > 1000 {
                            Text("超过 1000 字，保存时只保留前 1000 字")
                                .foregroundStyle(.red)
                        } else {
                            Text("最多 1000 字")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if quote.count > 400 {
                        Text("原文引用超过 400 字，保存时只保留前 400 字")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .navigationTitle("记笔记")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    Task { await save() }
                }
                .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func save() async {
        _ = try? await provider.saveChapterNote(
            chapterIndex: chapterIndex,
            quote: quote,
            note: noteText
        )
        await onSaved()
        dismiss()
    }
}

/// 卷页正文里逐段内嵌的神评论/本章说卡片图。先把图片预取成 UIImage，
/// 再用 ImageRenderer 合成一张可插入 TextKit 的图片。
@MainActor
struct InlineDpCardStack: View {
    let cards: [DpCard]
    let images: [String: UIImage]
    let theme: ReaderTheme
    let width: CGFloat
    var targetHeight: CGFloat? = nil
    /// 卷页位图底色：不透明取样色（需求 2 方案 ①），nil 时用主题派生值；
    /// 不是真玻璃——ImageRenderer 离线渲染执行不了 backdrop 采样。
    var fill: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(cards) { card in
                VStack(alignment: .leading, spacing: 6) {
                    if let image = images[card.src] {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    if !card.alt.isEmpty {
                        Text(card.alt)
                            .font(.caption2)
                            .foregroundStyle(theme.text.opacity(0.6))
                            .lineLimit(2)
                    }
                }
                .padding(8)
                .frame(width: width, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(fill ?? theme.artCardFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(theme.text.opacity(0.12))
                )
            }
        }
        .frame(width: width, height: targetHeight, alignment: .leading)
    }
}

/// 章末「本章说」：直接铺玻璃气泡卡片，点某一条进入该段的全部段评。
@MainActor
struct ChapterCommentsSection: View {
    let discussions: [ParagraphDiscussion]
    let markers: [DpMarker]
    let paragraphs: [String]
    let theme: ReaderTheme
    let provider: (any ReaderDataProvider)?
    let onOpen: (DpMarker) -> Void
    let onOpenAll: () -> Void
    var suppressTap = false
    /// 真玻璃的 tint：nil 时用 theme.glassTint；调用方传自定义背景取样色时走这里。
    var tint: Color? = nil

    private var resolvedTint: Color? { tint ?? theme.glassTint }

    private struct Item: Identifiable {
        let marker: DpMarker
        let comment: DpComment
        let quote: String
        var id: String { "\(marker.paragraph)-\(comment.id)" }
    }

    private var total: Int { markers.reduce(0) { $0 + $1.count } }

    /// 需求 3：默认只显示本章点赞最高的 3 条——拍平全部 discussions，
    /// 按 agree 倒序（并列按 time 倒序），与段落顺序无关。
    private var items: [Item] {
        var list: [Item] = []
        for discussion in discussions {
            let text = quote(for: discussion.marker.paragraph)
            for comment in discussion.comments where !comment.content.isEmpty {
                list.append(Item(marker: discussion.marker, comment: comment, quote: text))
            }
        }
        return list
            .sorted {
                if $0.comment.agree != $1.comment.agree { return $0.comment.agree > $1.comment.agree }
                return $0.comment.time > $1.comment.time
            }
            .prefix(3)
            .map { $0 }
    }

    private var fallbackMarkers: [DpMarker] {
        markers
            .filter { $0.paragraph >= 0 }
            .sorted { $0.paragraph < $1.paragraph }
            .prefix(3)
            .map { $0 }
    }

    private func quote(for paragraph: Int) -> String {
        paragraphs.indices.contains(paragraph) ? paragraphs[paragraph] : ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("本章说")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.accentPurple)
                Text("\(total)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.accentPurple)
                Spacer()
                Button {
                    if !suppressTap { onOpenAll() }
                } label: {
                    HStack(spacing: 2) {
                        Text("查看全部")
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.caption2)
                    .foregroundStyle(theme.text.opacity(0.55))
                }
                .buttonStyle(.plain)
            }

            if items.isEmpty {
                ForEach(fallbackMarkers) { marker in
                    Button {
                        if !suppressTap { onOpen(marker) }
                    } label: {
                        HStack(spacing: 8) {
                            Text(marker.paragraph < 0 ? "章节标题" : "第 \(marker.paragraph + 1) 段")
                                .font(.caption2)
                                .foregroundStyle(theme.text.opacity(0.5))
                            Text(quote(for: marker.paragraph))
                                .font(.caption)
                                .lineLimit(1)
                                .foregroundStyle(theme.text.opacity(0.8))
                            Spacer(minLength: 6)
                            Text("\(marker.count) 条")
                                .font(.caption2)
                                .foregroundStyle(theme.text.opacity(0.5))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                // 需求 3（定案 5）：一大玻璃卡内含三行，不再每条一张小卡；
                // 相邻玻璃合并采样仍走 GlassEffectContainer（需求 2 管线）。
                GlassEffectContainer {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(items) { item in
                            Button {
                                if !suppressTap { onOpen(item.marker) }
                            } label: {
                                chapterCommentRow(item)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .panghuGlass(cornerRadius: 18, tint: resolvedTint)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func avatar(for comment: DpComment) -> some View {
        if !comment.avatar.isEmpty, let url = provider?.mediaURL(comment.avatar) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .foregroundStyle(theme.text.opacity(0.3))
                }
            }
            .frame(width: 20, height: 20)
            .clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(theme.text.opacity(0.3))
        }
    }

    /// 需求 3（定案 5）：大卡内的一行——头像 + 用户名 + 正文，点赞放右上；
    /// 去掉“第 x 段”顶行、引用原文块与“查看段评”。
    private func chapterCommentRow(_ item: Item) -> some View {
        HStack(alignment: .top, spacing: 8) {
            avatar(for: item.comment)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.comment.user)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.text.opacity(0.7))
                Text(item.comment.content)
                    .font(.footnote)
                    .foregroundStyle(theme.text.opacity(0.88))
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 3) {
                Image(systemName: "hand.thumbsup.fill").font(.system(size: 8))
                Text(SharedNumberFormatters.likes(item.comment.agree)).font(.system(size: 10))
            }
            .foregroundStyle(theme.accentPurple)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 需求 3：本章说「查看全部」——全章评论扁平列表（不是 DpSheet 的段落列表）。
/// 进 sheet 时对全部 markers 并行拉 sort:"hot" 首屏（每段 10 条），底部
/// “加载更多”按段 offset 续拉（每段 6 条）；合并后按 agree 倒序（并列按
/// time 倒序）。打开后快照一份列表：只用自己的 @State，不跟随后台刷新变序。
/// 本地书源书走面板 HTML 解析链路（首屏内数据），解析不出的段跳过——
/// 扁平列表里放不下 WebView 面板，想看那段仍走菜单“段评”→ DpSheet。
@MainActor
struct AllChapterCommentsSheet: View {
    let provider: any ReaderDataProvider
    let index: Int
    let markers: [DpMarker]
    let theme: ReaderTheme

    @Environment(\.dismiss) private var dismiss

    @State private var comments: [DpComment] = []
    @State private var total = 0
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?
    /// 打开时快照的段列表：后台刷新改了 markers 也不跟随变序。
    @State private var frozenMarkers: [DpMarker] = []
    /// 每段已拉取条数（下一页的 offset）与是否还有余量。
    @State private var fetchedCount: [Int: Int] = [:]
    @State private var segmentHasMore: [Int: Bool] = [:]

    private var segments: [DpMarker] {
        markers.filter { $0.paragraph >= 0 }.sorted { $0.paragraph < $1.paragraph }
    }
    private var activeMarkers: [DpMarker] {
        frozenMarkers.isEmpty ? segments : frozenMarkers
    }
    private var hasMore: Bool { segmentHasMore.values.contains(true) }

    private static func sortComments(_ list: [DpComment]) -> [DpComment] {
        list.sorted {
            if $0.agree != $1.agree { return $0.agree > $1.agree }
            return $0.time > $1.time
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if loading, comments.isEmpty, error == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在加载评论…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, comments.isEmpty {
                    ErrorState(message: error) { Task { await load(reset: true) } }
                } else if comments.isEmpty {
                    EmptyStateView(icon: "text.bubble", title: "本章还没有讨论", message: "这个书源没有返回段评或本章说。")
                } else {
                    nativeList
                }
            }
            .navigationTitle("本章说")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                if frozenMarkers.isEmpty { frozenMarkers = segments }
                await load(reset: true)
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    private var nativeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text("共 \(total) 条 · 已显示 \(comments.count) 条")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach(comments) { comment in
                    DpCommentCard(
                        comment: comment,
                        theme: theme,
                        mediaURL: { provider.mediaURL($0) }
                    )
                }
                if loadingMore {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 8)
                } else if hasMore {
                    Button {
                        Task { await load(reset: false) }
                    } label: {
                        Text("加载更多")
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

    /// 首屏：全部段各拉 sort:"hot" 10 条；续拉：只拉还有余量的段，各拉 6 条，
    /// offset=该段已显示数。sort 一律用 hot，不混用 DpPanelView 默认的 default。
    private func load(reset: Bool) async {
        let provider = provider
        let chapter = index
        if reset {
            loading = true
            error = nil
            comments = []
            fetchedCount = [:]
            segmentHasMore = [:]
            total = activeMarkers.reduce(0) { $0 + $1.count }
        } else {
            guard hasMore, !loadingMore else { return }
            loadingMore = true
        }
        let targets: [(marker: DpMarker, offset: Int, limit: Int)] = reset
            ? activeMarkers.map { ($0, 0, 10) }
            : activeMarkers
                .filter { segmentHasMore[$0.paragraph] == true }
                .map { ($0, fetchedCount[$0.paragraph] ?? 0, 6) }
        var failures: [String] = []
        // 分批并行（每批 4 路），避免 N 段同时打后端（PF-04）；
        // 单段失败跳过该段、不阻塞其他段；取消时直接停。
        var start = 0
        while start < targets.count {
            if Task.isCancelled { break }
            let end = min(start + 4, targets.count)
            let chunk = Array(targets[start..<end])
            start = end
            let part = await withTaskGroup(of: (DpMarker, DpPanelResult?, String?).self) { group in
                for target in chunk {
                    group.addTask {
                        guard !Task.isCancelled else { return (target.marker, nil, nil) }
                        do {
                            let panel = try await provider.paragraphCommentPanel(
                                index: chapter,
                                paragraph: target.marker.paragraph,
                                offset: target.offset,
                                limit: target.limit,
                                tab: "all",
                                sort: "hot",
                                panelURLHint: target.marker.url
                            )
                            return (target.marker, panel, nil)
                        } catch {
                            return (target.marker, nil, error.localizedDescription)
                        }
                    }
                }
                var out: [(DpMarker, DpPanelResult?, String?)] = []
                for await item in group { out.append(item) }
                return out
            }
            var merged = comments
            var seen = Set(merged.map(\.id))
            for (marker, panel, failure) in part {
                if let failure {
                    failures.append(failure)
                    continue
                }
                guard let panel else { continue }
                let valid = panel.comments.filter { !$0.content.isEmpty }
                for comment in valid where seen.insert(comment.id).inserted {
                    merged.append(comment)
                }
                let base = reset ? 0 : (fetchedCount[marker.paragraph] ?? 0)
                fetchedCount[marker.paragraph] = base + valid.count
                segmentHasMore[marker.paragraph] = panel.hasMore
            }
            comments = Self.sortComments(merged)
        }
        if reset, comments.isEmpty, !failures.isEmpty {
            error = failures.first ?? provider.commentsUnavailableMessage
        }
        loading = false
        loadingMore = false
    }
}

/// 阅读器里的「神评论 / 本章说」面板：卡片图 + 章末讨论。
/// 滚动模式下正文里已经有同样的内容；卷页模式从这里进入。
@MainActor
struct ChapterDiscussSheet: View {
    @Environment(\.dismiss) private var dismiss

    let book: Book
    let index: Int
    let markers: [DpMarker]
    let paragraphs: [String]
    let chapterTitle: String
    let cards: [DpCard]
    let discussions: [ParagraphDiscussion]
    let theme: ReaderTheme
    let provider: any ReaderDataProvider
    let onShowAll: () -> Void

    @State private var panelMarker: DpMarker?
    @State private var panelQuote = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if cards.isEmpty, markers.isEmpty {
                        EmptyStateView(
                            icon: "text.bubble",
                            title: "本章还没有讨论",
                            message: "这个书源没有返回段评或本章说。"
                        )
                    }
                    ForEach(cards) { card in
                        DpCardView(card: card, theme: theme, provider: provider)
                    }
                    if !markers.isEmpty {
                        ChapterCommentsSection(
                            discussions: discussions,
                            markers: markers,
                            paragraphs: paragraphs,
                            theme: theme,
                            provider: provider,
                            onOpen: { marker in open(marker) },
                            onOpenAll: onShowAll
                        )
                    }
                }
                .padding(16)
            }
            .background(theme.background)
            .navigationTitle("神评论 · 本章说")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .sheet(item: $panelMarker) { marker in
            DpPanelView(
                provider: provider,
                book: book,
                index: index,
                marker: marker,
                quote: panelQuote,
                theme: theme,
                cards: cards
            )
            .presentationDetents([.medium, .large])
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
    }

    private func open(_ marker: DpMarker) {
        if marker.paragraph < 0 {
            panelQuote = chapterTitle
        } else if paragraphs.indices.contains(marker.paragraph) {
            panelQuote = paragraphs[marker.paragraph]
        } else {
            panelQuote = ""
        }
        panelMarker = marker
    }
}

/// 一个段落的段评聚合；神评论取点赞最高的一条。
/// PF-19：加 Equatable，后台刷新后只有内容确实变化时才赋值，避免重排。
struct ParagraphDiscussion: Identifiable, Codable, Equatable {
    let marker: DpMarker
    let comments: [DpComment]
    var id: Int { marker.paragraph }

    var hot: DpComment? {
        // 纯图片/纯音频/空正文也参与热评；并列时按时间、再按 ID
        // 确定性取舍，避免同一数据每次渲染换一条。
        DpComment.normalized(comments).max {
            if $0.agree != $1.agree { return $0.agree < $1.agree }
            if $0.time != $1.time { return $0.time < $1.time }
            return $0.id < $1.id
        }
    }

    /// 同段 discussions 合并、评论去重、marker 规范化。所有缓存与
    /// 网络入口都应先过这里，重复段号不再让字典/ForEach 崩溃或冲突。
    static func normalized(_ discussions: [ParagraphDiscussion]) -> [ParagraphDiscussion] {
        var markers: [Int: DpMarker] = [:]
        var commentsByParagraph: [Int: [DpComment]] = [:]
        for discussion in discussions {
            let paragraph = max(-1, discussion.marker.paragraph)
            let marker = DpMarker(
                paragraph: paragraph,
                count: max(0, discussion.marker.count),
                url: discussion.marker.url
            )
            if let existing = markers[paragraph] {
                markers[paragraph] = DpMarker.normalized([existing, marker]).first ?? existing
            } else {
                markers[paragraph] = marker
            }
            commentsByParagraph[paragraph, default: []].append(contentsOf: discussion.comments)
        }
        return markers.keys.sorted().compactMap { paragraph in
            guard let marker = markers[paragraph] else { return nil }
            return ParagraphDiscussion(
                marker: marker,
                comments: DpComment.normalized(commentsByParagraph[paragraph] ?? [])
            )
        }
    }
}

/// 引用原文卡片：段评面板和章末本章说共用，样式对齐网页端。
struct QuoteOriginalCard: View {
    let text: String
    let theme: ReaderTheme
    var lineLimit: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "text.quote").font(.system(size: 9, weight: .semibold))
                Text("引用原文").font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(theme.text.opacity(0.5))
            Text(text)
                .font(.footnote)
                .foregroundStyle(theme.text.opacity(0.82))
                .lineLimit(lineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.text.opacity(0.08))
        )
    }
}

/// 评论头像（神评卡用）：有头像 URL 时加载，无则占位圆；尺寸由调用方定。
/// 本章说行的 avatar 是需求 3 的私有实现，保持不动，不与这里合并。
struct CommentAvatarView: View {
    let comment: DpComment
    let theme: ReaderTheme
    let provider: (any ReaderDataProvider)?
    var size: CGFloat = 28

    var body: some View {
        Group {
            if !comment.avatar.isEmpty, let url = provider?.mediaURL(comment.avatar) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .foregroundStyle(theme.text.opacity(0.3))
                    }
                }
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .foregroundStyle(theme.text.opacity(0.3))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// 正文里紧跟对应段落的神评论：玻璃气泡卡片，点开该段的全部段评。
struct GodCommentCard: View {
    let comment: DpComment
    let theme: ReaderTheme
    /// 真玻璃的 tint：nil 时用 theme.glassTint。
    var tint: Color? = nil
    let provider: (any ReaderDataProvider)?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    CommentAvatarView(comment: comment, theme: theme, provider: provider, size: 28)
                    Text("热评")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            theme.accentPurple,
                            in: Capsule()
                        )
                    Spacer()
                    Image(systemName: "hand.thumbsup.fill").font(.system(size: 9))
                    Text(SharedNumberFormatters.likes(comment.agree)).font(.system(size: 10))
                }
                .foregroundStyle(theme.accentPurple)

                Text(comment.content)
                    .font(.callout)
                    .foregroundStyle(theme.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Text(comment.user)
                        .font(.caption2)
                        .foregroundStyle(theme.text.opacity(0.6))
                    Spacer()
                    Text("查看段评")
                        .font(.caption2)
                        .foregroundStyle(theme.text.opacity(0.5))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(theme.text.opacity(0.4))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panghuGlass(cornerRadius: 18, tint: tint ?? theme.glassTint)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 卷页模式把神评论渲染成图片插进正文，这里是不带按钮/玻璃材质的画图版本。
struct GodCommentArtCard: View {
    let comment: DpComment
    let theme: ReaderTheme
    let width: CGFloat
    var targetHeight: CGFloat? = nil
    /// 卷页位图底色：不透明取样色（需求 2 方案 ①），nil 时用主题派生值；
    /// 不是真玻璃——ImageRenderer 离线渲染执行不了 backdrop 采样。
    var fill: Color? = nil
    /// 头像位图：调用方从 URLCache 同步取（见 ReaderView.cachedAvatarImage），
    /// 离线渲染等不到 AsyncImage；nil 时画占位圆。
    var avatarImage: UIImage? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let avatarImage {
                    Image(uiImage: avatarImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 28, height: 28)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .frame(width: 28, height: 28)
                        .foregroundStyle(theme.text.opacity(0.3))
                }
                Text("热评")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(theme.accentPurple, in: Capsule())
                Spacer()
                Image(systemName: "hand.thumbsup.fill").font(.system(size: 9))
                Text(SharedNumberFormatters.likes(comment.agree)).font(.system(size: 10))
            }
            .foregroundStyle(theme.accentPurple)

            Text(comment.content)
                .font(.callout)
                .foregroundStyle(theme.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                Text(comment.user)
                    .font(.caption2)
                    .foregroundStyle(theme.text.opacity(0.6))
                Spacer()
                Text("查看段评")
                    .font(.caption2)
                    .foregroundStyle(theme.text.opacity(0.5))
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(theme.text.opacity(0.4))
            }
        }
        .padding(14)
        .frame(width: width, alignment: .leading)
        .frame(width: width, height: targetHeight, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(fill ?? theme.artCardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(theme.text.opacity(0.12))
        )
    }
}

/// 卷页模式把章末 Top-3 本章说卡片渲染成图片插进正文末尾，这里是不带按钮/
/// 玻璃材质的画图版本（与 GodCommentArtCard 同款近似：不透明取样底色）。
/// 点按走整卡一个动作 panghu-top3:// → 全章扁平列表；行级进段面板不保留。
/// items 为空时画三条段引静态行（与 ChapterCommentsSection 的 fallback 一致），
/// 不挂空卡片——此时只有标题行 + 三条静态行，没有玻璃卡底。
struct Top3CommentsArtCard: View {
    let total: Int
    let rows: [(comment: DpComment, avatarImage: UIImage?)]
    let fallbackRows: [(title: String, quote: String, countText: String)]
    let theme: ReaderTheme
    let width: CGFloat
    var targetHeight: CGFloat? = nil
    var fill: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("本章说")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.accentPurple)
                Text("\(total)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.accentPurple)
                Spacer()
                HStack(spacing: 2) {
                    Text("查看全部")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                }
                .font(.caption2)
                .foregroundStyle(theme.text.opacity(0.55))
            }
            if rows.isEmpty {
                ForEach(fallbackRows, id: \.title) { row in
                    HStack(spacing: 8) {
                        Text(row.title)
                            .font(.caption2)
                            .foregroundStyle(theme.text.opacity(0.5))
                        Text(row.quote)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(theme.text.opacity(0.8))
                        Spacer(minLength: 6)
                        Text(row.countText)
                            .font(.caption2)
                            .foregroundStyle(theme.text.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(rows, id: \.comment.id) { row in
                        HStack(alignment: .top, spacing: 8) {
                            if let avatarImage = row.avatarImage {
                                Image(uiImage: avatarImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 20, height: 20)
                                    .clipShape(Circle())
                            } else {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .frame(width: 20, height: 20)
                                    .foregroundStyle(theme.text.opacity(0.3))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.comment.user)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(theme.text.opacity(0.7))
                                Text(row.comment.content)
                                    .font(.footnote)
                                    .foregroundStyle(theme.text.opacity(0.88))
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            HStack(spacing: 3) {
                                Image(systemName: "hand.thumbsup.fill").font(.system(size: 8))
                                Text(SharedNumberFormatters.likes(row.comment.agree)).font(.system(size: 10))
                            }
                            .foregroundStyle(theme.accentPurple)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(fill ?? theme.artCardFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(theme.text.opacity(0.12))
                )
            }
        }
        .frame(width: width, alignment: .leading)
        .frame(width: width, height: targetHeight, alignment: .leading)
    }
}
