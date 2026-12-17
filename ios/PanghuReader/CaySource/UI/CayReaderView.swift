import SwiftUI

/// 孤岛风格阅读器（数据来自 CaySourceEngine，界面结构照孤岛 `ReaderView` / `PageActions` /
/// `ReaderStyle` 还原：正文段落 + 段评气泡 + 热评卡片 + 章末本章说/作者说 + 评论面板）。
///
/// 两阶段加载口径（与孤岛 `content` / `interactions` 分离一致）：
/// 先 `content` 出正文并立刻渲染，再 `interactions` 拉段评数/热评/本章说/作者说并增量刷新。
@MainActor
final class CayReaderModel: ObservableObject {
    let engine: CaySourceEngine
    let book: CayBookMeta
    let sourceId: String

    @Published var chapters: [CayChapterMeta] = []
    @Published var index = 0
    @Published var content: CayContentResult?
    @Published var interactions = CayChapterInteractions()
    @Published var loading = false
    @Published var loadingInteractions = false
    @Published var error: String?

    private let defaults = UserDefaults.standard
    private var progressKey: String { "cay.reader.chapter.\(sourceId).\(book.id)" }

    init(source: CayBookSource, book: CayBookMeta) {
        self.engine = CaySourceEngine(source: source)
        self.book = book
        self.sourceId = source.id
        self.index = UserDefaults.standard.integer(forKey: "cay.reader.chapter.\(source.id).\(book.id)")
    }

