import SwiftUI
import UIKit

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
    /// 优化2：markers 整组拉取失败（未知空）与真无段评区分：
    /// 失败显式报错+重试，不用「本章没有段评」冒充真空态。
    var markersFetchFailed: Bool = false
    var onRetryMarkers: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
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
                    if provider.commentCapabilityState == .unsupported {
                        // 优化6：不支持就明说，不用「本章没有段评」冒充真空态。
                        EmptyStateView(
                            icon: "text.bubble",
                            title: "该书源不支持段评",
                            message: provider.commentsUnsupportedReason
                                ?? provider.commentsUnavailableMessage
                        )
                    } else if markersFetchFailed {
                        ErrorState(message: "段评加载失败，本章段评还没拉到。") {
                            onRetryMarkers?()
                        }
                    } else {
                        EmptyStateView(icon: "text.bubble", title: "本章没有段评", message: "这个书源没有返回段评数据。")
                    }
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

/// 本章说 Top-3 的空态（段引 fallback 已删）：items 为空时按它显示。
/// loading——讨论还在拉；empty——拉完了确实 0 条评论；partial——部分段拉失败。
enum Top3EmptyState {
    case loading
    case empty
    case partial
    case unsupported
}

/// Top-3 讨论的完成度：滚动/卷页/预热共用同一口径，由调用方按讨论
/// 拉取状态传入，不得由卡片自己猜（预热用的目标章讨论与当前章 state 不同）。
struct Top3DiscussionState {
    var complete: Bool = false
    var failedParagraphs: [Int] = []
    /// 优化2：整组拉取失败（markers 未知、重试耗尽等）且无
    /// 具体失败段时同样是部分失败，不许停在加载中假状态。
    var fetchFailed: Bool = false
    /// 书源明确不支持讨论：章末明说，不冒充真空/失败。
    var unsupported: Bool = false
    /// 标题行「部分段未加载」指示：未完成且有失败段/整组失败。
    var incomplete: Bool {
        !unsupported && !complete && (!failedParagraphs.isEmpty || fetchFailed)
    }
    /// items 为空时显示哪种空态。
    var emptyState: Top3EmptyState {
        if unsupported { return .unsupported }
        if complete { return .empty }
        if !failedParagraphs.isEmpty || fetchFailed { return .partial }
        return .loading
    }
    /// Top-3 是否已定稿（可写入分页缓存）：拉完或明确不支持才定稿；
    /// 加载中/部分失败时不定稿，排版只作临时显示，不写磁盘缓存。
    var isFinal: Bool { complete || unsupported }
    /// 分页 key / 卡片图 key 里的状态份：定稿、加载中、部分失败各不相同，
    /// 讨论到了换 key 重排，旧的空态版布局不会被复用。
    var keyPart: String {
        if unsupported { return "unsupported" }
        if complete { return "complete" }
        if !failedParagraphs.isEmpty || fetchFailed {
            return "partial:" + failedParagraphs.map(String.init).joined(separator: ",")
                + (fetchFailed ? ":failed" : "")
        }
        return "loading"
    }
}

/// 三期 作者说（孤岛 authorNote）：独立卡展示。1.9.181 评论与正文
/// 解耦：正文提取不到（note 为空）只隐藏正文，不挡作者说评论；
/// 两者都空才不占位、不造假。评论接 authorNoteCommentsPage 翻页
/// （首屏是整章交付带的第一页，pageSize 20，满页才可能有下一页；
/// 翻页结果 hasMore 为准）。UI 走胖虎皮，与本章说卡同皮。
@MainActor
struct AuthorNoteSection: View {
    let note: AuthorNote
    var comments: [DpComment] = []
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    var mediaURL: ((String) -> URL?)? = nil
    /// 翻页源：provider + 章号齐全才显示「加载更多作者说评论」。
    var provider: (any ReaderDataProvider)? = nil
    var chapterIndex: Int? = nil
    /// author 区域 CSS（直 resolve，不读 Resolver 防串主题）。
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false
    var cssPageMode: String? = nil

    @State private var extraComments: [DpComment] = []
    @State private var loadedPage = 1
    @State private var hasMore: Bool? = nil
    @State private var loadingMore = false
    @State private var loadFailed = false

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    private var allComments: [DpComment] {
        var seen = Set<String>()
        return (comments + extraComments).filter { seen.insert($0.id).inserted }
    }

    private var canLoadMore: Bool {
        guard provider != nil, chapterIndex != nil else { return false }
        if let hasMore { return hasMore }
        return comments.count >= 20
    }

