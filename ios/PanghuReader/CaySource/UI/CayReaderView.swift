import SwiftUI

/// 孤岛风格阅读器（数据来自 CaySourceEngine，界面结构照孤岛 `ReaderView` / `PageActions` /
/// `ReaderStyle` 还原：正文段落 + 段评气泡 + 热评卡片 + 章末本章说/作者说 + 评论面板）。
///
/// 两阶段加载口径（与孤岛 `content` / `interactions` 分离一致）：
/// 先 `content` 出正文并立刻渲染，再 `interactions` 拉段评数/热评/本章说/作者说并增量刷新。
@MainActor
final class CayReaderModel: ObservableObject {
    /// Cay 书源引擎：cay 模式必填；legado 模式 = 匹配到的同后端 Cay 源（用于段评/本章说），可为空。
    let engine: CaySourceEngine?
    /// 胖虎原有 Legado 本地书源提供器（读目录/正文）；cay 模式为 nil。
    let legado: LocalReaderDataProvider?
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
    private var chapterURLs: [String] = []

    var paragraphBase: Int { engine?.paragraphBase ?? 1 }

    /// Cay `.cay` 书源模式
    init(source: CayBookSource, book: CayBookMeta, startChapter: Int? = nil) {
        self.engine = CaySourceEngine(source: source)
        self.legado = nil
        self.book = book
        self.sourceId = source.id
        let saved = UserDefaults.standard.integer(forKey: "cay.reader.chapter.\(source.id).\(book.id)")
        self.index = startChapter ?? saved
    }

    /// Legado 本地书源模式：目录/正文走胖虎 Legado 运行时（正文已由 LocalDpParser 去掉段评角标图），
    /// 段评/热评/本章说用同后端的 Cay 段评接口（`commentSource`，按 baseUrl 匹配）。
    init(legadoBook: OfflineSearchBook, commentSource: CayBookSource?, startChapter: Int? = nil) {
        self.legado = LocalReaderDataProvider(localBook: legadoBook)
        self.engine = commentSource.map { CaySourceEngine(source: $0) }
        self.sourceId = commentSource?.id ?? legadoBook.sourceID
        let bookId = CaySourceBridge.numericBookID(from: legadoBook.bookUrl) ?? legadoBook.bookUrl
        self.book = CayBookMeta(
            id: bookId, name: legadoBook.name, author: legadoBook.author,
            cover: legadoBook.coverUrl, intro: legadoBook.intro, kind: legadoBook.kind,
            lastChapter: legadoBook.lastChapter, url: legadoBook.bookUrl
        )
        let saved = UserDefaults.standard.integer(forKey: "cay.reader.chapter.\(self.sourceId).\(bookId)")
        self.index = startChapter ?? saved
    }

    func start() async {
        guard chapters.isEmpty else { return }
        if loading { return }
        loading = true
        error = nil
        do {
            if let legado {
                let list = try await legado.chapters()
                chapterURLs = list.map(\.url)
                chapters = list.map { chapter in
                    let id = CaySourceBridge.chapterID(from: chapter.url) ?? chapter.url
                    return CayChapterMeta(id: id, title: chapter.title, urlField: chapter.url)
                }
            } else if let engine {
                let list = try await engine.toc(book: book)
                chapterURLs = []
                chapters = list
            }
            if index < 0 || index >= chapters.count { index = 0 }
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
            if let legado {
                // 先正文
                let raw = try await legado.content(index: target, convert: nil)
                guard index == target else { return }
                content = Self.textResult(title: chapter.title, text: raw)
                loading = false
                // 后段评：用 Cay 段评接口（同后端才可用）
                if let engine, CaySourceBridge.isNumericID(book.id), CaySourceBridge.isNumericID(chapter.id) {
                    loadingInteractions = true
                    let fetched = await engine.interactions(book: book, chapter: chapter)
                    guard index == target else { return }
                    interactions = fetched
                    loadingInteractions = false
                }
            } else if let engine {
                let result = try await engine.content(book: book, chapter: chapter)
                guard index == target else { return }
                content = result                    // 先正文
                loading = false
                loadingInteractions = true
                let fetched = await engine.interactions(book: book, chapter: chapter)
                guard index == target else { return }
                interactions = fetched               // 后段评/热评/本章说/作者说
                loadingInteractions = false
            }
        } catch {
            guard index == target else { return }
            self.error = error.localizedDescription
            loading = false
            loadingInteractions = false
        }
    }