    func start() async {
        guard chapters.isEmpty else { return }
        if loading { return }
        loading = true
        error = nil
        do {
            let list = try await engine.toc(book: book)
            chapters = list
            if index < 0 || index >= list.count { index = 0 }
            await loadChapter(index)
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    func loadChapter(_ target: Int) async {
        guard chapters.indices.contains(target) else { return }
        index = target
        defaults.set(target, forKey: progressKey)
        loading = true
        error = nil
        content = nil
        interactions = CayChapterInteractions()
        let chapter = chapters[target]
        do {
            let text = try await engine.content(book: book, chapter: chapter)
            guard index == target else { return }
            content = text                       // 先正文
            loading = false
            loadingInteractions = true
            let fetched = await engine.interactions(book: book, chapter: chapter)
            guard index == target else { return }
            interactions = fetched               // 后段评/热评/本章说/作者说
            loadingInteractions = false
        } catch {
            guard index == target else { return }
            self.error = error.localizedDescription
            loading = false
            loadingInteractions = false
        }
    }

    func next() async {
        guard index + 1 < chapters.count else { return }
        await loadChapter(index + 1)
    }

    func previous() async {
        guard index > 0 else { return }
        await loadChapter(index - 1)
    }
}

@MainActor
struct CayReaderView: View {
    @ObservedObject private var styleStore = CayStyleStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: CayReaderModel
    @State private var panelTarget: CayCommentTarget?
    @State private var showTOC = false
    @State private var showSettings = false

    init(source: CayBookSource, book: CayBookMeta) {
        _model = StateObject(wrappedValue: CayReaderModel(source: source, book: book))
    }

    private var style: CayStyle { styleStore.style }
    private var theme: CayTheme { CayTheme(style: style) }
    private var emoji: CayEmojiSpec? { model.engine.emojiSpec }

    private var paragraphs: [CayParagraph] {
        model.content?.paragraphs ?? []
    }

    var body: some View {
        ZStack {
            theme.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    if model.loading && model.content == nil {
                        loadingView
                    } else if let error = model.error, model.content == nil {
                        errorView(error)
                    } else {
                        chapterBody
                    }
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 80)
            }
            .scrollIndicators(.hidden)
        }
        .toolbar(.hidden, for: .navigationBar)
        .overlay(alignment: .top) { topBar }
        .overlay(alignment: .bottom) { bottomBar }
        .sheet(item: $panelTarget) { target in
            CayCommentsSheetView(
                engine: model.engine, book: model.book, chapter: currentChapter,
                target: target, onClose: { panelTarget = nil }
            )
        }
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showSettings) {
            CayReaderSettingsView()
        }
        .task { await model.start() }
    }

    private var currentChapter: CayChapterMeta {
        if model.chapters.indices.contains(model.index) { return model.chapters[model.index] }
        return CayChapterMeta(id: "", title: model.book.name)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = model.content?.title, !title.isEmpty, title != currentChapter.title {
                Text(title).font(.system(size: style.fontSize + 4, weight: .semibold))
                    .foregroundStyle(theme.text)
            }
            Text(currentChapter.title)
                .font(.system(size: style.fontSize + 4, weight: .semibold))
                .foregroundStyle(theme.text)
            if !model.book.name.isEmpty {
                Text("\(model.book.name) · \(model.book.author)")
                    .font(.system(size: 12)).foregroundStyle(theme.secondary)
            }
            Divider().padding(.top, 6).opacity(0.3)
        }
        .padding(.bottom, 12)
    }

    private var loadingView: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text("加载中…").foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text(message).font(.system(size: 14)).foregroundStyle(.red)
            Button("重试") { Task { await model.loadChapter(model.index) } }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 50)
    }

    @ViewBuilder
    private var chapterBody: some View {
        let base = model.engine.paragraphBase
        ForEach(Array(paragraphs.enumerated()), id: \.offset) { offset, paragraph in
            let paragraphNumber = base + offset
            VStack(alignment: .leading, spacing: 6) {
                if let text = paragraph.text, !text.isEmpty {
                    Text(text)
                        .font(.system(size: style.fontSize))
                        .lineSpacing(style.fontSize * (style.lineSpacing - 1))
                        .foregroundStyle(theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                if let image = paragraph.image, let url = URL(string: image) {
                    AsyncImage(url: url) { phase in
                        if let loaded = phase.image {
                            loaded.resizable().scaledToFit()
                        } else {
                            RoundedRectangle(cornerRadius: 8).fill(theme.card).frame(height: 160)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                // 热评卡片（ParagraphDiscussion：每段最热一条）
                if let hot = model.interactions.hotComments.first(where: { $0.paragraph == paragraphNumber })
                    ?? model.interactions.hotComments.first(where: { $0.paragraph == offset && style.hotStyle != .hidden }) {
                    CayHotCommentCardView(
                        hot: hot, style: style.hotStyle, lines: style.hotLines,
                        fontSize: style.hotFontSize, showsAvatar: style.hotShowsAvatar,
                        theme: theme, emoji: emoji,
                        onTap: {
                            panelTarget = .paragraph(index: paragraphNumber,
                                                     quote: paragraph.text ?? "")
                        }
                    )
                    .padding(.top, 2)
                }
                // 段评气泡
                if let count = model.interactions.paragraphCounts.first(where: { $0.paragraph == paragraphNumber }),
                   count.count > 0 {
                    HStack {
                        Spacer()
                        CayParagraphBubbleView(count: count.count, theme: theme) {
                            panelTarget = .paragraph(index: paragraphNumber,
                                                     quote: paragraph.text ?? "")
                        }
                    }
                }
            }
            .padding(.bottom, 14)
        }
        chapterEnd
    }

    @ViewBuilder
    private var chapterEnd: some View {
        if model.loadingInteractions {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在加载段评/热评…")
                    .font(.system(size: 12)).foregroundStyle(theme.secondary)
            }
            .padding(.top, 8)
        }
        if style.authorNoteStyle != .hidden, let note = model.interactions.authorNote {
            CayAuthorNoteView(note: note, style: style.authorNoteStyle, theme: theme,
                              emoji: emoji, fontSize: style.commentFontSize)
                .padding(.top, 10)
        }
        if style.chapterStyle != .hidden, let page = model.interactions.chapterComments,
           !page.comments.isEmpty {
            chapterCommentsPreview(page)
                .padding(.top, 12)
        }
    }

    private func chapterCommentsPreview(_ page: CayCommentPage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("本章说")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.text)
                if let total = page.total, total > 0 {
                    Text("\(total)").font(.system(size: 13)).foregroundStyle(theme.secondary)
                }
                Spacer()
                Button("查看全部") {
                    panelTarget = .chapter
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.accent)
            }
            ForEach(Array(page.comments.prefix(max(1, style.chapterPreviewCount)).enumerated()), id: \.offset) { _, comment in
                Text(CayEmojiText.convert(comment.content, spec: emoji))
                    .font(.system(size: style.hotFontSize))
                    .foregroundStyle(theme.text)
                    .lineLimit(style.chapterPreviewLines > 0 ? style.chapterPreviewLines : nil)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background(for: style.chapterStyle))
    }

    @ViewBuilder
    private func background(for kind: CayChapterStyle) -> some View {
        switch kind {
        case .glass: RoundedRectangle(cornerRadius: 12).fill(.ultraThinMaterial)
        case .card, .plain: RoundedRectangle(cornerRadius: 12).fill(theme.card)
        case .hidden: Color.clear
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            Divider().opacity(0.3)
            HStack {
                Button("上一章") { Task { await model.previous() } }
                    .disabled(model.index <= 0)
                Spacer()
                Text("\(model.index + 1) / \(max(1, model.chapters.count))")
                    .font(.system(size: 12)).foregroundStyle(theme.secondary)
                Spacer()
                Button("下一章") { Task { await model.next() } }
                    .disabled(model.index + 1 >= model.chapters.count)
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(theme.accent)
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Label("返回", systemImage: "chevron.left")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.text)
            }
            Spacer()
            Button {
                showTOC = true
            } label: {
                Image(systemName: "list.bullet").foregroundStyle(theme.text)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var bottomBar: some View {
        HStack(spacing: 24) {
            Button { showTOC = true } label: { Label("目录", systemImage: "list.bullet") }
            Button { panelTarget = .chapter } label: { Label("本章说", systemImage: "text.bubble") }
            Button { panelTarget = .authorNote } label: { Label("作者说", systemImage: "quote.opening") }
            Button { showSettings = true } label: { Label("设置", systemImage: "textformat") }
        }
        .font(.system(size: 12))
        .foregroundStyle(theme.text)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 12)
    }

    private var tocSheet: some View {
        NavigationStack {
            List(Array(model.chapters.enumerated()), id: \.offset) { offset, chapter in
                Button {
                    showTOC = false
                    Task { await model.loadChapter(offset) }
                } label: {
                    HStack {
                        Text(chapter.title)
                            .foregroundStyle(offset == model.index ? theme.accent : theme.text)
                        Spacer()
                        if offset == model.index {
                            Image(systemName: "checkmark").foregroundStyle(theme.accent)
                        }
                    }
                }
            }
            .navigationTitle("目录")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showTOC = false }
                }
            }
        }
    }
}
