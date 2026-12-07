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
    var palette: ReaderPalette? = nil

    @Environment(\.dismiss) private var dismiss

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

    private var orderedMarkers: [DpMarker] {
        DpMarker.normalized(markers)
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
                                theme: theme,
                                palette: resolvedPalette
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
            .background(resolvedPalette.sheetFill)
        }
        .readerSheet(palette: resolvedPalette)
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

/// 卷页正文里逐段内嵌的热评/本章说卡片图。先把图片预取成 UIImage，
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
    var palette: ReaderPalette? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(DpCard.normalized(cards).enumerated()), id: \.offset) { _, card in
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
                            .foregroundStyle(resolvedPalette.secondaryText)
                            .lineLimit(2)
                    }
                }
                .padding(8)
                .frame(width: width, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(fill ?? resolvedPalette.artFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(resolvedPalette.text.opacity(0.12))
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
    var tint: Color? = nil
    var palette: ReaderPalette? = nil
    var chapterTitle: String = ""
    var incomplete: Bool = false
    var onRetry: (() -> Void)? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }
    private var resolvedTint: Color { tint ?? resolvedPalette.glassTint }

    private struct Item: Identifiable {
        let marker: DpMarker
        let comment: DpComment
        var id: String { "\(marker.paragraph)-\(comment.id)" }
    }

    private var normalizedMarkers: [DpMarker] { DpMarker.normalized(markers) }
    private var total: Int { normalizedMarkers.reduce(0) { $0 + $1.count } }

    private var items: [Item] {
        var seen = Set<String>()
        var list: [Item] = []
        for discussion in ParagraphDiscussion.normalized(discussions) {
            for comment in discussion.comments {
                let key = "\(discussion.marker.paragraph)|\(comment.id)"
                guard seen.insert(key).inserted else { continue }
                list.append(Item(marker: discussion.marker, comment: comment))
            }
        }
        return list
            .sorted {
                if $0.comment.agree != $1.comment.agree { return $0.comment.agree > $1.comment.agree }
                if $0.comment.time != $1.comment.time { return $0.comment.time > $1.comment.time }
                if $0.marker.paragraph != $1.marker.paragraph {
                    return $0.marker.paragraph < $1.marker.paragraph
                }
                return $0.comment.id < $1.comment.id
            }
            .prefix(3)
            .map { $0 }
    }

    private var fallbackMarkers: [DpMarker] {
        Array(normalizedMarkers.prefix(3))
    }

    private func quote(for paragraph: Int) -> String {
        if paragraph < 0 { return chapterTitle }
        return paragraphs.indices.contains(paragraph) ? paragraphs[paragraph] : ""
    }

    var body: some View {
        GlassEffectContainer {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text("本章说")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(resolvedPalette.accent)
                    Text("\(total)")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(resolvedPalette.secondaryText)
                    if incomplete {
                        Text("部分段未加载")
                            .font(.caption2)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        if let onRetry {
                            Button("重试") { if !suppressTap { onRetry() } }
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(resolvedPalette.accent)
                        }
                    }
                    Spacer()
                    Button {
                        if !suppressTap { onOpenAll() }
                    } label: {
                        HStack(spacing: 2) {
                            Text("查看全部")
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        }
                        .font(.caption2)
                        .foregroundStyle(resolvedPalette.secondaryText)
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
                                    .foregroundStyle(resolvedPalette.secondaryText)
                                Text(quote(for: marker.paragraph))
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(resolvedPalette.text.opacity(0.85))
                                Spacer(minLength: 6)
                                Text("\(marker.count) 条")
                                    .font(.caption2)
                                    .foregroundStyle(resolvedPalette.secondaryText)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ForEach(items) { item in
                        Button {
                            if !suppressTap { onOpen(item.marker) }
                        } label: {
                            chapterCommentRow(item)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panghuGlass(cornerRadius: 18, tint: resolvedTint)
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
                        .foregroundStyle(resolvedPalette.text.opacity(0.3))
                }
            }
            .frame(width: 28, height: 28)
            .clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .frame(width: 28, height: 28)
                .foregroundStyle(resolvedPalette.text.opacity(0.3))
        }
    }

    private func chapterCommentRow(_ item: Item) -> some View {
        HStack(alignment: .top, spacing: 8) {
            avatar(for: item.comment)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.comment.user)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(resolvedPalette.secondaryText)
                Text(item.comment.displayText)
                    .font(.footnote)
                    .foregroundStyle(resolvedPalette.text.opacity(0.9))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 3) {
                Image(systemName: "hand.thumbsup").font(.system(size: 9))
                Text(SharedNumberFormatters.likes(item.comment.agree)).font(.system(size: 10))
            }
            .foregroundStyle(resolvedPalette.secondaryText)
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
    var palette: ReaderPalette? = nil
    var chapterTitle: String = ""

    @Environment(\.dismiss) private var dismiss

    private struct Entry: Identifiable {
        let marker: DpMarker
        let comment: DpComment
        var id: String { "\(marker.paragraph)|\(comment.id)" }
    }

    @State private var entries: [Entry] = []
    @State private var total = 0
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?
    @State private var frozenMarkers: [DpMarker] = []
    @State private var fetchedRawCount: [Int: Int] = [:]
    @State private var segmentHasMore: [Int: Bool] = [:]
    @State private var failedParagraphs: [Int] = []
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration = 0

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }
    private var activeMarkers: [DpMarker] {
        frozenMarkers.isEmpty ? DpMarker.normalized(markers) : frozenMarkers
    }
    private var hasMore: Bool { segmentHasMore.values.contains(true) }

    private static func sortEntries(_ list: [Entry]) -> [Entry] {
        list.sorted {
            if $0.comment.agree != $1.comment.agree { return $0.comment.agree > $1.comment.agree }
            if $0.comment.time != $1.comment.time { return $0.comment.time > $1.comment.time }
            if $0.marker.paragraph != $1.marker.paragraph {
                return $0.marker.paragraph < $1.marker.paragraph
            }
            return $0.comment.id < $1.comment.id
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if loading, entries.isEmpty, error == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在加载评论…")
                            .font(.footnote)
                            .foregroundStyle(resolvedPalette.secondaryText)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, entries.isEmpty {
                    ErrorState(message: error) { startLoad(reset: true) }
                } else if entries.isEmpty {
                    EmptyStateView(
                        icon: "text.bubble", title: "本章还没有讨论",
                        message: failedParagraphs.isEmpty
                            ? "这个书源没有返回段评或本章说。"
                            : "部分段加载失败，可重试。"
                    )
                    if !failedParagraphs.isEmpty {
                        Button("重试失败段") { startLoad(reset: false, retryFailed: true) }
                    }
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
            .background(resolvedPalette.sheetFill)
            .task {
                if frozenMarkers.isEmpty { frozenMarkers = DpMarker.normalized(markers) }
                startLoad(reset: true)
            }
            .onDisappear {
                loadGeneration += 1
                loadTask?.cancel()
                loadTask = nil
            }
        }
        .readerSheet(palette: resolvedPalette)
    }

    private var nativeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text("共 \(total) 条 · 已显示 \(entries.count) 条")
                    .font(.caption2)
                    .foregroundStyle(resolvedPalette.secondaryText)
                if !failedParagraphs.isEmpty {
                    HStack(spacing: 8) {
                        Text("\(failedParagraphs.count) 段加载失败")
                            .font(.caption2)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Button("重试") { startLoad(reset: false, retryFailed: true) }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(resolvedPalette.accent)
                            .disabled(loading || loadingMore)
                    }
                }
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        if entry.marker.paragraph < 0 {
                            Text("章节标题")
                                .font(.caption2)
                                .foregroundStyle(resolvedPalette.secondaryText)
                        }
                        DpCommentCard(
                            comment: entry.comment,
                            theme: theme,
                            palette: resolvedPalette,
                            mediaURL: { provider.mediaURL($0) }
                        )
                    }
                }
                if loadingMore {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 8)
                } else if hasMore {
                    Button {
                        startLoad(reset: false)
                    } label: {
                        Text("加载更多")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .disabled(loading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(resolvedPalette.sheetFill)
    }

    private func startLoad(reset: Bool, retryFailed: Bool = false) {
        if reset {
            if loading, loadTask != nil, !entries.isEmpty { return }
        } else {
            guard !loading, !loadingMore else { return }
            guard retryFailed ? !failedParagraphs.isEmpty : hasMore else { return }
        }
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        let provider = provider
        let chapter = index
        let snapshotMarkers = activeMarkers
        loadTask = Task {
            await load(
                reset: reset, retryFailed: retryFailed, generation: generation,
                provider: provider, chapter: chapter, snapshotMarkers: snapshotMarkers
            )
            if loadGeneration == generation { loadTask = nil }
        }
    }

    private func load(
        reset: Bool, retryFailed: Bool, generation: Int,
        provider: any ReaderDataProvider, chapter: Int,
        snapshotMarkers: [DpMarker]
    ) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && loadGeneration == generation
        }
        if reset {
            loading = true
            error = nil
            entries = []
            fetchedRawCount = [:]
            segmentHasMore = [:]
            failedParagraphs = []
            total = snapshotMarkers.reduce(0) { $0 + $1.count }
        } else {
            loadingMore = true
        }
        defer {
            if isCurrent() {
                loading = false
                loadingMore = false
            }
        }
        let targets: [(marker: DpMarker, offset: Int, limit: Int)]
        if reset {
            targets = snapshotMarkers.map { ($0, 0, 10) }
        } else if retryFailed {
            targets = snapshotMarkers
                .filter { failedParagraphs.contains($0.paragraph) }
                .map { ($0, fetchedRawCount[$0.paragraph] ?? 0, 10) }
        } else {
            targets = snapshotMarkers
                .filter { segmentHasMore[$0.paragraph] == true }
                .map { ($0, fetchedRawCount[$0.paragraph] ?? 0, 6) }
        }
        var failures: [String] = []
        var start = 0
        while start < targets.count {
            guard isCurrent() else { return }
            let end = min(start + 8, targets.count)
            let chunk = Array(targets[start..<end])
            start = end
            let part = await withTaskGroup(
                of: (DpMarker, DpPanelResult?, String?).self
            ) { group in
                for target in chunk {
                    group.addTask {
                        guard !Task.isCancelled else { return (target.marker, nil, nil) }
                        guard await CommentRequestLimiter.shared.acquire(priority: .allComments) else {
                            return (target.marker, nil, "已取消")
                        }
                        do {
                            let panel = try await provider.paragraphCommentPanel(
                                index: chapter,
                                paragraph: target.marker.paragraph,
                                offset: target.offset,
                                limit: target.limit,
                                tab: "all",
                                sort: "hot",
                                panelURLHint: target.marker.url,
                                forceRefresh: retryFailed,
                                priority: .allComments
                            )
                            await MainActor.run { CommentRequestLimiter.shared.release() }
                            return (target.marker, panel, nil)
                        } catch {
                            await MainActor.run { CommentRequestLimiter.shared.release() }
                            return (target.marker, nil, error.localizedDescription)
                        }
                    }
                }
                var out: [(DpMarker, DpPanelResult?, String?)] = []
                for await item in group { out.append(item) }
                return out
            }
            guard isCurrent() else { return }
            var merged = entries
            var seen = Set(merged.map(\.id))
            var failed = Set(failedParagraphs)
            for (marker, panel, failure) in part {
                if let failure {
                    failures.append(failure)
                    failed.insert(marker.paragraph)
                    continue
                }
                guard let panel else { continue }
                // offset 按原始列表坐标推进，不按去重/过滤后条数。
                let base = reset ? 0 : (fetchedRawCount[marker.paragraph] ?? 0)
                fetchedRawCount[marker.paragraph] = base + panel.comments.count
                segmentHasMore[marker.paragraph] = panel.hasMore
                let incomplete = panel.isStaleCache
                    || panel.unavailableReason == "htmlOnly"
                    || panel.unavailableReason == "unsupported"
                if incomplete {
                    failed.insert(marker.paragraph)
                } else {
                    failed.remove(marker.paragraph)
                }
                for comment in DpComment.normalized(panel.comments) {
                    let entry = Entry(marker: marker, comment: comment)
                    if seen.insert(entry.id).inserted {
                        merged.append(entry)
                    }
                }
            }
            failedParagraphs = failed.sorted()
            entries = Self.sortEntries(merged)
        }
        if reset, entries.isEmpty, !failures.isEmpty {
            error = failures.first ?? provider.commentsUnavailableMessage
        }
    }
}

