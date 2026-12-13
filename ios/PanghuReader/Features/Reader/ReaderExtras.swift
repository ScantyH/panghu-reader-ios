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

/// 卷页位图卡片的共用背景（ImageRenderer 渲染不了真玻璃的近似）：
/// 不透明底色 + 顶部高光渐变 + accent 描边；配色与滚动模式的真玻璃卡
///（panghuGlass + accent 0.55 描边）同款，只差材质本身。三个 ArtCard
///（InlineDpCardStack / GodCommentArtCard / Top3CommentsArtCard）共用。
private struct ArtCardBackground: View {
    let fill: Color
    let palette: ReaderPalette
    /// 菜单落位：热评模板的圆角/边框（默认模板与改版前一致）。
    var template: HotCardTemplate = HotCardTemplate()

    var body: some View {
        RoundedRectangle(cornerRadius: template.cornerRadius, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: template.cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0.10), .white.opacity(0)],
                            startPoint: .top, endPoint: .center
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: template.cornerRadius, style: .continuous)
                    .strokeBorder(template.borderColor(palette: palette),
                                  lineWidth: template.borderWidth)
            )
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
    var template: HotCardTemplate = HotCardTemplateStore.current()

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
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
                .background(ArtCardBackground(fill: fill ?? template.backgroundColor(palette: resolvedPalette), palette: resolvedPalette, template: template))
            }
        }
        .frame(width: width, height: targetHeight, alignment: .leading)
    }
}

/// 本章说 Top-3 的空态（段引 fallback 已删）：items 为空时按它显示。
/// loading——讨论还在拉；empty——拉完了确实 0 条评论；partial——部分段拉失败。
enum Top3EmptyState {
    case loading
    case empty
    case partial
}

/// Top-3 讨论的完成度：滚动/卷页/预热共用同一口径，由调用方按讨论
/// 拉取状态传入，不得由卡片自己猜（预热用的目标章讨论与当前章 state 不同）。
struct Top3DiscussionState {
    var complete: Bool = false
    var failedParagraphs: [Int] = []
    /// 标题行「部分段未加载」指示：未完成且有失败段。
    var incomplete: Bool { !complete && !failedParagraphs.isEmpty }
    /// items 为空时显示哪种空态。
    var emptyState: Top3EmptyState {
        if complete { return .empty }
        if !failedParagraphs.isEmpty { return .partial }
        return .loading
    }
    /// Top-3 是否已定稿（可写入分页缓存）：只有拉完了才定稿；
    /// 加载中/部分失败时不定稿，排版只作临时显示，不写磁盘缓存。
    var isFinal: Bool { complete }
    /// 分页 key / 卡片图 key 里的状态份：定稿、加载中、部分失败各不相同，
    /// 讨论到了换 key 重排，旧的空态版布局不会被复用。
    var keyPart: String {
        if complete { return "complete" }
        if !failedParagraphs.isEmpty {
            return "partial:" + failedParagraphs.map(String.init).joined(separator: ",")
        }
        return "loading"
    }
}