    var body: some View {
        if !note.isEmpty || !allComments.isEmpty {
            PanghuGlassContainer {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        ReaderCSSRegionText(
                            text: "作者说", region: .author, part: "header",
                            extra: ["user": note.user],
                            baseFontSize: 14,
                            fallbackFont: .system(size: 14, weight: .semibold),
                            fallbackColor: resolvedPalette.accent,
                            sheet: css.author, dark: cssDark,
                            pageMode: cssPageMode)
                        if !note.user.isEmpty {
                            ReaderCSSRegionText(
                                text: note.user, region: .author, part: "user",
                                extra: ["user": note.user],
                                baseFontSize: 12, fallbackFont: .caption,
                                fallbackColor: resolvedPalette.secondaryText,
                                sheet: css.author, dark: cssDark,
                                pageMode: cssPageMode)
                        }
                        Spacer()
                        if !note.timeText.isEmpty {
                            Text(note.timeText)
                                .font(.caption2)
                                .foregroundStyle(resolvedPalette.secondaryText)
                        }
                    }
                    if !note.text.isEmpty {
                        ReaderCSSRegionText(
                            text: note.text, region: .author, part: "text",
                            extra: ["user": note.user],
                            baseFontSize: 15,
                            fallbackFont: .system(size: 15),
                            fallbackColor: resolvedPalette.text,
                            sheet: css.author, dark: cssDark,
                            pageMode: cssPageMode)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(Array(note.images.enumerated()), id: \.offset) { _, src in
                        if let url = mediaURL?(src) {
                            AsyncImage(url: url) { image in
                                image.resizable().scaledToFit()
                            } placeholder: {
                                Color.clear.frame(height: 1)
                            }
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    if !allComments.isEmpty {
                        Divider()
                        ForEach(allComments, id: \.id) { comment in
                            DpCommentCardWithReplies(
                                comment: comment, provider: provider,
                                chapterIndex: chapterIndex ?? 0,
                                paragraph: (provider != nil && chapterIndex != nil) ? -11 : nil,
                                theme: theme, palette: resolvedPalette,
                                mediaURL: { mediaURL?($0) }
                            )
                        }
                    }
                    if loadingMore {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 4)
                    } else if canLoadMore || loadFailed {
                        if loadFailed {
                            // 优化2：翻页失败明说，不只换按钮文案，
                            // 已加载的作者说/评论保留不清空。
                            Text("作者说评论加载失败，可重试。")
                                .font(.caption)
                                .foregroundStyle(resolvedPalette.secondaryText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Button {
                            loadMore()
                        } label: {
                            ReaderCSSRegionText(
                                text: loadFailed ? "重试加载作者说评论" : "加载更多作者说评论",
                                region: .author, part: "more",
                                baseFontSize: 13,
                                fallbackFont: .footnote.weight(.medium),
                                fallbackColor: resolvedPalette.accent,
                                sheet: css.author, dark: cssDark,
                                pageMode: cssPageMode)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .panghuGlass(cornerRadius: 16, tint: resolvedPalette.glassTint)
                .background(authorBodyBackground)
            }
            .onChange(of: chapterIndex) { _, _ in
                extraComments = []
                loadedPage = 1
                hasMore = nil
                loadingMore = false
                loadFailed = false
            }
        }
    }

    /// author.body 容器底色（body 优先、整体兜底）。
    private var authorBodyBackground: some View {
        let context = ReaderCSSContext(
            dark: cssDark,
            pageMode: cssPageMode
                ?? UserDefaults.standard.string(forKey: "reader.turnMode")
                ?? "curl",
            region: "author", part: "body")
        let body = ReaderCSSRegionValues(
            style: css.author.resolve(part: "body", context: context,
                                      baseFontSize: 16),
            baseFontSize: 16)
        let overall = ReaderCSSRegionValues(
            style: css.author.resolve(part: nil, context: context,
                                      baseFontSize: 16),
            baseFontSize: 16)
        let color = body.backgroundColor ?? overall.backgroundColor
        let radius = body.hasShape ? body.cornerRadius
            : (overall.hasShape ? overall.cornerRadius : 16)
        return RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(color?.opacity(body.backgroundOpacity) ?? Color.clear)
    }

    private func loadMore() {
        guard !loadingMore, let provider, let chapterIndex else { return }
        loadingMore = true
        loadFailed = false
        let nextPage = loadedPage + 1
        Task {
            let page = await provider.authorNoteCommentsPage(
                index: chapterIndex, page: nextPage)
            loadingMore = false
            guard let page else {
                loadFailed = true
                return
            }
            loadedPage = nextPage
            hasMore = page.hasMore && !page.comments.isEmpty
            var seen = Set(allComments.map(\.id))
            extraComments += page.comments.filter { seen.insert($0.id).inserted }
        }
    }
}

/// 优化2 作者说失败卡：作者说组拉取失败且无内容时只空这一
/// 块，显式写明失败原因并给重试；正文/段评/热评/本章说不受
/// 影响。与作者说卡同皮，不冒充「本章没有作者说」真空态。
@MainActor
struct AuthorNoteFailureCard: View {
    let message: String
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    var retrying: Bool = false
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false
    var cssPageMode: String? = nil
    let onRetry: () -> Void

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        PanghuGlassContainer {
            VStack(alignment: .leading, spacing: 8) {
                ReaderCSSRegionText(
                    text: "作者说", region: .author, part: "header",
                    baseFontSize: 14,
                    fallbackFont: .system(size: 14, weight: .semibold),
                    fallbackColor: resolvedPalette.accent,
                    sheet: css.author, dark: cssDark,
                    pageMode: cssPageMode)
                ReaderCSSRegionText(
                    text: "作者说加载失败：\(message)", region: .author,
                    part: "text", baseFontSize: 12, fallbackFont: .caption,
                    fallbackColor: resolvedPalette.secondaryText,
                    sheet: css.author, dark: cssDark,
                    pageMode: cssPageMode)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { onRetry() } label: {
                    ReaderCSSRegionText(
                        text: retrying ? "正在重试…" : "重试",
                        region: .author, part: "more", baseFontSize: 12,
                        fallbackFont: .caption.weight(.semibold),
                        fallbackColor: resolvedPalette.accent,
                        sheet: css.author, dark: cssDark,
                        pageMode: cssPageMode)
                }
                    .disabled(retrying)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panghuGlass(cornerRadius: 16, tint: resolvedPalette.glassTint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 优化6 章末不支持说明卡：书源不支持段评/本章说时，章末
/// 明确显示「该书源不支持」及原因，替代无声消失（用户分不清
/// 是不支持、没加载还是真没评论）。与本章说卡同皮，不带
/// 「查看全部」和重试——点进去也不会有数据，不冒充可恢复。
@MainActor
struct UnsupportedCommentsCard: View {
    let reason: String
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    var tint: Color? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }
    private var resolvedTint: Color { tint ?? resolvedPalette.glassTint }

    var body: some View {
        PanghuGlassContainer {
            VStack(alignment: .leading, spacing: 8) {
                Text("本章说")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(resolvedPalette.accent)
                Text("该书源不支持段评/本章说：\(reason)")
                    .font(.caption)
                    .foregroundStyle(resolvedPalette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panghuGlass(cornerRadius: 16, tint: resolvedTint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 章末「本章说」：直接铺玻璃气泡卡片，点某一条进入该段的全部段评。
@MainActor
struct ChapterCommentsSection: View {
    let discussions: [ParagraphDiscussion]
    let markers: [DpMarker]
    let theme: ReaderTheme
    let provider: (any ReaderDataProvider)?
    let onOpen: (DpMarker) -> Void
    let onOpenAll: () -> Void
    var chapterIndex: Int? = nil
    var suppressTap = false
    var tint: Color? = nil
    var palette: ReaderPalette? = nil
    var incomplete: Bool = false
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false
    var cssPageMode: String? = nil

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(
            count: total, dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            pageMode: cssPageMode
                ?? UserDefaults.standard.string(forKey: "reader.turnMode")
                ?? "curl",
            region: "chapter")
    }
    private func chapterText(_ text: String, part: String,
                             base: Double, font: Font,
                             color: Color,
                             lineLimit: Int? = nil) -> ReaderCSSRegionText {
        ReaderCSSRegionText(
            text: text, region: .chapter, part: part,
            extra: ["count": String(total)], baseFontSize: base,
            fallbackFont: font, fallbackColor: color,
            fallbackLineLimit: lineLimit, sheet: css.chapter,
            dark: cssDark, pageMode: cssPageMode)
    }
    private func cssPart(_ part: String) -> ReaderCSSStyle {
        css.chapter.resolve(part: part, context: cssContext, baseFontSize: 16)
    }
    private var cssOverall: ReaderCSSStyle {
        css.chapter.resolve(part: nil, context: cssContext, baseFontSize: 16)
    }
    /// 本章讨论是否已拉完：items 为空时靠它区分加载中与真空态。
    var discussionsComplete: Bool = false
    var onRetry: (() -> Void)? = nil
    /// 菜单落位：热评模板（圆角/边框/内边距/头像；用户名恒显不跟 showUser）。
    var template: HotCardTemplate = HotCardTemplateStore.current()

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }
    private var resolvedTint: Color { tint ?? resolvedPalette.glassTint }

    /// items 为空时的空态：拉完了且 0 条是真空态；未完成且有失败段是部分失败；
    /// 其余（未完成、无失败）是加载中。段引 fallback 已删，不再画段引行。
    private var emptyState: Top3EmptyState {
        if discussionsComplete { return .empty }
        if incomplete { return .partial }
        return .loading
    }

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

    var body: some View {
        PanghuGlassContainer {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    chapterText("本章说", part: "header", base: 14,
                                font: .system(size: 14, weight: .semibold),
                                color: resolvedPalette.accent)
                    chapterText("\(total)", part: "count", base: 14,
                                font: .system(size: 14, weight: .semibold),
                                color: resolvedPalette.secondaryText)
                    // 「部分段未加载」指示只在有 Top-3 行时挂标题行；
                    // items 为空的部分失败由下面的空态正文显示，不重复挂两处。
                    if incomplete && !items.isEmpty {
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
                            chapterText("查看全部", part: "more", base: 11,
                                        font: .caption2,
                                        color: resolvedPalette.secondaryText)
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(resolvedPalette.secondaryText)
                        }
                    }
                    .buttonStyle(.plain)
                }
                if items.isEmpty {
                    top3EmptyBody
                } else {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                if !suppressTap { onOpen(item.marker) }
                            } label: {
                                chapterCommentRow(item)
                            }
                            .buttonStyle(.plain)
                            if let chapterIndex, !suppressTap {
                                DpRepliesExpander(
                                    comment: item.comment, provider: provider,
                                    chapterIndex: chapterIndex,
                                    paragraph: item.marker.paragraph,
                                    theme: theme, palette: resolvedPalette)
                            }
                        }
                    }
                }
            }
            // 内边距按模板缩放：默认模板 12/6 → 14/14，与改版前一致。
            .padding(.horizontal, template.paddingH + 2)
            .padding(.vertical, template.paddingV + 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panghuGlass(cornerRadius: template.cornerRadius,
                         tint: template.backgroundHex.isEmpty ? resolvedTint
                            : template.backgroundColor(palette: resolvedPalette))
            .overlay(
                RoundedRectangle(cornerRadius: template.cornerRadius, style: .continuous)
                    .strokeBorder(template.borderColor(palette: resolvedPalette),
                                  lineWidth: template.borderWidth)
            )
            .background(chapterBodyBackground)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// chapter.body 容器底色（body 优先、整体兜底）。
    private var chapterBodyBackground: some View {
        let body = ReaderCSSRegionValues(
            style: cssPart("body"), baseFontSize: 16)
        let overall = ReaderCSSRegionValues(
            style: cssOverall, baseFontSize: 16)
        let color = body.backgroundColor ?? overall.backgroundColor
        let radius = body.hasShape ? body.cornerRadius
            : (overall.hasShape ? overall.cornerRadius
               : template.cornerRadius)
        return RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(color?.opacity(body.backgroundOpacity) ?? Color.clear)
    }

    /// 空态正文：加载中只显示进度；真空态与部分失败显示说明 + 重试。
    /// 部分失败的重试按钮放在这里（标题行只在有 Top-3 行时才挂重试）。
    @ViewBuilder
    private var top3EmptyBody: some View {
        switch emptyState {
        case .loading:
            HStack(spacing: 8) {
                // 与卷页卡图/旧 ArtCard 同款三点脉冲（直径 8、间距 8），
                // 不再用系统转圈，滚动与卷页加载态一致。
                ThreeDotPulse(tint: resolvedPalette.secondaryText)
                Text("段评加载中…")
                    .font(.caption)
                    .foregroundStyle(resolvedPalette.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .empty:
            VStack(alignment: .leading, spacing: 8) {
                chapterText("本章还没有段评", part: "text", base: 12,
                            font: .caption,
                            color: resolvedPalette.secondaryText)
                if let onRetry {
                    Button("重试") { if !suppressTap { onRetry() } }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .partial:
            VStack(alignment: .leading, spacing: 8) {
                chapterText("部分段的段评没能加载", part: "text", base: 12,
                            font: .caption,
                            color: resolvedPalette.secondaryText)
                if let onRetry {
                    Button("重试") { if !suppressTap { onRetry() } }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .unsupported:
            Text("该书源不支持段评/本章说")
                .font(.caption)
                .foregroundStyle(resolvedPalette.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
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
            if template.showAvatar {
                avatar(for: item.comment)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(item.comment.user)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(resolvedPalette.secondaryText)
                    if item.comment.isAuthor {
                        Text("作者")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(resolvedPalette.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
                    }
                    if !item.comment.timeText.isEmpty {
                        Text(item.comment.timeText)
                            .font(.system(size: 10))
                            .foregroundStyle(resolvedPalette.secondaryText)
                    }
                }
                chapterText(item.comment.displayText, part: "text",
                            base: 13, font: .footnote,
                            color: resolvedPalette.text.opacity(0.9),
                            lineLimit: 4)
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
    /// 三期 作者说 + 作者说评论（四组预留结果；后端接口未到前为空）。
    var authorNote: AuthorNote? = nil
    var authorNoteComments: [DpComment] = []
    /// 优化2 作者说组失败：无作者说内容时显式失败卡+重试，
    /// 不被本章说列表/空态吞掉。
    var authorError: String? = nil
    var authorRetrying: Bool = false
    var onRetryAuthor: (() -> Void)? = nil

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
    /// 优化2：加载更多/重试失败段失败的显式提示（已有条目
    /// 保留，只提示这一页没拉到并可重试，不静默无反应）。
    @State private var loadMoreError: String?
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration = 0
    /// 三期 本章说独立分页源：provider.chapterCommentsPage 有数据时
    /// 走独立分页（page 翻页），nil 时回退逐段 discussions 拆分。
    @State private var independentPage = 0
    @State private var independentHasMore = false
    @State private var usingIndependentSource = false

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }
    private var activeMarkers: [DpMarker] {
        frozenMarkers.isEmpty ? DpMarker.normalized(markers) : frozenMarkers
    }
    private var hasMore: Bool {
        usingIndependentSource ? independentHasMore
            : segmentHasMore.values.contains(true)
    }
    /// 作者说正文或评论任一有内容就算有作者说（1.9.181 解耦）：
    /// 本章说 0 条时也不能把作者说评论挡在空态后面。
    private var hasAuthorContent: Bool {
        (authorNote.map { !$0.isEmpty } ?? false) || !authorNoteComments.isEmpty
    }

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
                } else if let error, entries.isEmpty, !hasAuthorContent {
                    ErrorState(message: error) { startLoad(reset: true) }
                } else if entries.isEmpty, !hasAuthorContent {
                    if provider.commentCapabilityState == .unsupported {
                        // 优化6：不支持就明说原因，不冒充真空态。
                        EmptyStateView(
                            icon: "text.bubble", title: "该书源不支持讨论",
                            message: provider.commentsUnsupportedReason
                                ?? provider.commentsUnavailableMessage
                        )
                    } else {
                        EmptyStateView(
                            icon: "text.bubble", title: "本章还没有讨论",
                            message: failedParagraphs.isEmpty
                                ? "这个书源没有返回段评或本章说。"
                                : "部分段加载失败，可重试。"
                        )
                    }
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
                if hasAuthorContent {
                    AuthorNoteSection(
                        note: authorNote ?? AuthorNote(),
                        comments: authorNoteComments,
                        theme: theme, palette: resolvedPalette,
                        mediaURL: { provider.mediaURL($0) },
                        provider: provider, chapterIndex: index
                    )
                } else if let authorError {
                    AuthorNoteFailureCard(
                        message: authorError, theme: theme,
                        palette: resolvedPalette, retrying: authorRetrying
                    ) { onRetryAuthor?() }
                }
                if let banner = loadMoreError ?? (entries.isEmpty ? error : nil) {
                    // 优化2：本章说这一页/重试失败明说+重试；
                    // 已有条目与作者说保留，不整页变错误态。
                    HStack(spacing: 8) {
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Button("重试") {
                            if entries.isEmpty {
                                startLoad(reset: true)
                            } else if !failedParagraphs.isEmpty {
                                startLoad(reset: false, retryFailed: true)
                            } else {
                                startLoad(reset: false)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                        .disabled(loading || loadingMore)
                    }
                }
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
                        if entry.marker.paragraph < 0, !usingIndependentSource {
                            Text("章节标题")
                                .font(.caption2)
                                .foregroundStyle(resolvedPalette.secondaryText)
                        }
                        DpCommentCardWithReplies(
                            comment: entry.comment, provider: provider,
                            chapterIndex: index,
                            paragraph: usingIndependentSource
                                ? entry.comment.paragraph
                                : entry.marker.paragraph,
                            theme: theme, palette: resolvedPalette,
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
            loadMoreError = nil
            entries = []
            fetchedRawCount = [:]
            segmentHasMore = [:]
            failedParagraphs = []
            independentPage = 0
            independentHasMore = false
            usingIndependentSource = false
            total = snapshotMarkers.reduce(0) { $0 + $1.count }
        } else {
            loadingMore = true
            loadMoreError = nil
        }
        // 1.9.181：清状态的 defer 必须在所有 return 之前注册。
        // 旧代码注册在独立分页分支之后，独立源成功 return 永远清不掉
        // loading/loadingMore：加载更多恒禁用、0 条恒转圈。
        defer {
            if isCurrent() {
                loading = false
                loadingMore = false
            }
        }
        // 独立源重试失败段：重拉已加载页合并，failedParagraphs 以
        // 后端最新返回为准；拉不到保留失败提示可再重试，不清 entries。
        if retryFailed, usingIndependentSource {
            var merged = entries
            var seen = Set(merged.map(\.id))
            var latestFailed: [Int]? = nil
            for pageNumber in 1...max(1, independentPage) {
                guard isCurrent() else { return }
                guard let page = await provider.chapterCommentsPage(
                    index: chapter, page: pageNumber) else { break }
                latestFailed = page.failedParagraphs
                independentHasMore = page.hasMore
                if page.total > 0 { total = page.total }
                for comment in page.comments {
                    // 条目段号保留（后端带 paragraph 时），楼中楼按段查；
                    // 未知段号 -1，入口不给、不猜段。
                    let entry = Entry(
                        marker: DpMarker(paragraph: comment.paragraph ?? -1,
                                         count: page.total),
                        comment: comment)
                    if seen.insert(entry.id).inserted { merged.append(entry) }
                }
            }
            if let latestFailed {
                failedParagraphs = latestFailed
                entries = Self.sortEntries(merged)
            } else {
                // 优化2：重试失败段本身又失败，明说可再重试，
                // 不静默保留旧失败段装作重试过了。
                loadMoreError = "本章说重试失败，可再重试。"
            }
            return
        }
        // 三期 独立分页源优先：后端 getChapterComments 到位后自动切换，
        // 未到位（nil）回退下面逐段拆分，行为与改版前一致。
        if !retryFailed, reset || usingIndependentSource {
            let nextPage = reset ? 1 : independentPage + 1
            let page = await provider.chapterCommentsPage(
                index: chapter, page: nextPage)
            guard isCurrent() else { return }
            if let page {
                usingIndependentSource = true
                independentPage = nextPage
                independentHasMore = page.hasMore
                // 1.9.181：后端部分段失败接通提示与重试。
                failedParagraphs = page.failedParagraphs
                if page.total > 0 { total = page.total }
                var merged = reset ? [] : entries
                var seen = Set(merged.map(\.id))
                for comment in page.comments {
                    let entry = Entry(
                        marker: DpMarker(paragraph: comment.paragraph ?? -1,
                                         count: page.total),
                        comment: comment)
                    if seen.insert(entry.id).inserted { merged.append(entry) }
                }
                entries = Self.sortEntries(merged)
                return
            }
            if usingIndependentSource {
                // 优化2：独立源加载更多失败明说+重试，已有
                // 条目保留，不静默无反应也不清列表。
                loadMoreError = "本章说加载失败，可重试。"
                return
            }
            if provider.supportsChapterInteraction, snapshotMarkers.isEmpty {
                // 后端独立接口失败且无 markers 可逐段回退：
                // 显式失败，不用「本章还没有讨论」冒充真空。
                error = "本章说加载失败，可重试。"
                return
            }
            // 首屏独立源无数据（本地源无接口/后端失败）回退
            // 逐段拆分容错；逐段再失败由下面 failures 显式报错。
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
        if entries.isEmpty, !failures.isEmpty {
            error = failures.first ?? provider.commentsUnavailableMessage
        } else if !failures.isEmpty {
            // 优化2：加载更多/重试失败段时已有条目保留，
            // 这一页的失败显式提示可重试，不静默。
            loadMoreError = "部分段加载失败，可重试："
                + (failures.first ?? provider.commentsUnavailableMessage)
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
    var discussionsComplete: Bool = false
    var onRetry: (() -> Void)? = nil
    /// 三期 作者说（四组预留结果；为空不占位）。
    var authorNote: AuthorNote? = nil
    var authorNoteComments: [DpComment] = []
    /// 优化2 作者说组失败：显式失败卡+重试，不静默消失。
    var authorError: String? = nil
    var authorRetrying: Bool = false
    var onRetryAuthor: (() -> Void)? = nil
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false
    var cssPageMode: String? = nil

    @State private var panelMarker: DpMarker?
    @State private var panelQuote = ""

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if (authorNote.map { !$0.isEmpty } ?? false)
                        || !authorNoteComments.isEmpty {
                        AuthorNoteSection(
                            note: authorNote ?? AuthorNote(),
                            comments: authorNoteComments,
                            theme: theme, palette: resolvedPalette,
                            mediaURL: { provider.mediaURL($0) },
                            provider: provider, chapterIndex: index,
                            css: css, cssDark: cssDark,
                            cssPageMode: cssPageMode
                        )
                    } else if let authorError {
                        AuthorNoteFailureCard(
                            message: authorError, theme: theme,
                            palette: resolvedPalette,
                            retrying: authorRetrying,
                            css: css, cssDark: cssDark,
                            cssPageMode: cssPageMode
                        ) { onRetryAuthor?() }
                    }
                    if cards.isEmpty, markers.isEmpty, !incomplete,
                       authorNote?.isEmpty ?? true,
                       authorNoteComments.isEmpty, authorError == nil {
                        if provider.commentCapabilityState == .unsupported {
                            // 优化6：不支持就明说原因，不冒充真空态。
                            EmptyStateView(
                                icon: "text.bubble",
                                title: "该书源不支持讨论",
                                message: provider.commentsUnsupportedReason
                                    ?? provider.commentsUnavailableMessage
                            )
                        } else {
                            EmptyStateView(
                                icon: "text.bubble",
                                title: "本章还没有讨论",
                                message: "这个书源没有返回段评或本章说。"
                            )
                        }
                    }
                    ForEach(Array(DpCard.normalized(cards).enumerated()), id: \.offset) { _, card in
                        DpCardView(card: card, theme: theme, provider: provider,
                                   palette: resolvedPalette)
                    }
                    if !markers.isEmpty || incomplete {
                        ChapterCommentsSection(
                            discussions: discussions,
                            markers: markers,
                            theme: theme,
                            provider: provider,
                            onOpen: { marker in open(marker) },
                            onOpenAll: onShowAll,
                            chapterIndex: index,
                            palette: resolvedPalette,
                            incomplete: incomplete,
                            css: css, cssDark: cssDark,
                            cssPageMode: cssPageMode,
                            discussionsComplete: discussionsComplete,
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
            .readerPanelDetents(id: "dpPanel")
            .readerSheet(palette: resolvedPalette)
            .swipeLeftCloseComments { panelMarker = nil }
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

    /// 热评完整性按段定义（1.9.180）：只有真有评论的段才算覆盖，
    /// 空 comments 的条目是未结算占位，永不算齐、永不进完整缓存。
    static func hotCoveredParagraphs(_ discussions: [ParagraphDiscussion]) -> Set<Int> {
        Set(discussions.filter { !$0.comments.isEmpty }.map { $0.marker.paragraph })
    }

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
                url: discussion.marker.url,
                hot: discussion.marker.hot,
                key: discussion.marker.key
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
            scrimOpacity: 0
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
            scrimOpacity: 0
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
    var template: HotCardTemplate = HotCardTemplateStore.current()
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false
    var cssPageMode: String? = nil

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(text: comment.displayText, count: comment.agree,
                         dark: cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height),
                         pageMode: cssPageMode
                            ?? UserDefaults.standard.string(
                                forKey: "reader.turnMode") ?? "curl",
                         extra: ["user": comment.user,
                                 "likes": String(comment.agree),
                                 "author": comment.isAuthor ? "1" : "0"],
                         region: "hot")
    }
    private func hotValues(_ part: String?,
                           base: Double) -> ReaderCSSRegionValues {
        ReaderCSSRegionValues(
            style: css.hot.resolve(part: part, context: cssContext,
                                   baseFontSize: base),
            baseFontSize: base)
    }
    private var cssOverall: ReaderCSSStyle {
        css.hot.resolve(part: nil, context: cssContext, baseFontSize: 16)
    }
    private func cssPart(_ part: String) -> ReaderCSSStyle {
        css.hot.resolve(part: part, context: cssContext, baseFontSize: 16)
    }
    let provider: (any ReaderDataProvider)?
    let onTap: () -> Void

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .center, spacing: 8) {
                if template.showAvatar {
                    CommentAvatarView(comment: comment, theme: theme, provider: provider,
                                      size: 24, palette: resolvedPalette)
                }
                if (template.showLabel || cssPart("label").contentText != nil),
                   !(cssPart("label").contentText ?? template.label).isEmpty,
                   !cssPart("label").isHidden {
                    let labelValues = hotValues("label", base: 10)
                    Text(cssPart("label").contentText ?? template.label)
                        .font(labelValues.font
                              ?? .system(size: 10, weight: .semibold))
                        .foregroundStyle(labelValues.foreground
                                         ?? resolvedPalette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            labelValues.backgroundColor
                                ?? resolvedPalette.accent.opacity(0.16),
                            in: RoundedRectangle(
                                cornerRadius: labelValues.hasShape
                                    ? labelValues.cornerRadius : 999,
                                style: .continuous))
                }
                if (template.showUser || !cssPart("user").isEmpty), !comment.user.isEmpty,
                   !cssPart("user").isHidden {
                    Text(comment.user)
                        .font(hotValues("user", base: 11).font
                              ?? .caption2.weight(.semibold))
                        .foregroundStyle(hotValues("user", base: 11).foreground
                                         ?? resolvedPalette.secondaryText)
                        .lineLimit(1)
                }
                Text(comment.displayText)
                    .font(hotValues("text", base: 16).font ?? .callout)
                    .foregroundStyle(
                        hotValues("text", base: 16).foreground
                        ?? cssOverall.swiftUIColor("color")
                        ?? template.textColor(palette: resolvedPalette))
                    .lineLimit(hotValues("text", base: 16).lineLimit
                               ?? cssOverall.number("line-clamp").map { Int($0) }
                               ?? 1)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, template.paddingH)
            .padding(.vertical, template.paddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panghuGlass(cornerRadius: template.cornerRadius,
                         tint: template.backgroundHex.isEmpty
                            ? (tint ?? resolvedPalette.glassTint)
                            : template.backgroundColor(palette: resolvedPalette))
            .overlay(
                RoundedRectangle(cornerRadius: template.cornerRadius, style: .continuous)
                    .strokeBorder(template.borderColor(palette: resolvedPalette),
                                  lineWidth: template.borderWidth)
            )
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("热评：\(comment.displayText)")
    }
}

/// 卡图后台渲染（目标2，孤岛口径）：热评卡/本章说 Top-3/段后图卡
/// 不再在主线程逐张 ImageRenderer 渲 SwiftUI 视图，改用
/// UIGraphicsImageRenderer + CoreGraphics 在后台队列绘制等效卡图，
/// 主线程只贴现成 UIImage。
/// - 规格快照（Spec）在主线程由工厂方法组装：颜色/字体/图标/
///   头像/模板尺寸/CSS 解析结果全部定格成值类型，绘制阶段
///   不碰 SwiftUI、不碰 UIScreen、不读任何全局状态，
///   因此可安全在后台并发执行（Spec 标 @unchecked Sendable，
///   内部 UIImage/UIColor/UIFont 均为不可变对象）。
/// - 视觉口径与旧 SwiftUI 版（GodCommentArtCard /
///   Top3CommentsArtCard / InlineDpCardStack，已删死代码）
///   逐项对齐，对照表如下（左=旧 SwiftUI，右=本渲染器）：
///   背景：artv12 起等效玻璃模拟（见 drawBackground）：
///     半透明霜面透真实背景纹理+glassTint 罩色+顶部镜面
///     高光+底部内阴影+内高光描边+模板边框；真玻璃的
///     backdrop 折射/实时模糊在位图附件层做不到，不冒充；
///   热评卡：HStack spacing8 居中，头像24圆，标签10粗
///     pad7/2 accent0.16胶囊，用户名caption2粗单行截断，
///     正文callout16单行尾截断，pad=template H/V，
///     高=max(24,callout行高21)+2*padV = 同参数绘制；
///   本章说：VStack spacing12，标题行spacing6，
///     标题/总数14粗、部分未加载caption2、查看全部
///     caption2+chevron9粗 spacing2（右侧、左部截断），
///     行spacing12，头像28圆+8，用户名caption2粗
///     （无行限、换行计高）+作者胶囊9粗pad5/1 spacing5，
///     正文footnote13 行限CSS line-clamp或4 尾截断，
///     点赞图标9+数字10 spacing3，pad=(H+2)/(V+8)；
///     空态加载=三点8直径spacing8+8+caption文案，
///     真空/部分=caption文案+6+caption粗「重试」；
///   图卡：VStack spacing10，单卡VStack spacing6，
///     图宽=卡宽-16 等比、圆角10 continuous，说明
///     caption2 行限2 尾截断，单卡pad8；
///   字号按 ImageRenderer 默认环境（Dynamic Type Large）
///   定格 callout16/footnote13/caption12/caption2 11，
///   行高按 HIG leading（21/18/16/13，标题14→17）排，
///   保证卡高与 SwiftUI 版一致、占位同高、换图不改页数。
///   热评卡用户名/正文弹性分配（artv11）：可用宽先扣头像/
///     标签与间距 8；两者理想宽放得下全显，放不下时正文
///     预留 min(正文理想宽, 可用宽 60%)，用户名取其余
///     （正文短则用户名多占、两者都长则用户名占 40%），
///     两边都按实测宽精确尾截断加省略号，不溢出不重叠；
///   三点脉冲（artv11）：加载中 Top-3 后台渲 9 帧整卡
///     动图（周期 1/1.1 秒，相位/透明度/缩放同
///     ThreeDotPulse 公式），CurlPageView 的
///     PulseCardAttachment 按墙钟轮播帧、可见页 10fps
///     轻量重绘，不逐帧重渲整卡；落盘 PNG 只存首帧，
///     读盘命中静态图时 image() 对加载中任务后台重渲
///     动图，不让动画在重启后退化成静态点。
/// - 缓存：内存（CurlLayoutDiskCache 内存层）→ 盘（同 artKey
///   落盘）→ 后台渲。artKey 与 ReaderView 现有口径共用，
///   预渲写进同一份缓存后，现有 renderArtImage 查盘/查内存
///   直接命中、零渲染；整章预渲走 prewarm 并行分批，
///   当前章 high、邻章 normal、其余 low。
enum ReaderCardBitmapRenderer {
    // MARK: 字体/行高常量（与 ArtCard 的 SwiftUI 文本样式对应）

    private static let calloutFont = UIFont.systemFont(ofSize: 16)
    private static let footnoteFont = UIFont.systemFont(ofSize: 13)
    private static let captionFont = UIFont.systemFont(ofSize: 12)
    private static let captionSemiboldFont = UIFont.systemFont(ofSize: 12, weight: .semibold)
    private static let caption2Font = UIFont.systemFont(ofSize: 11)
    private static let caption2SemiboldFont = UIFont.systemFont(ofSize: 11, weight: .semibold)
    private static let labelFont = UIFont.systemFont(ofSize: 10, weight: .semibold)
    private static let badgeFont = UIFont.systemFont(ofSize: 9, weight: .semibold)
    private static let headerFont = UIFont.systemFont(ofSize: 14, weight: .semibold)
    private static let likesFont = UIFont.systemFont(ofSize: 10)

    private static let calloutLeading: CGFloat = 21
    private static let footnoteLeading: CGFloat = 18
    private static let captionLeading: CGFloat = 16
    private static let caption2Leading: CGFloat = 13
    private static let headerHeight: CGFloat = 17

    /// 三张卡共用的外观快照（ArtCardBackground + 模板几何）。
    struct Style: @unchecked Sendable {
        var fill: UIColor
        /// 滚动模式真玻璃的同款 tint（palette.glassTint，背景派生、
        /// 带 alpha）；卷页位图用它罩色模拟玻璃色调，不写死颜色。
        /// 模板自定义背景色时为该色（与滚动版 tint 口径一致）。
        var glassTint: UIColor
        var isDark: Bool
        var accent: UIColor
        var secondaryText: UIColor
        var text: UIColor
        var border: UIColor
        var cornerRadius: CGFloat
        var borderWidth: CGFloat
        var paddingH: CGFloat
        var paddingV: CGFloat
    }

    /// 热评卡规格（GodCommentArtCard 的后台等效版）。
    struct GodSpec: @unchecked Sendable {
        var width: CGFloat
        var height: CGFloat
        var style: Style
        var showAvatar: Bool
        var avatarImage: UIImage?
        var placeholderIcon: UIImage?
        var label: String?
        var user: String?
        var text: String
        var textColor: UIColor
        // hot 区域 CSS 定格（卷页与滚动同口径）
        var labelColor: UIColor? = nil
        var labelBackground: UIColor? = nil
        var labelRadius: CGFloat? = nil
        var labelFont: UIFont? = nil
        var userColor: UIColor? = nil
        var userFont: UIFont? = nil
        var textFont: UIFont? = nil
        var bodyBackground: UIColor? = nil
    }

    /// 本章说 Top-3 规格（Top3CommentsArtCard 的后台等效版）。
    struct Top3Spec: @unchecked Sendable {
        struct Row: @unchecked Sendable {
            var user: String
            var isAuthor: Bool
            var text: String
            var likesText: String
            var avatarImage: UIImage?
            /// 工厂阶段量好的行高/正文高/点赞区宽，绘制只读，
            /// 保证占位高度与成图高度严格一致。
            var textHeight: CGFloat
            var userHeight: CGFloat
            var rowHeight: CGFloat
            var likesWidth: CGFloat
        }

        var width: CGFloat
        var height: CGFloat
        var style: Style
        var headerText: String?
        var headerColor: UIColor
        var countText: String?
        var countColor: UIColor
        var incompleteText: String?
        var moreText: String
        var chevronIcon: UIImage?
        var likesIcon: UIImage?
        var showAvatar: Bool
        var placeholderIcon: UIImage?
        var textColor: UIColor
        var moreColor: UIColor? = nil
        var moreFont: UIFont? = nil
        var headerFont: UIFont? = nil
        var countFont: UIFont? = nil
        var textFont: UIFont? = nil
        var rowUserColor: UIColor? = nil
        var rowUserFont: UIFont? = nil
        var headerHeightValue: CGFloat = 17
        var bodyBackground: UIColor? = nil
        var lineLimit: Int
        /// 0 有行、1 加载中、2 真空态、3 部分失败、4 不支持
        /// （Top3EmptyState 的值类型编码，免隔离问题）。
        var emptyKind: Int
        var rows: [Row]
    }

    /// 段后图卡规格（InlineDpCardStack 的后台等效版）。
    struct InlineSpec: @unchecked Sendable {
        struct Item: @unchecked Sendable {
            var image: UIImage?
            var alt: String
            var imageHeight: CGFloat
            var altHeight: CGFloat
            var itemHeight: CGFloat
        }

        var width: CGFloat
        var height: CGFloat
        var style: Style
        var items: [Item]
    }

    /// 一张待渲卡图；measuredHeight 是占位高度，
    /// 与渲出的图同高，卡图后补不改页数。
    enum Job: @unchecked Sendable {
        case god(GodSpec)
        case top3(Top3Spec)
        case inline(InlineSpec)

        var width: CGFloat {
            switch self {
            case .god(let spec): return spec.width
            case .top3(let spec): return spec.width
            case .inline(let spec): return spec.width
            }
        }

        var measuredHeight: CGFloat {
            switch self {
            case .god(let spec): return spec.height
            case .top3(let spec): return spec.height
            case .inline(let spec): return spec.height
            }
        }
    }

    // MARK: 主线程规格工厂（参数与对应 ArtCard 初始化逐项一致）

    @MainActor
    private static func resolvedPalette(
        theme: ReaderTheme, palette: ReaderPalette?
    ) -> ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text,
            isDark: theme.isDark, scrimOpacity: 0
        )
    }

    @MainActor
    private static func makeStyle(
        fill: Color?, palette: ReaderPalette, template: HotCardTemplate
    ) -> Style {
        let effectiveFill = fill ?? template.backgroundColor(palette: palette)
        return Style(
            fill: UIColor(effectiveFill),
            // 与滚动版 GodCommentCard 的 tint 口径一致：模板没自定义
            // 背景色用 palette.glassTint（当前阅读背景派生），自定义了
            // 用模板色本身（降 alpha 罩色，见 drawBackground）。
            glassTint: template.backgroundHex.isEmpty
                ? UIColor(palette.glassTint)
                : UIColor(effectiveFill).withAlphaComponent(
                    palette.isDark ? 0.50 : 0.35),
            isDark: palette.isDark,
            accent: UIColor(palette.accent),
            secondaryText: UIColor(palette.secondaryText),
            text: UIColor(palette.text),
            border: UIColor(template.borderColor(palette: palette)),
            cornerRadius: CGFloat(template.cornerRadius),
            borderWidth: CGFloat(template.borderWidth),
            paddingH: CGFloat(template.paddingH),
            paddingV: CGFloat(template.paddingV)
        )
    }

    /// SF Symbol 在主线程定格成带色位图，后台只贴图，
    /// 不在后台碰符号字体/动态颜色解析。
    @MainActor
    private static func symbol(
        _ name: String, pointSize: CGFloat,
        weight: UIImage.SymbolWeight, color: UIColor
    ) -> UIImage? {
        let configuration = UIImage.SymbolConfiguration(
            pointSize: pointSize, weight: weight
        )
        return UIImage(systemName: name, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
    }

    /// CSS Values → UIFont（字号/字重；字体族只认系统/serif/
    /// mono/rounded/已装字体名，与 SwiftUI 版同口径）。
    @MainActor
    private static func uiFont(
        _ values: ReaderCSSRegionValues, fallback: UIFont
    ) -> UIFont {
        guard values.font != nil else { return fallback }
        let size = values.fontSize ?? fallback.pointSize
        let weight: UIFont.Weight = {
            switch ReaderCSSRegionValues.fontWeight(values.raw("font-weight")) {
            case .thin: return .thin
            case .ultraLight: return .ultraLight
            case .light: return .light
            case .medium: return .medium
            case .semibold: return .semibold
            case .bold: return .bold
            case .heavy: return .heavy
            case .black: return .black
            default: return .regular
            }
        }()
        let family = values.raw("font-family")?
            .split(separator: ",").first
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")) }
        switch (family ?? "").lowercased() {
        case "", "sans-serif", "system", "-apple-system":
            return .systemFont(ofSize: size, weight: weight)
        case "serif", "songti", "songti sc":
            let descriptor = UIFont.systemFont(ofSize: size, weight: weight)
                .fontDescriptor.withDesign(.serif)
            return descriptor.map { UIFont(descriptor: $0, size: size) }
                ?? .systemFont(ofSize: size, weight: weight)
        case "monospace", "mono":
            return .monospacedSystemFont(ofSize: size, weight: weight)
        case "rounded":
            let descriptor = UIFont.systemFont(ofSize: size, weight: weight)
                .fontDescriptor.withDesign(.rounded)
            return descriptor.map { UIFont(descriptor: $0, size: size) }
                ?? .systemFont(ofSize: size, weight: weight)
        default:
            return family.flatMap { UIFont(name: $0, size: size) }
                ?? .systemFont(ofSize: size, weight: weight)
        }
    }

    @MainActor
    static func godSpec(
        comment: DpComment, theme: ReaderTheme, width: CGFloat,
        fill: Color? = nil, palette: ReaderPalette? = nil,
        avatarImage: UIImage? = nil,
        template: HotCardTemplate = HotCardTemplateStore.current(),
        css: ReaderCSSResolved = .empty, cssDark: Bool = false,
        cssPageMode: String? = nil
    ) -> GodSpec {
        let resolved = resolvedPalette(theme: theme, palette: palette)
        var style = makeStyle(fill: fill, palette: resolved, template: template)
        // hot 区域 CSS 与滚动版同口径定格：label/user/text/body。
        let context = ReaderCSSContext(
            text: comment.displayText, count: comment.agree, dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            pageMode: cssPageMode ?? "curl",
            extra: ["user": comment.user,
                    "likes": String(comment.agree),
                    "author": comment.isAuthor ? "1" : "0"],
            region: "hot")
        func values(_ part: String?, base: Double) -> ReaderCSSRegionValues {
            ReaderCSSRegionValues(
                style: css.hot.resolve(part: part, context: context,
                                       baseFontSize: base),
                baseFontSize: base)
        }
        let labelValues = values("label", base: 10)
        let userValues = values("user", base: 11)
        let textValues = values("text", base: 16)
        let bodyValues = values("body", base: 16)
        let overallValues = values(nil, base: 16)
        if let radius = bodyValues.hasShape ? bodyValues.cornerRadius
            : (overallValues.hasShape ? overallValues.cornerRadius : nil) {
            style.cornerRadius = radius
        }
        let textFont = uiFont(textValues, fallback: calloutFont)
        let contentHeight: CGFloat = max(
            template.showAvatar ? 24 : 0,
            max(calloutLeading, textFont.lineHeight))
        return GodSpec(
            width: width,
            height: contentHeight + style.paddingV * 2,
            style: style,
            showAvatar: template.showAvatar,
            avatarImage: avatarImage,
            placeholderIcon: template.showAvatar && avatarImage == nil
                ? symbol(
                    "person.crop.circle.fill", pointSize: 24,
                    weight: .regular,
                    color: style.text.withAlphaComponent(0.3))
                : nil,
            label: (template.showLabel || labelValues.raw("content") != nil)
                && !(labelValues.style.contentText ?? template.label).isEmpty
                && !labelValues.isHidden
                ? (labelValues.style.contentText ?? template.label) : nil,
            user: (template.showUser || !userValues.isEmpty)
                && !comment.user.isEmpty && !userValues.isHidden
                ? comment.user : nil,
            text: comment.displayText,
            textColor: textValues.foreground.map { UIColor($0) }
                ?? overallValues.foreground.map { UIColor($0) }
                ?? UIColor(template.textColor(palette: resolved)),
            labelColor: labelValues.foreground.map { UIColor($0) },
            labelBackground: labelValues.backgroundColor.map { UIColor($0) },
            labelRadius: labelValues.hasShape ? labelValues.cornerRadius : nil,
            labelFont: uiFont(labelValues, fallback: labelFont),
            userColor: userValues.foreground.map { UIColor($0) },
            userFont: uiFont(userValues, fallback: caption2SemiboldFont),
            textFont: textFont,
            bodyBackground: (bodyValues.backgroundColor
                ?? overallValues.backgroundColor).map { UIColor($0) }
        )
    }

    @MainActor
    static func top3Spec(
        total: Int,
        rows: [(comment: DpComment, avatarImage: UIImage?)],
        emptyState: Top3EmptyState = .loading,
        theme: ReaderTheme, width: CGFloat,
        fill: Color? = nil, palette: ReaderPalette? = nil,
        incomplete: Bool = false,
        template: HotCardTemplate = HotCardTemplateStore.current(),
        css: ReaderCSSResolved = .empty, cssDark: Bool = false,
        cssPageMode: String? = nil
    ) -> Top3Spec {
        let resolved = resolvedPalette(theme: theme, palette: palette)
        let baseStyle = makeStyle(fill: fill, palette: resolved, template: template)
        // CSS 解析与 Top3CommentsArtCard 同口径，主线程定格结果，
        // 后台绘制不再求值 CSS。
        let context = ReaderCSSContext(
            count: total, dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            pageMode: cssPageMode ?? "curl", region: "chapter")
        let overall = css.chapter.resolve(part: nil, context: context, baseFontSize: 16)
        func part(_ name: String) -> ReaderCSSStyle {
            css.chapter.resolve(part: name, context: context, baseFontSize: 16)
        }
        func values(_ name: String, base: Double) -> ReaderCSSRegionValues {
            ReaderCSSRegionValues(
                style: css.chapter.resolve(part: name, context: context,
                                           baseFontSize: base),
                baseFontSize: base)
        }
        let headerFontValue = uiFont(values("header", base: 14), fallback: headerFont)
        let countFontValue = uiFont(values("count", base: 14), fallback: headerFont)
        let moreFontValue = uiFont(values("more", base: 11), fallback: caption2Font)
        let textFontValue = uiFont(values("text", base: 13), fallback: footnoteFont)
        let rowUserFontValue = uiFont(values("user", base: 11), fallback: caption2SemiboldFont)
        let headerHeightValue = max(headerHeight,
                                    headerFontValue.lineHeight,
                                    countFontValue.lineHeight,
                                    moreFontValue.lineHeight)
        var style = baseStyle
        let bodyValues = values("body", base: 16)
        let overallValues = ReaderCSSRegionValues(style: overall, baseFontSize: 16)
        if let radius = bodyValues.hasShape ? bodyValues.cornerRadius
            : (overallValues.hasShape ? overallValues.cornerRadius : nil) {
            style.cornerRadius = radius
        }
        let lineLimit = max(
            1,
            part("text").number("line-clamp").map { Int($0) }
                ?? overall.number("line-clamp").map { Int($0) } ?? 4)
        let textColor = UIColor(
            part("text").swiftUIColor("color")
                ?? overall.swiftUIColor("color")
                ?? resolved.text.opacity(0.9))
        let likesIcon = symbol(
            "hand.thumbsup", pointSize: 9, weight: .regular,
            color: style.secondaryText)
        let padH = style.paddingH + 2
        let padV = style.paddingV + 8

        var specRows: [Top3Spec.Row] = []
        for row in rows {
            let likesText = SharedNumberFormatters.likes(row.comment.agree)
            let likesWidth = (likesIcon?.size.width ?? 11) + 3
                + singleLineWidth(likesText, font: likesFont)
            // 列宽钳到真实可用宽（极窄时不侵入点赞区）；
            // 正常卡宽下与旧公式一致。
            let columnWidth = max(
                0,
                width - padH * 2
                    - (template.showAvatar ? 36 : 0)
                    - likesWidth - 8)
            let textHeight = measuredTextHeight(
                row.comment.displayText, font: textFontValue,
                leading: max(footnoteLeading, textFontValue.lineHeight),
                width: max(1, columnWidth),
                maxLines: lineLimit)
            // 用户名旧 SwiftUI 版无 lineLimit：长名换行计高，
            // 不单行截断（作者胶囊占宽先扣）。
            let badgeWidth = row.comment.isAuthor
                ? singleLineWidth("作者", font: badgeFont) + 10 + 5 : 0
            let userHeight = measuredTextHeight(
                row.comment.user, font: rowUserFontValue,
                leading: max(caption2Leading, rowUserFontValue.lineHeight),
                width: max(1, columnWidth - badgeWidth),
                maxLines: 10)
            let columnHeight = max(caption2Leading, userHeight)
                + 3 + textHeight
            specRows.append(Top3Spec.Row(
                user: row.comment.user,
                isAuthor: row.comment.isAuthor,
                text: row.comment.displayText,
                likesText: likesText,
                avatarImage: row.avatarImage,
                textHeight: textHeight,
                userHeight: max(caption2Leading, userHeight),
                rowHeight: max(template.showAvatar ? 28 : 0, columnHeight),
                likesWidth: likesWidth))
        }

        let emptyKind: Int
        let bodyHeight: CGFloat
        if specRows.isEmpty {
            switch emptyState {
            case .loading:
                emptyKind = 1
                bodyHeight = captionLeading
            case .empty:
                emptyKind = 2
                bodyHeight = captionLeading * 2 + 6
            case .partial:
                emptyKind = 3
                bodyHeight = captionLeading * 2 + 6
            case .unsupported:
                emptyKind = 4
                bodyHeight = captionLeading * 2 + 6
            }
        } else {
            emptyKind = 0
            bodyHeight = specRows.reduce(0) { $0 + $1.rowHeight }
                + CGFloat(specRows.count - 1) * 12
        }

        return Top3Spec(
            width: width,
            height: padV * 2 + headerHeightValue + 12 + bodyHeight,
            style: style,
            headerText: part("header").isHidden
                ? nil : (part("header").contentText ?? "本章说"),
            headerColor: UIColor(
                part("header").swiftUIColor("color") ?? resolved.accent),
            countText: part("count").isHidden ? nil : "\(total)",
            countColor: UIColor(
                part("count").swiftUIColor("color") ?? resolved.secondaryText),
            incompleteText: incomplete && !specRows.isEmpty
                ? "部分段未加载" : nil,
            moreText: part("more").isHidden ? ""
                : (part("more").contentText ?? "查看全部"),
            chevronIcon: symbol(
                "chevron.right", pointSize: 9, weight: .semibold,
                color: style.secondaryText),
            likesIcon: likesIcon,
            showAvatar: template.showAvatar,
            placeholderIcon: template.showAvatar
                ? symbol(
                    "person.crop.circle.fill", pointSize: 28,
                    weight: .regular,
                    color: style.text.withAlphaComponent(0.3))
                : nil,
            textColor: textColor,
            moreColor: values("more", base: 11).foreground.map { UIColor($0) },
            moreFont: moreFontValue,
            headerFont: headerFontValue,
            countFont: countFontValue,
            textFont: textFontValue,
            rowUserColor: values("user", base: 11).foreground.map { UIColor($0) },
            rowUserFont: rowUserFontValue,
            headerHeightValue: headerHeightValue,
            bodyBackground: (bodyValues.backgroundColor
                ?? overallValues.backgroundColor).map { UIColor($0) },
            lineLimit: lineLimit,
            emptyKind: emptyKind,
            rows: specRows)
    }

    @MainActor
    static func inlineSpec(
        cards: [DpCard], images: [String: UIImage],
        theme: ReaderTheme, width: CGFloat,
        fill: Color? = nil, palette: ReaderPalette? = nil,
        template: HotCardTemplate = HotCardTemplateStore.current()
    ) -> InlineSpec {
        let resolved = resolvedPalette(theme: theme, palette: palette)
        let style = makeStyle(fill: fill, palette: resolved, template: template)
        let innerWidth = max(1, width - 16)
        var items: [InlineSpec.Item] = []
        for card in DpCard.normalized(cards) {
            let image = images[card.src]
            let imageHeight: CGFloat
            if let image, image.size.width > 0 {
                imageHeight = innerWidth * image.size.height / image.size.width
            } else {
                imageHeight = 0
            }
            let altHeight = card.alt.isEmpty ? 0 : measuredTextHeight(
                card.alt, font: caption2Font, leading: caption2Leading,
                width: innerWidth, maxLines: 2)
            let spacing: CGFloat = imageHeight > 0 && altHeight > 0 ? 6 : 0
            items.append(InlineSpec.Item(
                image: image, alt: card.alt,
                imageHeight: imageHeight, altHeight: altHeight,
                itemHeight: 16 + imageHeight + spacing + altHeight))
        }
        let height = items.reduce(0) { $0 + $1.itemHeight }
            + CGFloat(max(0, items.count - 1)) * 10
        return InlineSpec(width: width, height: height, style: style, items: items)
    }

    // MARK: 缓存 / 后台渲染入口

    /// 主线程 peek：只查内存层，命中直接贴图，零解码零渲染。
    static func memoryCachedImage(key: String, scale: CGFloat) -> UIImage? {
        CurlLayoutDiskCache.memoryCardImage(forKey: key, scale: scale)
    }

    /// 该任务是否带三点脉冲（仅 Top-3 加载中空态）。
    private static func needsPulse(_ job: Job) -> Bool {
        if case .top3(let spec) = job { return spec.emptyKind == 1 }
        return false
    }

    /// 取一张卡图：内存命中立即返回；否则进后台队列
    /// （先查盘、再 CoreGraphics 绘制、写回内存+盘），
    /// 主线程只等现成图。key 必须传 ReaderView 现有 artKey，
    /// 与旧 ImageRenderer 路径共用同一份缓存。
    static func image(
        key: String, job: Job, scale: CGFloat,
        priority: Operation.QueuePriority = .normal
    ) async -> UIImage? {
        // 脉冲卡只认动图缓存：落盘 PNG 只有首帧，静态图命中
        // 时落到后台重渲 9 帧动图，动画不因重启退化。
        if let cached = memoryCachedImage(key: key, scale: scale),
           !needsPulse(job) || (cached.images?.count ?? 0) > 1 {
            return cached
        }
        return await ReaderCardRenderQueue.shared.run(
            key: key, priority: priority
        ) {
            if !needsPulse(job),
               let disk = CurlLayoutDiskCache.cardImage(
                forKey: key, scale: scale
               ) {
                return disk
            }
            guard let rendered = render(job, scale: scale) else {
                return nil
            }
            CurlLayoutDiskCache.saveCardImage(rendered, forKey: key)
            return rendered
        }
    }

    /// 整章/邻章预渲：全部卡并行提交、队列内最多 3 路绘制，
    /// 同 key 去重、缓存命中零渲。调用方按当前章 high、
    /// 邻章 normal、其余缓存章 low 分批调用即可；
    /// 本方法立即返回，不阻塞主线程。
    static func prewarm(
        _ jobs: [(key: String, job: Job)], scale: CGFloat,
        priority: Operation.QueuePriority = .normal
    ) {
        guard !jobs.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { group in
                for item in jobs {
                    group.addTask {
                        _ = await image(
                            key: item.key, job: item.job,
                            scale: scale, priority: priority)
                    }
                }
            }
        }
    }

    /// 同步绘制一张卡（纯 CoreGraphics，无主线程隔离）。
    /// 只应在后台队列调用；整章逐张在主线程调用等于旧路径，
    /// 不要那样用——走 image/prewarm。
    static func render(_ job: Job, scale: CGFloat) -> UIImage? {
        guard job.width > 0, job.measuredHeight > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale > 0 ? scale : 1
        format.opaque = false
        let size = CGSize(width: job.width, height: job.measuredHeight)
        // 加载中 Top-3：后台一次渲 9 帧整卡动图（仅三点
        // 相位不同），周期与 ThreeDotPulse 一致（1/1.1 秒）；
        // 附件层按墙钟轮播，主线程不逐帧重渲。
        if case .top3(let spec) = job, spec.emptyKind == 1 {
            let frames = (0..<9).map { frame in
                UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    drawTop3(spec, pulseCycle: Double(frame) / 9)
                }
            }
            return UIImage.animatedImage(
                with: frames, duration: 1.0 / 1.1) ?? frames.first
        }
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            switch job {
            case .god(let spec): drawGod(spec)
            case .top3(let spec): drawTop3(spec)
            case .inline(let spec): drawInline(spec)
            }
        }
    }

    // MARK: 绘制（后台执行，只读规格快照）

    /// SwiftUI RoundedRectangle(.continuous) 的精确路径，
    /// 不用普通圆弧近似（圆角曲率与旧版一致）。
    private static func continuousPath(
        rect: CGRect, cornerRadius: CGFloat
    ) -> UIBezierPath {
        UIBezierPath(cgPath: RoundedRectangle(
            cornerRadius: cornerRadius, style: .continuous
        ).path(in: rect).cgPath)
    }

    /// 卷页卡片的等效玻璃模拟（不是真玻璃，明说）：卡片是
    /// TextKit 附件位图、卷页时整页作纹理变形，位图里没有
    /// compositor backdrop 可采样，glassEffect 的折射/实时
    /// 模糊在这一层做不到。等效做法四件套，tint 全部来自
    /// 当前阅读背景派生的 palette，不写死颜色：
    /// 1. 霜面半透明：fill 降 alpha，页绘制先铺背景图再画
    ///    附件，真实背景纹理透过卡面（滚动真玻璃同理透底）；
    /// 2. glassTint 罩色：与滚动版 panghuGlass 同一份 tint；
    /// 3. 顶部镜面高光 + 底部内阴影：模拟玻璃受光面与厚度；
    /// 4. 内侧高光描边：模拟液态玻璃的镜面边缘。
    /// alpha 取值保可读优先：纹理透出约两成，正文对比度
    /// 不靠背景图运气（自定义照片底也有 scrim 兜底）。
    private static func drawBackground(rect: CGRect, style: Style) {
        let path = continuousPath(
            rect: rect, cornerRadius: style.cornerRadius)
        style.fill.withAlphaComponent(style.isDark ? 0.85 : 0.82)
            .setFill()
        path.fill()
        if let context = UIGraphicsGetCurrentContext() {
            context.saveGState()
            path.addClip()
            // glassTint 罩色（tint 自带 alpha，再减半避免与
            // 半透明霜面叠加后把纹理压没）。
            let tintAlpha = style.glassTint.cgColor.alpha
            style.glassTint.withAlphaComponent(tintAlpha * 0.5).setFill()
            context.fill(rect)
            let space = CGColorSpaceCreateDeviceRGB()
            // 顶部镜面高光：上缘最亮，向下 45% 处消失。
            let highlight = [
                UIColor.white.withAlphaComponent(
                    style.isDark ? 0.14 : 0.22).cgColor,
                UIColor.white.withAlphaComponent(0).cgColor,
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: space, colors: highlight, locations: [0, 1]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: rect.midX, y: rect.minY),
                    end: CGPoint(x: rect.midX,
                                 y: rect.minY + rect.height * 0.45),
                    options: [])
            }
            // 底部内阴影：下缘压暗，模拟玻璃厚度与投影感。
            let shade = [
                UIColor.black.withAlphaComponent(0).cgColor,
                UIColor.black.withAlphaComponent(
                    style.isDark ? 0.18 : 0.06).cgColor,
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: space, colors: shade, locations: [0, 1]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: rect.midX,
                                   y: rect.maxY - rect.height * 0.35),
                    end: CGPoint(x: rect.midX, y: rect.maxY),
                    options: [])
            }
            context.restoreGState()
        }
        // 内侧高光描边（镜面边缘）：贴着外边框内侧一圈，
        // 与模板边框并存，不改几何、不占内容区。
        let rimInset: CGFloat = 1
        if rect.width > rimInset * 2, rect.height > rimInset * 2 {
            let rimPath = continuousPath(
                rect: rect.insetBy(dx: rimInset, dy: rimInset),
                cornerRadius: max(0, style.cornerRadius - rimInset))
            UIColor.white.withAlphaComponent(style.isDark ? 0.18 : 0.35)
                .setStroke()
            rimPath.lineWidth = 1
            rimPath.stroke()
        }
        if style.borderWidth > 0 {
            let inset = style.borderWidth / 2
            let borderPath = continuousPath(
                rect: rect.insetBy(dx: inset, dy: inset),
                cornerRadius: max(0, style.cornerRadius - inset))
            style.border.setStroke()
            borderPath.lineWidth = style.borderWidth
            borderPath.stroke()
        }
    }

    private static func drawGod(_ spec: GodSpec) {
        let style = spec.style
        if let bodyBackground = spec.bodyBackground {
            bodyBackground.setFill()
            continuousPath(rect: CGRect(x: 0, y: 0, width: spec.width,
                                        height: spec.height),
                           cornerRadius: style.cornerRadius).fill()
        }
        drawBackground(
            rect: CGRect(x: 0, y: 0, width: spec.width, height: spec.height),
            style: style)
        var x = style.paddingH
        let rightEdge = spec.width - style.paddingH
        if spec.showAvatar {
            drawAvatar(
                image: spec.avatarImage, placeholder: spec.placeholderIcon,
                rect: CGRect(
                    x: x, y: (spec.height - 24) / 2, width: 24, height: 24))
            x += 24 + 8
        }
        if let label = spec.label {
            let effectiveLabelFont = spec.labelFont ?? labelFont
            let labelWidth = min(
                singleLineWidth(label, font: effectiveLabelFont) + 14,
                max(0, rightEdge - x))
            let labelHeight = effectiveLabelFont.lineHeight + 4
            if labelWidth > 0 {
                drawCapsule(
                    text: label, font: effectiveLabelFont,
                    textColor: spec.labelColor ?? style.accent,
                    background: spec.labelBackground
                        ?? style.accent.withAlphaComponent(0.16),
                    rect: CGRect(
                        x: x, y: (spec.height - labelHeight) / 2,
                        width: labelWidth, height: labelHeight),
                    textInset: 7,
                    cornerRadius: spec.labelRadius)
                x += labelWidth + 8
            }
        }
        if let user = spec.user {
            // 弹性分配：可用宽扣掉用户名与正文间距 8；正文
            // 预留 min(正文理想宽, 可用宽 60%)，用户名占其余。
            // 正文短→用户名多占甚至全显；两者都长→用户名
            // 40%、正文 60%；用户名短→全显、正文占剩余。
            // 两边实测宽精确截断加省略号，不溢出不重叠。
            let available = max(0, rightEdge - x - 8)
            let effectiveUserFont = spec.userFont ?? caption2SemiboldFont
            let effectiveTextFont = spec.textFont ?? calloutFont
            let userIdeal = singleLineWidth(
                user, font: effectiveUserFont)
            let bodyIdeal = singleLineWidth(spec.text, font: effectiveTextFont)
            let bodyReserve = min(bodyIdeal, available * 0.6)
            let userWidth = min(userIdeal, max(0, available - bodyReserve))
            if userWidth > 0 {
                drawSingleLine(
                    user, font: effectiveUserFont,
                    color: spec.userColor ?? style.secondaryText,
                    rect: CGRect(
                        x: x,
                        y: (spec.height - effectiveUserFont.lineHeight) / 2,
                        width: userWidth,
                        height: effectiveUserFont.lineHeight))
                x += userWidth + 8
            }
        }
        if rightEdge > x {
            let effectiveTextFont = spec.textFont ?? calloutFont
            drawSingleLine(
                spec.text, font: effectiveTextFont, color: spec.textColor,
                rect: CGRect(
                    x: x, y: (spec.height - effectiveTextFont.lineHeight) / 2,
                    width: rightEdge - x, height: effectiveTextFont.lineHeight))
        }
    }

    private static func drawTop3(_ spec: Top3Spec, pulseCycle: Double = 0) {
        let style = spec.style
        if let bodyBackground = spec.bodyBackground {
            bodyBackground.setFill()
            continuousPath(rect: CGRect(x: 0, y: 0, width: spec.width,
                                        height: spec.height),
                           cornerRadius: style.cornerRadius).fill()
        }
        drawBackground(
            rect: CGRect(x: 0, y: 0, width: spec.width, height: spec.height),
            style: style)
        let padH = style.paddingH + 2
        let padV = style.paddingV + 8
        let rightEdge = spec.width - padH

        // 标题行：本章说 + 总数 + 部分未加载，右侧查看全部。
        // 旧版 Spacer 弹性压缩左部：左部总宽不得侵入右侧
        // 「查看全部」区，超出逐项尾截断，不重叠绘制。
        let chevronWidth0 = spec.chevronIcon?.size.width ?? 6
        // 查看全部区钳到卡内：极窄时先截断它，左部再让位，
        // 两边都不溢出、不重叠。
        let moreWidth0 = min(
            singleLineWidth(spec.moreText, font: spec.moreFont ?? caption2Font),
            max(0, rightEdge - padH - chevronWidth0 - 2))
        let leftLimit = rightEdge - chevronWidth0 - 2 - moreWidth0 - 6
        var x = padH
        let effectiveHeaderFont = spec.headerFont ?? headerFont
        let effectiveCountFont = spec.countFont ?? headerFont
        let effectiveMoreFont = spec.moreFont ?? caption2Font
        let headerY = padV + (spec.headerHeightValue - effectiveHeaderFont.lineHeight) / 2
        if let headerText = spec.headerText {
            let width = min(
                singleLineWidth(headerText, font: effectiveHeaderFont),
                max(0, leftLimit - x))
            drawSingleLine(
                headerText, font: effectiveHeaderFont, color: spec.headerColor,
                rect: CGRect(
                    x: x, y: headerY, width: width,
                    height: effectiveHeaderFont.lineHeight))
            x += width + 6
        }
        if let countText = spec.countText {
            let width = min(
                singleLineWidth(countText, font: effectiveCountFont),
                max(0, leftLimit - x))
            drawSingleLine(
                countText, font: effectiveCountFont, color: spec.countColor,
                rect: CGRect(
                    x: x, y: padV + (spec.headerHeightValue - effectiveCountFont.lineHeight) / 2, width: width,
                    height: effectiveCountFont.lineHeight))
            x += width + 6
        }
        if let incompleteText = spec.incompleteText {
            let width = min(
                singleLineWidth(incompleteText, font: caption2Font),
                max(0, leftLimit - x))
            drawSingleLine(
                incompleteText, font: caption2Font,
                color: style.secondaryText,
                rect: CGRect(
                    x: x,
                    y: padV + (spec.headerHeightValue - caption2Font.lineHeight) / 2,
                    width: width, height: caption2Font.lineHeight))
        }
        let moreWidth = moreWidth0
        let chevronWidth = chevronWidth0
        let moreX = rightEdge - chevronWidth - 2 - moreWidth
        drawSingleLine(
            spec.moreText, font: effectiveMoreFont,
            color: spec.moreColor ?? style.secondaryText,
            rect: CGRect(
                x: moreX,
                y: padV + (spec.headerHeightValue - effectiveMoreFont.lineHeight) / 2,
                width: moreWidth, height: effectiveMoreFont.lineHeight))
        if let chevron = spec.chevronIcon {
            chevron.draw(in: CGRect(
                x: rightEdge - chevronWidth,
                y: padV + (spec.headerHeightValue - chevron.size.height) / 2,
                width: chevronWidth, height: chevron.size.height))
        }

        var y = padV + spec.headerHeightValue + 12
        if spec.emptyKind != 0 {
            drawTop3Empty(
                spec, x: padH, y: y, rightEdge: rightEdge,
                pulseCycle: pulseCycle)
            return
        }
        for row in spec.rows {
            drawTop3Row(spec, row: row, x: padH, y: y, rightEdge: rightEdge)
            y += row.rowHeight + 12
        }
    }

    private static func drawTop3Empty(
        _ spec: Top3Spec, x: CGFloat, y: CGFloat,
        rightEdge: CGFloat, pulseCycle: Double
    ) {
        let style = spec.style
        switch spec.emptyKind {
        case 1:
            // 加载中三点脉冲帧：几何同 ThreeDotPulse（直径 8、
            // 间距 8、总宽 40，文案在 +48），相位公式同源：
            // phase=frac(cycle+i/3)，glow=0.5-0.5cos(2π·phase)，
            // 透明度 0.35+0.65glow、直径 8×(0.8+0.2glow) 居中。
            for index in 0..<3 {
                let phase = (pulseCycle + Double(index) / 3)
                    .truncatingRemainder(dividingBy: 1)
                let glow = 0.5 - 0.5 * cos(phase * 2 * Double.pi)
                let diameter = 8 * (0.8 + 0.2 * glow)
                style.secondaryText
                    .withAlphaComponent(CGFloat(0.35 + 0.65 * glow))
                    .setFill()
                UIBezierPath(ovalIn: CGRect(
                    x: x + CGFloat(index) * 16 + (8 - diameter) / 2,
                    y: y + (captionLeading - diameter) / 2,
                    width: diameter, height: diameter)).fill()
            }
            drawSingleLine(
                "段评加载中…", font: captionFont,
                color: style.secondaryText,
                rect: CGRect(
                    x: x + 48,
                    y: y + (captionLeading - captionFont.lineHeight) / 2,
                    width: max(0, rightEdge - x - 48),
                    height: captionFont.lineHeight))
        default:
            let message = spec.emptyKind == 2
                ? "本章还没有段评"
                : (spec.emptyKind == 4
                    ? "该书源不支持段评/本章说"
                    : "部分段的段评没能加载")
            drawSingleLine(
                message, font: captionFont, color: style.secondaryText,
                rect: CGRect(
                    x: x, y: y + (captionLeading - captionFont.lineHeight) / 2,
                    width: max(0, rightEdge - x),
                    height: captionFont.lineHeight))
            drawSingleLine(
                spec.emptyKind == 4 ? "不支持不冒充" : "重试",
                font: captionSemiboldFont, color: style.accent,
                rect: CGRect(
                    x: x,
                    y: y + captionLeading + 6
                        + (captionLeading - captionSemiboldFont.lineHeight) / 2,
                    width: max(0, rightEdge - x),
                    height: captionSemiboldFont.lineHeight))
        }
    }

    private static func drawTop3Row(
        _ spec: Top3Spec, row: Top3Spec.Row,
        x: CGFloat, y: CGFloat, rightEdge: CGFloat
    ) {
        let style = spec.style
        var columnX = x
        if spec.showAvatar {
            drawAvatar(
                image: row.avatarImage, placeholder: spec.placeholderIcon,
                rect: CGRect(x: x, y: y, width: 28, height: 28))
            columnX += 36
        }
        let columnWidth = max(
            0, rightEdge - columnX - row.likesWidth - 8)
        // 用户名行：用户名 + 作者胶囊。
        var userX = columnX
        let badgeWidth = row.isAuthor
            ? singleLineWidth("作者", font: badgeFont) + 10 : 0
        let userWidth = max(
            0, columnWidth - (row.isAuthor ? badgeWidth + 5 : 0))
        // 用户名无行限换行（与旧 SwiftUI 版一致），
        // 高度已在工厂阶段量入 rowHeight。
        drawMultiline(
            row.user, font: spec.rowUserFont ?? caption2SemiboldFont,
            leading: max(caption2Leading,
                         (spec.rowUserFont ?? caption2SemiboldFont).lineHeight),
            color: spec.rowUserColor ?? style.secondaryText,
            rect: CGRect(
                x: userX, y: y,
                width: userWidth, height: row.userHeight))
        if row.isAuthor {
            let badgeHeight = badgeFont.lineHeight + 2
            // 内层 HStack 默认居中对齐：用户名换行时胶囊对
            // 用户名整块垂直居中（单行时与首行居中一致）。
            drawCapsule(
                text: "作者", font: badgeFont, textColor: style.accent,
                background: style.accent.withAlphaComponent(0.16),
                rect: CGRect(
                    x: columnX + min(
                        singleLineWidth(
                            row.user,
                            font: spec.rowUserFont ?? caption2SemiboldFont),
                        userWidth) + 5,
                    y: y + (row.userHeight - badgeHeight) / 2,
                    width: badgeWidth, height: badgeHeight),
                textInset: 5)
        }
        // 正文：最多 lineLimit 行，末行省略号截断。
        drawMultiline(
            row.text, font: spec.textFont ?? footnoteFont,
            leading: max(footnoteLeading,
                         (spec.textFont ?? footnoteFont).lineHeight),
            color: spec.textColor,
            rect: CGRect(
                x: columnX, y: y + row.userHeight + 3,
                width: columnWidth, height: row.textHeight))
        // 点赞区：图标 + 数字，右对齐顶对齐。
        let likesX = rightEdge - row.likesWidth
        if let icon = spec.likesIcon {
            icon.draw(in: CGRect(
                x: likesX, y: y + (caption2Leading - icon.size.height) / 2,
                width: icon.size.width, height: icon.size.height))
        }
        drawSingleLine(
            row.likesText, font: likesFont, color: style.secondaryText,
            rect: CGRect(
                x: likesX + (spec.likesIcon?.size.width ?? 11) + 3,
                y: y + (caption2Leading - likesFont.lineHeight) / 2,
                width: singleLineWidth(row.likesText, font: likesFont),
                height: likesFont.lineHeight))
    }

    private static func drawInline(_ spec: InlineSpec) {
        var y: CGFloat = 0
        for item in spec.items {
            drawBackground(
                rect: CGRect(
                    x: 0, y: y, width: spec.width, height: item.itemHeight),
                style: spec.style)
            var itemY = y + 8
            if let image = item.image, item.imageHeight > 0 {
                let imageRect = CGRect(
                    x: 8, y: itemY, width: spec.width - 16,
                    height: item.imageHeight)
                if let context = UIGraphicsGetCurrentContext() {
                    context.saveGState()
                    continuousPath(
                        rect: imageRect, cornerRadius: 10).addClip()
                    image.draw(in: imageRect)
                    context.restoreGState()
                } else {
                    image.draw(in: imageRect)
                }
                itemY += item.imageHeight
            }
            if item.altHeight > 0 {
                if item.imageHeight > 0 { itemY += 6 }
                drawMultiline(
                    item.alt, font: caption2Font, leading: caption2Leading,
                    color: spec.style.secondaryText,
                    rect: CGRect(
                        x: 8, y: itemY, width: spec.width - 16,
                        height: item.altHeight))
            }
            y += item.itemHeight + 10
        }
    }

    // MARK: 绘制小件

    /// 圆形头像：有图 aspect-fill 裁圆，无图贴占位图标。
    private static func drawAvatar(
        image: UIImage?, placeholder: UIImage?, rect: CGRect
    ) {
        if let image, image.size.width > 0, image.size.height > 0 {
            if let context = UIGraphicsGetCurrentContext() {
                context.saveGState()
                UIBezierPath(ovalIn: rect).addClip()
                let scale = max(
                    rect.width / image.size.width,
                    rect.height / image.size.height)
                let width = image.size.width * scale
                let height = image.size.height * scale
                image.draw(in: CGRect(
                    x: rect.midX - width / 2, y: rect.midY - height / 2,
                    width: width, height: height))
                context.restoreGState()
            }
        } else if let placeholder {
            placeholder.draw(in: rect)
        }
    }

    private static func drawCapsule(
        text: String, font: UIFont, textColor: UIColor,
        background: UIColor, rect: CGRect, textInset: CGFloat = 0,
        cornerRadius: CGFloat? = nil
    ) {
        background.setFill()
        continuousPath(rect: rect,
                       cornerRadius: min(cornerRadius ?? rect.height / 2,
                                         rect.height / 2)).fill()
        let width = min(
            singleLineWidth(text, font: font),
            max(0, rect.width - textInset * 2))
        drawSingleLine(
            text, font: font, color: textColor,
            rect: CGRect(
                x: rect.midX - width / 2,
                y: rect.midY - font.lineHeight / 2,
                width: width, height: font.lineHeight))
    }

    private static func singleLineWidth(_ text: String, font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// 按实测宽精确尾截断：放得下原样返回；放不下二分找
    /// 最长字素前缀（去尾空白）+ 省略号，结果宽恒 ≤ maxWidth。
    /// 不依赖 NSString 截断模式的内部取舍，省略号必出现
    /// （maxWidth 连省略号都放不下时返回空，不溢出）。
    private static func truncatedText(
        _ text: String, font: UIFont, maxWidth: CGFloat
    ) -> String {
        guard maxWidth > 0, !text.isEmpty else { return "" }
        if singleLineWidth(text, font: font) <= maxWidth { return text }
        let ellipsis = "…"
        guard singleLineWidth(ellipsis, font: font) <= maxWidth else {
            return ""
        }
        let characters = Array(text)
        func candidate(_ count: Int) -> String {
            var prefix = String(characters.prefix(count))
            while let last = prefix.last, last.isWhitespace {
                prefix.removeLast()
            }
            return prefix + ellipsis
        }
        var low = 0
        var high = characters.count
        while low < high {
            let mid = (low + high + 1) / 2
            if singleLineWidth(candidate(mid), font: font) <= maxWidth {
                low = mid
            } else {
                high = mid - 1
            }
        }
        var result = candidate(low)
        // 连字/字距可能让宽度非严格单调，最后逐字兜底收紧：
        // 每轮先剥省略号、再删一个字素、去尾空白后加回，
        // 前缀严格变短，必然终止。
        while result.count > 1,
              singleLineWidth(result, font: font) > maxWidth {
            var core = String(result.dropLast())
            if !core.isEmpty { core.removeLast() }
            while let last = core.last, last.isWhitespace {
                core.removeLast()
            }
            result = core + ellipsis
        }
        return result
    }

    private static func drawSingleLine(
        _ text: String, font: UIFont, color: UIColor, rect: CGRect
    ) {
        guard rect.width > 0, !text.isEmpty else { return }
        let fitted = truncatedText(text, font: font, maxWidth: rect.width)
        guard !fitted.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        (fitted as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin],
            attributes: [
                .font: font, .foregroundColor: color,
                .paragraphStyle: paragraph,
            ],
            context: nil)
    }

    private static func drawMultiline(
        _ text: String, font: UIFont, leading: CGFloat,
        color: UIColor, rect: CGRect
    ) {
        guard rect.width > 0, rect.height > 0, !text.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = max(0, leading - font.lineHeight)
        // 与 measuredTextHeight 同口径换行，末行由
        // truncatesLastVisibleLine 加省略号，量高与绘制一致。
        paragraph.lineBreakMode = .byWordWrapping
        (text as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [
                .font: font, .foregroundColor: color,
                .paragraphStyle: paragraph,
            ],
            context: nil)
    }

    /// 多行文本高度：按 leading 行距量行数，
    /// 高度 = 行数 × leading，与 SwiftUI Text 块高对齐。
    /// 工厂阶段（主线程）与绘制共用同一口径，占位不漂移。
    private static func measuredTextHeight(
        _ text: String, font: UIFont, leading: CGFloat,
        width: CGFloat, maxLines: Int
    ) -> CGFloat {
        guard !text.isEmpty, width > 0, maxLines > 0 else { return 0 }
        let spacing = max(0, leading - font.lineHeight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacing
        paragraph.lineBreakMode = .byWordWrapping
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: width, height: leading * CGFloat(maxLines)),
            options: [.usesLineFragmentOrigin],
            attributes: [.font: font, .paragraphStyle: paragraph],
            context: nil)
        let lines = max(
            1,
            min(
                maxLines,
                Int(((rect.height + spacing) / leading - 0.05)
                    .rounded(.up))))
        return CGFloat(lines) * leading
    }
}