/// 阅读器里的「热评 / 本章说」面板：卡片图 + 章末讨论。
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
    var palette: ReaderPalette? = nil
    var incomplete: Bool = false
    var onRetry: (() -> Void)? = nil

    @State private var panelMarker: DpMarker?
    @State private var panelQuote = ""

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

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
                    ForEach(Array(DpCard.normalized(cards).enumerated()), id: \.offset) { _, card in
                        DpCardView(card: card, theme: theme, provider: provider,
                                   palette: resolvedPalette)
                    }
                    if !markers.isEmpty {
                        ChapterCommentsSection(
                            discussions: discussions,
                            markers: markers,
                            paragraphs: paragraphs,
                            theme: theme,
                            provider: provider,
                            onOpen: { marker in open(marker) },
                            onOpenAll: onShowAll,
                            palette: resolvedPalette,
                            chapterTitle: chapterTitle,
                            incomplete: incomplete,
                            onRetry: onRetry
                        )
                    }
                }
                .padding(16)
            }
            .background(resolvedPalette.sheetFill)
            .navigationTitle("热评 · 本章说")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .readerSheet(palette: resolvedPalette)
        .sheet(item: $panelMarker) { marker in
            DpPanelView(
                provider: provider,
                book: book,
                index: index,
                marker: marker,
                quote: panelQuote,
                theme: theme,
                palette: resolvedPalette,
                cards: cards
            )
            .presentationDetents([.medium, .large])
            .readerSheet(palette: resolvedPalette)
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

/// 一个段落的段评聚合；热评取点赞最高的一条。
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
    var palette: ReaderPalette? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "text.quote").font(.system(size: 9, weight: .semibold))
                Text("引用原文").font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(resolvedPalette.secondaryText)
            Text(text)
                .font(.footnote)
                .foregroundStyle(resolvedPalette.text.opacity(0.85))
                .lineLimit(lineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(resolvedPalette.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(resolvedPalette.text.opacity(0.08))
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
    var palette: ReaderPalette? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

    var body: some View {
        Group {
            if !comment.avatar.isEmpty, let url = provider?.mediaURL(comment.avatar) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .foregroundStyle(resolvedPalette.text.opacity(0.3))
                    }
                }
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .foregroundStyle(resolvedPalette.text.opacity(0.3))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// 正文里紧跟对应段落的热评：玻璃气泡卡片，点开该段的全部段评。
struct GodCommentCard: View {
    let comment: DpComment
    let theme: ReaderTheme
    var tint: Color? = nil
    var palette: ReaderPalette? = nil
    let provider: (any ReaderDataProvider)?
    let onTap: () -> Void

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .center, spacing: 8) {
                CommentAvatarView(comment: comment, theme: theme, provider: provider,
                                  size: 28, palette: resolvedPalette)
                Text("热评")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(resolvedPalette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
                Text(comment.displayText)
                    .font(.callout)
                    .foregroundStyle(resolvedPalette.text)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panghuGlass(cornerRadius: 18, tint: tint ?? resolvedPalette.glassTint)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("热评：\(comment.displayText)")
    }
}

/// 卷页模式把热评渲染成图片插进正文，这里是不带按钮/玻璃材质的画图版本。
struct GodCommentArtCard: View {
    let comment: DpComment
    let theme: ReaderTheme
    let width: CGFloat
    var targetHeight: CGFloat? = nil
    var fill: Color? = nil
    var palette: ReaderPalette? = nil
    var avatarImage: UIImage? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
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
                    .foregroundStyle(resolvedPalette.text.opacity(0.3))
            }
            Text("热评")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(resolvedPalette.accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
            Text(comment.displayText)
                .font(.callout)
                .foregroundStyle(resolvedPalette.text)
                .lineLimit(1)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: width, alignment: .leading)
        .frame(width: width, height: targetHeight, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(fill ?? resolvedPalette.artFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(resolvedPalette.text.opacity(0.12))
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
    var palette: ReaderPalette? = nil
    var incomplete: Bool = false

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0, forcePurpleAccent: theme == .lilac
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("本章说")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(resolvedPalette.accent)
                Text("\(total)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(resolvedPalette.secondaryText)
                if incomplete {
                    Text("部分段未加载")
                        .font(.caption2)
                        .foregroundStyle(resolvedPalette.secondaryText)
                }
                Spacer()
                HStack(spacing: 2) {
                    Text("查看全部")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                }
                .font(.caption2)
                .foregroundStyle(resolvedPalette.secondaryText)
            }
            if rows.isEmpty {
                ForEach(Array(fallbackRows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) {
                        Text(row.title)
                            .font(.caption2)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Text(row.quote)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(resolvedPalette.text.opacity(0.85))
                        Spacer(minLength: 6)
                        Text(row.countText)
                            .font(.caption2)
                            .foregroundStyle(resolvedPalette.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 8) {
                        if let avatarImage = row.avatarImage {
                            Image(uiImage: avatarImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 28, height: 28)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable()
                                .frame(width: 28, height: 28)
                                .foregroundStyle(resolvedPalette.text.opacity(0.3))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.comment.user)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(resolvedPalette.secondaryText)
                            Text(row.comment.displayText)
                                .font(.footnote)
                                .foregroundStyle(resolvedPalette.text.opacity(0.9))
                                .lineLimit(4)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        HStack(spacing: 3) {
                            Image(systemName: "hand.thumbsup").font(.system(size: 9))
                            Text(SharedNumberFormatters.likes(row.comment.agree))
                                .font(.system(size: 10))
                        }
                        .foregroundStyle(resolvedPalette.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(14)
        .frame(width: width, alignment: .leading)
        .frame(width: width, height: targetHeight, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(fill ?? resolvedPalette.artFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(resolvedPalette.text.opacity(0.12))
        )
    }
}