/// 三期 作者说（孤岛 authorNote）：独立卡展示，text 非空才出现，
/// 无数据不占位、不造假；作者说评论在其全文下方分页展示。
/// UI 走胖虎皮（玻璃卡 + accent 标签），与本章说卡同皮。
@MainActor
struct AuthorNoteSection: View {
    let note: AuthorNote
    var comments: [DpComment] = []
    let theme: ReaderTheme
    var palette: ReaderPalette? = nil
    var mediaURL: ((String) -> URL?)? = nil

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        if !note.isEmpty {
            PanghuGlassContainer {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("作者说")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(resolvedPalette.accent)
                        if !note.user.isEmpty {
                            Text(note.user)
                                .font(.caption)
                                .foregroundStyle(resolvedPalette.secondaryText)
                        }
                        Spacer()
                        if !note.timeText.isEmpty {
                            Text(note.timeText)
                                .font(.caption2)
                                .foregroundStyle(resolvedPalette.secondaryText)
                        }
                    }
                    Text(note.text)
                        .font(.system(size: 15))
                        .foregroundStyle(resolvedPalette.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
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
                    if !comments.isEmpty {
                        Divider()
                        ForEach(comments, id: \.id) { comment in
                            DpCommentCard(
                                comment: comment, theme: theme,
                                palette: resolvedPalette,
                                mediaURL: { mediaURL?($0) }
                            )
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .panghuGlass(cornerRadius: 16, tint: resolvedPalette.glassTint)
            }
        }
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
    var suppressTap = false
    var tint: Color? = nil
    var palette: ReaderPalette? = nil
    var incomplete: Bool = false
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(count: total, dark: cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height))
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
                    Text("本章说")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(resolvedPalette.accent)
                    Text("\(total)")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(resolvedPalette.secondaryText)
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
                            Text("查看全部")
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        }
                        .font(.caption2)
                        .foregroundStyle(resolvedPalette.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
                if items.isEmpty {
                    top3EmptyBody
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 空态正文：加载中只显示进度；真空态与部分失败显示说明 + 重试。
    /// 部分失败的重试按钮放在这里（标题行只在有 Top-3 行时才挂重试）。
    @ViewBuilder
    private var top3EmptyBody: some View {
        switch emptyState {
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .tint(resolvedPalette.secondaryText)
                Text("段评加载中…")
                    .font(.caption)
                    .foregroundStyle(resolvedPalette.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .empty:
            VStack(alignment: .leading, spacing: 8) {
                Text("本章还没有段评")
                    .font(.caption)
                    .foregroundStyle(resolvedPalette.secondaryText)
                if let onRetry {
                    Button("重试") { if !suppressTap { onRetry() } }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .partial:
            VStack(alignment: .leading, spacing: 8) {
                Text("部分段的段评没能加载")
                    .font(.caption)
                    .foregroundStyle(resolvedPalette.secondaryText)
                if let onRetry {
                    Button("重试") { if !suppressTap { onRetry() } }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(resolvedPalette.accent)
                }
            }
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
    /// 三期 作者说 + 作者说评论（四组预留结果；后端接口未到前为空）。
    var authorNote: AuthorNote? = nil
    var authorNoteComments: [DpComment] = []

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
                if let authorNote, !authorNote.isEmpty {
                    AuthorNoteSection(
                        note: authorNote, comments: authorNoteComments,
                        theme: theme, palette: resolvedPalette,
                        mediaURL: { provider.mediaURL($0) }
                    )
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
            independentPage = 0
            independentHasMore = false
            usingIndependentSource = false
            total = snapshotMarkers.reduce(0) { $0 + $1.count }
        } else {
            loadingMore = true
        }
        // 三期 独立分页源优先：后端 getChapterComments 到位后自动切换，
        // 未到位（nil）回退下面逐段拆分，行为与改版前一致。
        if !retryFailed {
            let nextPage = reset ? 1 : independentPage + 1
            if reset || usingIndependentSource,
               let page = await provider.chapterCommentsPage(index: chapter, page: nextPage),
               isCurrent() {
                usingIndependentSource = true
                independentPage = nextPage
                independentHasMore = page.hasMore
                if page.total > 0 { total = page.total }
                let titleMarker = DpMarker(paragraph: -1, count: page.total)
                var merged = reset ? [] : entries
                var seen = Set(merged.map(\.id))
                for comment in page.comments {
                    let entry = Entry(marker: titleMarker, comment: comment)
                    if seen.insert(entry.id).inserted { merged.append(entry) }
                }
                entries = Self.sortEntries(merged)
                return
            }
            if usingIndependentSource { return }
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
    var discussionsComplete: Bool = false
    var onRetry: (() -> Void)? = nil
    /// 三期 作者说（四组预留结果；为空不占位）。
    var authorNote: AuthorNote? = nil
    var authorNoteComments: [DpComment] = []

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
                    if let authorNote, !authorNote.isEmpty {
                        AuthorNoteSection(
                            note: authorNote, comments: authorNoteComments,
                            theme: theme, palette: resolvedPalette,
                            mediaURL: { provider.mediaURL($0) }
                        )
                    }
                    if cards.isEmpty, markers.isEmpty,
                       authorNote?.isEmpty ?? true {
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
                            theme: theme,
                            provider: provider,
                            onOpen: { marker in open(marker) },
                            onOpenAll: onShowAll,
                            palette: resolvedPalette,
                            incomplete: incomplete,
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

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(text: comment.displayText, count: comment.agree,
                         dark: cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height),
                         extra: ["user": comment.user,
                                 "likes": String(comment.agree),
                                 "author": comment.isAuthor ? "1" : "0"])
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
                if template.showLabel, !template.label.isEmpty, !cssPart("label").isHidden {
                    Text(cssPart("label").contentText ?? template.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(cssPart("label").swiftUIColor("color") ?? resolvedPalette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(cssPart("label").swiftUIColor("background-color")
                                    ?? resolvedPalette.accent.opacity(0.16), in: Capsule())
                }
                if (template.showUser || !cssPart("user").isEmpty), !comment.user.isEmpty,
                   !cssPart("user").isHidden {
                    Text(comment.user)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(cssPart("user").swiftUIColor("color") ?? resolvedPalette.secondaryText)
                        .lineLimit(1)
                }
                Text(comment.displayText)
                    .font(.callout)
                    .foregroundStyle(cssOverall.swiftUIColor("color") ?? template.textColor(palette: resolvedPalette))
                    .lineLimit(cssOverall.number("line-clamp").map { Int($0) } ?? 1)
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

/// 卷页模式把热评渲染成图片插进正文，这里是不带按钮/玻璃材质的画图版本。
struct GodCommentArtCard: View {
    let comment: DpComment
    let theme: ReaderTheme
    let width: CGFloat
    var targetHeight: CGFloat? = nil
    var fill: Color? = nil
    var palette: ReaderPalette? = nil
    var avatarImage: UIImage? = nil
    var template: HotCardTemplate = HotCardTemplateStore.current()
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(text: comment.displayText, count: comment.agree,
                         dark: cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height),
                         extra: ["user": comment.user,
                                 "likes": String(comment.agree),
                                 "author": comment.isAuthor ? "1" : "0"])
    }
    private var cssOverall: ReaderCSSStyle {
        css.hot.resolve(part: nil, context: cssContext, baseFontSize: 16)
    }
    private func cssPart(_ part: String) -> ReaderCSSStyle {
        css.hot.resolve(part: part, context: cssContext, baseFontSize: 16)
    }

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if template.showAvatar {
                if let avatarImage {
                    Image(uiImage: avatarImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 24, height: 24)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .frame(width: 24, height: 24)
                        .foregroundStyle(resolvedPalette.text.opacity(0.3))
                }
            }
            if template.showLabel, !template.label.isEmpty {
                Text(template.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(resolvedPalette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
            }
            if template.showUser, !comment.user.isEmpty {
                Text(comment.user)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(resolvedPalette.secondaryText)
                    .lineLimit(1)
            }
            Text(comment.displayText)
                .font(.callout)
                .foregroundStyle(template.textColor(palette: resolvedPalette))
                .lineLimit(1)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, template.paddingH)
        .padding(.vertical, template.paddingV)
        .frame(width: width, alignment: .leading)
        .frame(width: width, height: targetHeight, alignment: .leading)
        .background(ArtCardBackground(
            fill: fill ?? template.backgroundColor(palette: resolvedPalette),
            palette: resolvedPalette, template: template))
    }
}

/// 卷页模式把章末 Top-3 本章说卡片渲染成图片插进正文末尾，这里是不带按钮/
/// 玻璃材质的画图版本（与 GodCommentArtCard 同款近似：不透明取样底色）。
/// 点按走整卡一个动作 panghu-top3:// → 全章扁平列表；行级进段面板不保留。
/// rows 为空时按 emptyState 画空态（加载中 / 真空态 / 部分失败），段引
/// fallback 已删，不再画「章节标题/第 N 段 + 段引 + N 条」。空态/部分失败
/// 的「重试」只是文案提示，真正的重试由整卡点按触发（ReaderView.onTop3Tap
/// 在空态/部分失败时先调 fetchChapterComments 再打开扁平列表）。
struct Top3CommentsArtCard: View {
    let total: Int
    let rows: [(comment: DpComment, avatarImage: UIImage?)]
    var emptyState: Top3EmptyState = .loading
    let theme: ReaderTheme
    let width: CGFloat
    var targetHeight: CGFloat? = nil
    var fill: Color? = nil
    var palette: ReaderPalette? = nil
    var incomplete: Bool = false
    var template: HotCardTemplate = HotCardTemplateStore.current()
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(count: total, dark: cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height))
    }
    private func cssPart(_ part: String) -> ReaderCSSStyle {
        css.chapter.resolve(part: part, context: cssContext, baseFontSize: 16)
    }
    private var cssOverall: ReaderCSSStyle {
        css.chapter.resolve(part: nil, context: cssContext, baseFontSize: 16)
    }
    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text, isDark: theme.isDark,
            scrimOpacity: 0
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                if !cssPart("header").isHidden {
                    Text(cssPart("header").contentText ?? "本章说")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(cssPart("header").swiftUIColor("color") ?? resolvedPalette.accent)
                }
                if !cssPart("count").isHidden {
                    Text("\(total)")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(cssPart("count").swiftUIColor("color") ?? resolvedPalette.secondaryText)
                }
                // 「部分段未加载」指示只在有 Top-3 行时挂标题行；
                // rows 为空的部分失败由下面的空态正文显示，不重复挂两处。
                if incomplete && !rows.isEmpty {
                    Text("部分段未加载")
                        .font(.caption2)
                        .foregroundStyle(resolvedPalette.secondaryText)
                }
                Spacer()
                HStack(spacing: 2) {
                    Text(cssPart("more").contentText ?? "查看全部")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                }
                .font(.caption2)
                .foregroundStyle(resolvedPalette.secondaryText)
            }
            if rows.isEmpty {
                switch emptyState {
                case .loading:
                    HStack(spacing: 8) {
                        // 1.9.129：ProgressView 在卷页位图里经 ImageRenderer
                        // 栅格化会出异常图标（截图里黄底红圈斜杠），换成
                        // 三点脉冲静态占位，与阅读器加载态同一套。
                        ThreeDotPulse(tint: resolvedPalette.secondaryText)
                        Text("段评加载中…")
                            .font(.caption)
                            .foregroundStyle(resolvedPalette.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                case .empty:
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本章还没有段评")
                            .font(.caption)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Text("重试")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(resolvedPalette.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                case .partial:
                    VStack(alignment: .leading, spacing: 6) {
                        Text("部分段的段评没能加载")
                            .font(.caption)
                            .foregroundStyle(resolvedPalette.secondaryText)
                        Text("重试")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(resolvedPalette.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 8) {
                        if template.showAvatar, let avatarImage = row.avatarImage {
                            Image(uiImage: avatarImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 28, height: 28)
                                .clipShape(Circle())
                        } else if template.showAvatar {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable()
                                .frame(width: 28, height: 28)
                                .foregroundStyle(resolvedPalette.text.opacity(0.3))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(row.comment.user)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(resolvedPalette.secondaryText)
                                if row.comment.isAuthor {
                                    Text("作者")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(resolvedPalette.accent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(resolvedPalette.accent.opacity(0.16), in: Capsule())
                                }
                            }
                            Text(row.comment.displayText)
                                .font(.footnote)
                                .foregroundStyle(cssPart("text").swiftUIColor("color")
                                                 ?? cssOverall.swiftUIColor("color")
                                                 ?? resolvedPalette.text.opacity(0.9))
                                .lineLimit(cssPart("text").number("line-clamp").map { Int($0) }
                                           ?? cssOverall.number("line-clamp").map { Int($0) } ?? 4)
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
        // 内边距按模板缩放：默认模板 12/6 → 14/14，与改版前一致。
        .padding(.horizontal, template.paddingH + 2)
        .padding(.vertical, template.paddingV + 8)
        .frame(width: width, alignment: .leading)
        .frame(width: width, height: targetHeight, alignment: .leading)
        .background(ArtCardBackground(
            fill: fill ?? template.backgroundColor(palette: resolvedPalette),
            palette: resolvedPalette, template: template))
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
/// - 视觉口径与 GodCommentArtCard / Top3CommentsArtCard /
///   InlineDpCardStack 逐项对齐：尺寸、圆角、内边距、字号、
///   颜色都取同一份 template/palette 常量；字号按
///   ImageRenderer 默认环境（Dynamic Type Large）定格
///   callout 16/footnote 13/caption 12/caption2 11，
///   行高按 HIG leading（21/18/16/13）排，保证卡高与
///   SwiftUI 版一致、占位高度固定、换图不改页数。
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
        var lineLimit: Int
        /// 0 有行、1 加载中、2 真空态、3 部分失败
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
        Style(
            fill: UIColor(fill ?? template.backgroundColor(palette: palette)),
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
        weight: UIFont.Weight, color: UIColor
    ) -> UIImage? {
        let configuration = UIImage.SymbolConfiguration(
            pointSize: pointSize, weight: weight
        )
        return UIImage(systemName: name, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
    }

    @MainActor
    static func godSpec(
        comment: DpComment, theme: ReaderTheme, width: CGFloat,
        fill: Color? = nil, palette: ReaderPalette? = nil,
        avatarImage: UIImage? = nil,
        template: HotCardTemplate = HotCardTemplateStore.current()
    ) -> GodSpec {
        let resolved = resolvedPalette(theme: theme, palette: palette)
        let style = makeStyle(fill: fill, palette: resolved, template: template)
        // 与 GodCommentArtCard 同口径：HStack 高 = 头像 24 与
        // 正文 callout 行高 21 取大，上下各 paddingV。
        // 注：ArtCard 版热评卡不吃 CSS（滚动版才吃），这里保持
        // 与现有位图一致，不擅自加 CSS 效果。
        let contentHeight: CGFloat = template.showAvatar ? 24 : calloutLeading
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
            label: template.showLabel && !template.label.isEmpty
                ? template.label : nil,
            user: template.showUser && !comment.user.isEmpty
                ? comment.user : nil,
            text: comment.displayText,
            textColor: UIColor(template.textColor(palette: resolved))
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
        css: ReaderCSSResolved = .empty, cssDark: Bool = false
    ) -> Top3Spec {
        let resolved = resolvedPalette(theme: theme, palette: palette)
        let style = makeStyle(fill: fill, palette: resolved, template: template)
        // CSS 解析与 Top3CommentsArtCard 同口径，主线程定格结果，
        // 后台绘制不再求值 CSS。
        let context = ReaderCSSContext(
            count: total, dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height))
        let overall = css.chapter.resolve(part: nil, context: context, baseFontSize: 16)
        func part(_ name: String) -> ReaderCSSStyle {
            css.chapter.resolve(part: name, context: context, baseFontSize: 16)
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
            let columnWidth = max(
                40,
                width - padH * 2
                    - (template.showAvatar ? 36 : 0)
                    - likesWidth - 8)
            let textHeight = measuredTextHeight(
                row.comment.displayText, font: footnoteFont,
                leading: footnoteLeading, width: columnWidth,
                maxLines: lineLimit)
            let columnHeight = caption2Leading + 3 + textHeight
            specRows.append(Top3Spec.Row(
                user: row.comment.user,
                isAuthor: row.comment.isAuthor,
                text: row.comment.displayText,
                likesText: likesText,
                avatarImage: row.avatarImage,
                textHeight: textHeight,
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
            }
        } else {
            emptyKind = 0
            bodyHeight = specRows.reduce(0) { $0 + $1.rowHeight }
                + CGFloat(specRows.count - 1) * 12
        }

        return Top3Spec(
            width: width,
            height: padV * 2 + headerHeight + 12 + bodyHeight,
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
            moreText: part("more").contentText ?? "查看全部",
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

    /// 取一张卡图：内存命中立即返回；否则进后台队列
    /// （先查盘、再 CoreGraphics 绘制、写回内存+盘），
    /// 主线程只等现成图。key 必须传 ReaderView 现有 artKey，
    /// 与旧 ImageRenderer 路径共用同一份缓存。
    static func image(
        key: String, job: Job, scale: CGFloat,
        priority: Operation.QueuePriority = .normal
    ) async -> UIImage? {
        if let cached = memoryCachedImage(key: key, scale: scale) {
            return cached
        }
        return await ReaderCardRenderQueue.shared.run(
            key: key, priority: priority
        ) {
            if let disk = CurlLayoutDiskCache.cardImage(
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
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            switch job {
            case .god(let spec): drawGod(spec)
            case .top3(let spec): drawTop3(spec)
            case .inline(let spec): drawInline(spec)
            }
        }
    }

    // MARK: 绘制（后台执行，只读规格快照）

    /// ArtCardBackground 等效绘制：实色底 + 顶部白色高光渐变
    /// （0.10 → 0，上半）+ accent 系描边。圆角用普通圆弧
    /// 近似 SwiftUI continuous 圆角，肉眼差异可忽略。
    private static func drawBackground(rect: CGRect, style: Style) {
        let path = UIBezierPath(
            roundedRect: rect, cornerRadius: style.cornerRadius)
        style.fill.setFill()
        path.fill()
        if let context = UIGraphicsGetCurrentContext() {
            context.saveGState()
            path.addClip()
            let colors = [
                UIColor.white.withAlphaComponent(0.10).cgColor,
                UIColor.white.withAlphaComponent(0).cgColor,
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors, locations: [0, 1]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: rect.midX, y: rect.minY),
                    end: CGPoint(x: rect.midX, y: rect.midY),
                    options: [])
            }
            context.restoreGState()
        }
        if style.borderWidth > 0 {
            let inset = style.borderWidth / 2
            let borderPath = UIBezierPath(
                roundedRect: rect.insetBy(dx: inset, dy: inset),
                cornerRadius: max(0, style.cornerRadius - inset))
            style.border.setStroke()
            borderPath.lineWidth = style.borderWidth
            borderPath.stroke()
        }
    }

    private static func drawGod(_ spec: GodSpec) {
        let style = spec.style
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
            let labelWidth = singleLineWidth(label, font: labelFont) + 14
            let labelHeight = labelFont.lineHeight + 4
            drawCapsule(
                text: label, font: labelFont, textColor: style.accent,
                background: style.accent.withAlphaComponent(0.16),
                rect: CGRect(
                    x: x, y: (spec.height - labelHeight) / 2,
                    width: labelWidth, height: labelHeight))
            x += labelWidth + 8
        }
        if let user = spec.user {
            let remaining = max(0, rightEdge - x)
            let ideal = singleLineWidth(user, font: caption2SemiboldFont)
            // 用户名优先取理想宽；过长时最多占剩余 40%，
            // 正文保底不被挤没（与 HStack 截断口径近似）。
            let userWidth = ideal + 8 + 40 <= remaining
                ? ideal : remaining * 0.4
            if userWidth > 0 {
                drawSingleLine(
                    user, font: caption2SemiboldFont,
                    color: style.secondaryText,
                    rect: CGRect(
                        x: x,
                        y: (spec.height - caption2SemiboldFont.lineHeight) / 2,
                        width: userWidth,
                        height: caption2SemiboldFont.lineHeight))
                x += userWidth + 8
            }
        }
        if rightEdge > x {
            drawSingleLine(
                spec.text, font: calloutFont, color: spec.textColor,
                rect: CGRect(
                    x: x, y: (spec.height - calloutFont.lineHeight) / 2,
                    width: rightEdge - x, height: calloutFont.lineHeight))
        }
    }

    private static func drawTop3(_ spec: Top3Spec) {
        let style = spec.style
        drawBackground(
            rect: CGRect(x: 0, y: 0, width: spec.width, height: spec.height),
            style: style)
        let padH = style.paddingH + 2
        let padV = style.paddingV + 8
        let rightEdge = spec.width - padH

        // 标题行：本章说 + 总数 + 部分未加载，右侧查看全部。
        var x = padH
        let headerY = padV + (headerHeight - headerFont.lineHeight) / 2
        if let headerText = spec.headerText {
            let width = singleLineWidth(headerText, font: headerFont)
            drawSingleLine(
                headerText, font: headerFont, color: spec.headerColor,
                rect: CGRect(
                    x: x, y: headerY, width: width,
                    height: headerFont.lineHeight))
            x += width + 6
        }
        if let countText = spec.countText {
            let width = singleLineWidth(countText, font: headerFont)
            drawSingleLine(
                countText, font: headerFont, color: spec.countColor,
                rect: CGRect(
                    x: x, y: headerY, width: width,
                    height: headerFont.lineHeight))
            x += width + 6
        }
        if let incompleteText = spec.incompleteText {
            let width = singleLineWidth(incompleteText, font: caption2Font)
            drawSingleLine(
                incompleteText, font: caption2Font,
                color: style.secondaryText,
                rect: CGRect(
                    x: x,
                    y: padV + (headerHeight - caption2Font.lineHeight) / 2,
                    width: width, height: caption2Font.lineHeight))
        }
        let moreWidth = singleLineWidth(spec.moreText, font: caption2Font)
        let chevronWidth = spec.chevronIcon?.size.width ?? 6
        let moreX = rightEdge - chevronWidth - 2 - moreWidth
        drawSingleLine(
            spec.moreText, font: caption2Font, color: style.secondaryText,
            rect: CGRect(
                x: moreX,
                y: padV + (headerHeight - caption2Font.lineHeight) / 2,
                width: moreWidth, height: caption2Font.lineHeight))
        if let chevron = spec.chevronIcon {
            chevron.draw(in: CGRect(
                x: rightEdge - chevronWidth,
                y: padV + (headerHeight - chevron.size.height) / 2,
                width: chevronWidth, height: chevron.size.height))
        }

        var y = padV + headerHeight + 12
        if spec.emptyKind != 0 {
            drawTop3Empty(spec, x: padH, y: y)
            return
        }
        for row in spec.rows {
            drawTop3Row(spec, row: row, x: padH, y: y, rightEdge: rightEdge)
            y += row.rowHeight + 12
        }
    }

    private static func drawTop3Empty(_ spec: Top3Spec, x: CGFloat, y: CGFloat) {
        let style = spec.style
        switch spec.emptyKind {
        case 1:
            // 加载中：三点静态占位（与位图版 ThreeDotPulse 同意，
            // 后台不跑动画）+ 文案。
            style.secondaryText.setFill()
            for index in 0..<3 {
                UIBezierPath(ovalIn: CGRect(
                    x: x + CGFloat(index) * 9,
                    y: y + (captionLeading - 5) / 2,
                    width: 5, height: 5)).fill()
            }
            drawSingleLine(
                "段评加载中…", font: captionFont,
                color: style.secondaryText,
                rect: CGRect(
                    x: x + 31,
                    y: y + (captionLeading - captionFont.lineHeight) / 2,
                    width: 120, height: captionFont.lineHeight))
        default:
            let message = spec.emptyKind == 2
                ? "本章还没有段评" : "部分段的段评没能加载"
            drawSingleLine(
                message, font: captionFont, color: style.secondaryText,
                rect: CGRect(
                    x: x, y: y + (captionLeading - captionFont.lineHeight) / 2,
                    width: 240, height: captionFont.lineHeight))
            drawSingleLine(
                "重试", font: captionSemiboldFont, color: style.accent,
                rect: CGRect(
                    x: x,
                    y: y + captionLeading + 6
                        + (captionLeading - captionSemiboldFont.lineHeight) / 2,
                    width: 60, height: captionSemiboldFont.lineHeight))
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
            40, rightEdge - columnX - row.likesWidth - 8)
        // 用户名行：用户名 + 作者胶囊。
        var userX = columnX
        let badgeWidth = row.isAuthor
            ? singleLineWidth("作者", font: badgeFont) + 10 : 0
        let userWidth = max(
            0, min(
                singleLineWidth(row.user, font: caption2SemiboldFont),
                columnWidth - (row.isAuthor ? badgeWidth + 5 : 0)))
        drawSingleLine(
            row.user, font: caption2SemiboldFont,
            color: style.secondaryText,
            rect: CGRect(
                x: userX,
                y: y + (caption2Leading - caption2SemiboldFont.lineHeight) / 2,
                width: userWidth, height: caption2SemiboldFont.lineHeight))
        userX += userWidth
        if row.isAuthor {
            let badgeHeight = badgeFont.lineHeight + 2
            drawCapsule(
                text: "作者", font: badgeFont, textColor: style.accent,
                background: style.accent.withAlphaComponent(0.16),
                rect: CGRect(
                    x: userX + 5, y: y + (caption2Leading - badgeHeight) / 2,
                    width: badgeWidth, height: badgeHeight))
        }
        // 正文：最多 lineLimit 行，末行省略号截断。
        drawMultiline(
            row.text, font: footnoteFont, leading: footnoteLeading,
            color: spec.textColor,
            rect: CGRect(
                x: columnX, y: y + caption2Leading + 3,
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
                    UIBezierPath(
                        roundedRect: imageRect, cornerRadius: 10).addClip()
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
        background: UIColor, rect: CGRect
    ) {
        background.setFill()
        UIBezierPath(
            roundedRect: rect, cornerRadius: rect.height / 2).fill()
        let width = singleLineWidth(text, font: font)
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

    private static func drawSingleLine(
        _ text: String, font: UIFont, color: UIColor, rect: CGRect
    ) {
        guard rect.width > 0, !text.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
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
        paragraph.lineBreakMode = .byTruncatingTail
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