    /// Legado 正文（纯文本）转 Cay 的段落结构。
    private static func textResult(title: String, text: String) -> CayContentResult {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var result = CayContentResult(title: title, text: text)
        result.paragraphs = lines.map { CayParagraph(text: $0) }
        result.hasExplicitParagraphs = true
        return result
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

struct CayReaderView: View {
    @ObservedObject private var styleStore = CayStyleStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: CayReaderModel
    @State private var panelTarget: CayCommentTarget?
    @State private var showTOC = false
    @State private var showMenu = false
    @State private var showStylePanel = false
    @State private var showFullSettings = false
    @State private var tocQuery = ""
    @State private var tocDescending = false

    init(source: CayBookSource, book: CayBookMeta, startChapter: Int? = nil) {
        _model = StateObject(wrappedValue: CayReaderModel(source: source, book: book,
                                                          startChapter: startChapter))
    }

    init(legadoBook: OfflineSearchBook, commentSource: CayBookSource?, startChapter: Int? = nil) {
        _model = StateObject(wrappedValue: CayReaderModel(legadoBook: legadoBook,
                                                          commentSource: commentSource,
                                                          startChapter: startChapter))
    }

    private var style: CayStyle { styleStore.style }
    private var theme: CayTheme { CayTheme(style: style) }
    private var emoji: CayEmojiSpec? { model.engine?.emojiSpec }

    private var paragraphs: [CayParagraph] {
        model.content?.paragraphs ?? []
    }

    var body: some View {
        GeometryReader { geo in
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
                    }
                    .padding(.horizontal, style.horizontalInset)
                    .padding(.top, 10)
                    .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden)
                // 孤岛式点击：中间呼出/收起菜单，左/右边缘上一章/下一章
                .simultaneousGesture(
                    SpatialTapGesture().onEnded { value in
                        handleTap(at: value.location, width: geo.size.width)
                    }
                )
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) { topArea }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomArea }
        .overlay {
            if let target = panelTarget { commentOverlay(target) }
        }
        .overlay {
            if showStylePanel {
                CayReaderStylePanel(
                    onClose: { withAnimation(.easeOut(duration: 0.2)) { showStylePanel = false } },
                    onMore: {
                        withAnimation(.easeOut(duration: 0.2)) { showStylePanel = false }
                        showFullSettings = true
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: panelTarget)
        .animation(.easeOut(duration: 0.2), value: showStylePanel)
        .sheet(isPresented: $showTOC) { tocSheet }
        .sheet(isPresented: $showFullSettings) { CayReaderSettingsView() }
        .task { await model.start() }
    }

    @ViewBuilder
    private var topArea: some View {
        if panelTarget == nil && !showStylePanel {
            if showMenu { menuTopBar } else if style.headerEnabled { headerBar }
        }
    }

    @ViewBuilder
    private var bottomArea: some View {
        if panelTarget == nil && !showStylePanel {
            if showMenu {
                menuBottomPanel
            } else if style.footerEnabled {
                statusFooterBar
            }
        }
    }

    @ViewBuilder
    private func commentOverlay(_ target: CayCommentTarget) -> some View {
        if let engine = model.engine, CaySourceBridge.isNumericID(model.book.id),
           CaySourceBridge.isNumericID(currentChapter.id) {
            CayCommentPopupView(engine: engine, book: model.book,
                                chapter: currentChapter, target: target,
                                onClose: { closePanel() })
                .id(target.id + "|" + currentChapter.id)
                .transition(.opacity)
        } else {
            ZStack {
                Color.black.opacity(0.28).ignoresSafeArea()
                    .onTapGesture { closePanel() }
                VStack(spacing: 12) {
                    Text("这个书源没有可用的段评接口").foregroundStyle(theme.text)
                    Button("关闭") { closePanel() }
                        .foregroundStyle(theme.accent)
                }
                .padding(24)
                .background(theme.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .transition(.opacity)
        }
    }

    private func handleTap(at point: CGPoint, width: CGFloat) {
        if panelTarget != nil || showStylePanel { return }
        if showMenu {
            withAnimation(.easeInOut(duration: 0.18)) { showMenu = false }
            return
        }
        let ratio = point.x / max(1, width)
        if ratio < 0.28 {
            if model.index > 0 { Task { await model.previous() } }
        } else if ratio > 0.72 {
            if model.index + 1 < model.chapters.count { Task { await model.next() } }
        } else {
            withAnimation(.easeInOut(duration: 0.18)) { showMenu = true }
        }
    }

    private func openPanel(_ target: CayCommentTarget) {
        withAnimation(.easeOut(duration: 0.2)) { panelTarget = target }
    }

    private func closePanel() {
        withAnimation(.easeOut(duration: 0.2)) { panelTarget = nil }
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
        let base = model.paragraphBase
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
                            openPanel(.paragraph(index: paragraphNumber,
                                                 quote: paragraph.text ?? ""))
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
                            openPanel(.paragraph(index: paragraphNumber,
                                                 quote: paragraph.text ?? ""))
                        }
                    }
                }
            }
            .padding(.bottom, style.paragraphSpacing)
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
                    openPanel(.chapter)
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

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(theme.text)
                    .frame(width: 34, height: 30)
            }
            Text(currentChapter.title)
                .font(.system(size: style.statusFontSize + 2))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showMenu = true }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.text)
                    .frame(width: 34, height: 30)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .background(theme.background)
    }

    private var progressText: String {
        let total = max(1, model.chapters.count)
        let percent = Double(model.index + 1) / Double(total) * 100
        return String(format: "%.2f%% · %@", percent, currentChapter.title)
    }

    private var statusFooterBar: some View {
        HStack(spacing: 8) {
            Text("第 \(model.index + 1)/\(max(1, model.chapters.count)) 章")
                .font(.system(size: style.statusFontSize))
                .foregroundStyle(theme.secondary)
            Spacer(minLength: 4)
            if model.loadingInteractions {
                Text("加载段评…")
                    .font(.system(size: style.statusFontSize))
                    .foregroundStyle(theme.secondary)
            } else {
                Text(progressText)
                    .font(.system(size: style.statusFontSize))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(theme.background)
    }

    private var menuTopBar: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showMenu = false }
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(theme.text)
                    .frame(width: 34, height: 34)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.book.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                Text(currentChapter.title)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                showTOC = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.text)
                    .frame(width: 34, height: 34)
            }
            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    showMenu = false
                    showStylePanel = true
                }
            } label: {
                Image(systemName: "textformat.size")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.text)
                    .frame(width: 34, height: 34)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(theme.background)
    }

    private var chapterProgressBinding: Binding<Double> {
        Binding(
            get: { Double(model.index) },
            set: { value in
                guard !model.chapters.isEmpty else { return }
                let target = max(0, min(model.chapters.count - 1, Int(value.rounded())))
                guard target != model.index else { return }
                Task { await model.loadChapter(target) }
            }
        )
    }

    private var menuBottomPanel: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("\(model.index + 1)")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
                Slider(value: chapterProgressBinding,
                       in: 0...Double(max(0, model.chapters.count - 1)), step: 1)
                    .tint(theme.accent)
                Text("\(max(1, model.chapters.count))")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary)
            }
            HStack(spacing: 12) {
                chapterTurnButton("上一章", "chevron.left", enabled: model.index > 0) {
                    Task { await model.previous() }
                }
                chapterTurnButton("下一章", "chevron.right", enabled: model.index + 1 < model.chapters.count) {
                    Task { await model.next() }
                }
            }
            HStack(spacing: 0) {
                menuButton("目录", "list.bullet", enabled: true) {
                    showMenu = false
                    showTOC = true
                }
                menuButton("本章说", "text.bubble", enabled: true) {
                    showMenu = false
                    openPanel(.chapter)
                }
                menuButton("作者说", "quote.opening", enabled: true) {
                    showMenu = false
                    openPanel(.authorNote)
                }
                menuButton(style.isDark ? "日间" : "夜间", style.isDark ? "sun.max" : "moon", enabled: true) {
                    toggleDayNight()
                }
                menuButton("设置", "textformat", enabled: true) {
                    showMenu = false
                    showStylePanel = true
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(theme.card)
        .overlay(alignment: .top) { Divider().opacity(0.25) }
    }

    private func chapterTurnButton(_ title: String, _ symbol: String, enabled: Bool,
                                   action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { showMenu = false }
            action()
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .foregroundStyle(enabled ? theme.text : theme.secondary.opacity(0.4))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func menuButton(_ title: String, _ symbol: String, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 16))
                Text(title).font(.system(size: 11))
            }
            .foregroundStyle(enabled ? theme.text : theme.secondary.opacity(0.45))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func toggleDayNight() {
        let presets = CayThemePreset.all
        let target: CayThemePreset
        if style.isDark {
            target = presets.first { !$0.isDark } ?? presets[0]
        } else {
            target = presets.first { $0.id == "night" } ?? presets[0]
        }
        var updated = style
        target.apply(to: &updated)
        styleStore.style = updated
    }

    private var filteredChapters: [(offset: Int, element: CayChapterMeta)] {
        let all = Array(model.chapters.enumerated())
        let query = tocQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [(offset: Int, element: CayChapterMeta)] = query.isEmpty
            ? all
            : all.filter { $0.element.title.localizedCaseInsensitiveContains(query) }
        return tocDescending ? filtered.reversed() : filtered
    }

    private var tocSheet: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("共 \(model.chapters.count) 章")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(tocDescending ? "倒序" : "正序") { tocDescending.toggle() }
                            .font(.caption)
                    }
                }
                Section {
                    ForEach(filteredChapters, id: \.offset) { item in
                        Button {
                            showTOC = false
                            Task { await model.loadChapter(item.offset) }
                        } label: {
                            HStack {
                                Text(item.element.title)
                                    .foregroundStyle(item.offset == model.index ? theme.accent : .primary)
                                    .lineLimit(2)
                                Spacer()
                                if item.offset == model.index {
                                    Image(systemName: "checkmark").foregroundStyle(theme.accent)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .searchable(text: $tocQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "章节名")
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showTOC = false }
                }
            }
        }
    }
}
