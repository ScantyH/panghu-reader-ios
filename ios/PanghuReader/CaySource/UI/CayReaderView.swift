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

    // 会话内缓存 + 邻章预取：切章秒开
    private var contentCache: [Int: CayContentResult] = [:]
    private var interactionsCache: [Int: CayChapterInteractions] = [:]
    private var prefetchTask: Task<Void, Never>?
    private var loadToken = UUID()

    // 磁盘缓存：目录 + 已读章节正文（重开秒出）
    private struct CachedChapter: Codable {
        let id: String
        let title: String
        let urlField: String
    }

    private var bookCacheDir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("CayReader/\(sourceId)_\(book.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func tocCacheURL() -> URL { bookCacheDir.appendingPathComponent("toc.json") }
    private func contentCacheURL(_ index: Int) -> URL { bookCacheDir.appendingPathComponent("c\(index).txt") }

    private func loadCachedTOC() -> [CayChapterMeta]? {
        guard let data = try? Data(contentsOf: tocCacheURL()),
              let list = try? JSONDecoder().decode([CachedChapter].self, from: data),
              !list.isEmpty else { return nil }
        return list.map { CayChapterMeta(id: $0.id, title: $0.title, urlField: $0.urlField) }
    }

    private func saveCachedTOC(_ list: [CayChapterMeta]) {
        let simple = list.map { CachedChapter(id: $0.id, title: $0.title, urlField: $0.urlField) }
        if let data = try? JSONEncoder().encode(simple) {
            try? data.write(to: tocCacheURL(), options: .atomic)
        }
    }

    private func loadCachedContent(_ index: Int, title: String) -> CayContentResult? {
        guard let data = try? Data(contentsOf: contentCacheURL(index)),
              let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        return Self.textResult(title: title, text: text)
    }

    private func saveCachedContent(_ result: CayContentResult, index: Int) {
        guard !result.text.isEmpty else { return }
        try? result.text.data(using: .utf8)?.write(to: contentCacheURL(index), options: .atomic)
    }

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

    private func canFetchInteractions(for chapter: CayChapterMeta) -> Bool {
        guard engine != nil else { return false }
        if legado == nil { return true }
        return CaySourceBridge.isNumericID(book.id) && CaySourceBridge.isNumericID(chapter.id)
    }

    func start() async {
        guard chapters.isEmpty else { return }
        if loading { return }
        loading = true
        error = nil
        // 先用磁盘缓存目录，立即渲染当前章；目录随后后台刷新
        if let cachedTOC = loadCachedTOC() {
            chapters = cachedTOC
            if index < 0 || index >= chapters.count { index = 0 }
            loading = false
            await loadChapter(index)
            refreshTOCInBackground()
            return
        }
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
                saveCachedTOC(list)
            }
            if index < 0 || index >= chapters.count { index = 0 }
            await loadChapter(index)
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func refreshTOCInBackground() {
        guard legado == nil, let engine else { return }
        Task { [weak self] in
            guard let list = try? await engine.toc(book: self?.book ?? CayBookMeta(id: "", name: "")),
                  !list.isEmpty, let self else { return }
            if list.count != self.chapters.count || list.first?.id != self.chapters.first?.id {
                self.chapters = list
                self.saveCachedTOC(list)
                if self.index >= list.count { self.index = 0 }
            }
        }
    }

    func loadChapter(_ target: Int) async {
        guard chapters.indices.contains(target) else { return }
        index = target
        defaults.set(target, forKey: progressKey)
        let token = UUID()
        loadToken = token
        prefetchTask?.cancel()
        error = nil
        let chapter = chapters[target]

        if contentCache[target] == nil, let disk = loadCachedContent(target, title: chapter.title) {
            contentCache[target] = disk
        }

        // 命中缓存：正文与段评直接上屏
        if let cached = contentCache[target] {
            content = cached
            loading = false
            interactions = interactionsCache[target] ?? CayChapterInteractions()
            if interactionsCache[target] == nil && canFetchInteractions(for: chapter) {
                loadingInteractions = true
                if let engine {
                    let fetched = await engine.interactions(book: book, chapter: chapter)
                    guard loadToken == token, index == target else { return }
                    interactionsCache[target] = fetched
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                        interactions = fetched
                    }
                }
                loadingInteractions = false
            } else {
                loadingInteractions = false
            }
            schedulePrefetch(after: target)
            return
        }

        loading = true
        // 保留上一章正文直到新章内容到达，避免切章瞬间白屏/骨架闪烁
        do {
            let result: CayContentResult
            if let legado {
                let raw = try await legado.content(index: target, convert: nil)
                result = Self.textResult(title: chapter.title, text: raw)
            } else if let engine {
                result = try await engine.content(book: book, chapter: chapter)
            } else {
                throw CaySourceError.missingField("content")
            }
            guard loadToken == token, index == target else { return }
            contentCache[target] = result
            saveCachedContent(result, index: target)
            withAnimation(.easeOut(duration: 0.2)) {
                content = result                   // 先正文
            }
            loading = false
            if canFetchInteractions(for: chapter), let engine {
                loadingInteractions = true
                let fetched = await engine.interactions(book: book, chapter: chapter)
                guard loadToken == token, index == target else { return }
                interactionsCache[target] = fetched
                withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                    interactions = fetched         // 后段评/热评/本章说/作者说（丝滑展开）
                }
            }
            loadingInteractions = false
            schedulePrefetch(after: target)
        } catch {
            guard loadToken == token, index == target else { return }
            self.error = error.localizedDescription
            loading = false
            loadingInteractions = false
        }
    }

    /// 当前章上屏后，后台预取下一章（Cay 引擎模式；Legado 的 WebView 运行时并发不友好，不预取）。
    private func schedulePrefetch(after target: Int) {
        guard legado == nil, let engine else { return }
        let next = target + 1
        guard chapters.indices.contains(next), contentCache[next] == nil else { return }
        let chapter = chapters[next]
        let bookRef = book
        let wantInteractions = canFetchInteractions(for: chapter)
        prefetchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            guard let result = try? await engine.content(book: bookRef, chapter: chapter) else { return }
            guard !Task.isCancelled else { return }
            self?.contentCache[next] = result
            self?.saveCachedContent(result, index: next)
            if wantInteractions {
                let fetched = await engine.interactions(book: bookRef, chapter: chapter)
                guard !Task.isCancelled else { return }
                self?.interactionsCache[next] = fetched
            }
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

private struct CayTapBlockerPreferenceKey: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

private struct CayTapBlocker: ViewModifier {
    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear.preference(key: CayTapBlockerPreferenceKey.self,
                                       value: [proxy.frame(in: .named("cayReader"))])
            }
        )
    }
}

extension View {
    /// 把交互控件（气泡/热评卡/按钮）登记为点击屏蔽区，避免被阅读页的点击分区手势误判。
    func cayTapBlocker() -> some View { modifier(CayTapBlocker()) }
}

private struct CayScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var contentHeight: CGFloat = 0
    var viewportHeight: CGFloat = 0
}

struct CayReaderView: View {
    @ObservedObject private var styleStore = CayStyleStore.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: CayReaderModel
    /// 单一弹层状态：同一时刻只会有一个菜单/设置/段评面板/目录，杜绝叠层错乱。
    private enum ReaderOverlay: Equatable {
        case menu
        case style
        case comments(CayCommentTarget)
        case toc
        case fullSettings
    }
    @State private var overlay: ReaderOverlay?
    @State private var tocQuery = ""
    @State private var tocDescending = false
    @State private var sliderIndex: Double?
    @State private var loadingPulse = false
    @State private var scrollMetrics = CayScrollMetrics()
    @State private var blockedTapFrames: [CGRect] = []
    @State private var exitDragX: CGFloat = 0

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

    private var bubbleAccentColor: Color {
        theme.isDark
            ? Color(red: 1.0, green: 0.48, blue: 0.42)
            : Color(red: 0.949, green: 0.365, blue: 0.271)
    }

    private func toggleMenuFromBodyTap() {
        if overlay == .menu {
            withAnimation(.easeInOut(duration: 0.18)) { overlay = nil }
        } else if overlay == nil {
            withAnimation(.easeInOut(duration: 0.18)) { overlay = .menu }
        }
    }

    private var paragraphs: [CayParagraph] {
        model.content?.paragraphs ?? []
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                theme.background.ignoresSafeArea()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.clear.frame(height: 0).id("cayTop")
                            header
                            if let error = model.error, model.content != nil {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                    Text(error).lineLimit(2)
                                    Button("重试") { Task { await model.loadChapter(model.index) } }
                                        .font(.system(size: 12, weight: .medium))
                                }
                                .font(.system(size: 12))
                                .foregroundStyle(.orange)
                                .padding(.vertical, 6)
                                .cayTapBlocker()
                            }
                            if model.loading && model.content == nil {
                                loadingView
                            } else if let error = model.error, model.content == nil {
                                errorView(error)
                            } else {
                                chapterBody
                            }
                        }
                        .padding(.horizontal, style.horizontalInset)
                        .padding(.top, 6)
                        .padding(.bottom, 32)
                    }
                    .scrollIndicators(.hidden)
                    .onScrollGeometryChange(for: CayScrollMetrics.self) { scroll in
                        CayScrollMetrics(offset: scroll.contentOffset.y,
                                         contentHeight: scroll.contentSize.height,
                                         viewportHeight: scroll.containerSize.height)
                    } action: { _, newValue in
                        scrollMetrics = newValue
                    }
                    .onChange(of: model.index) { _, _ in
                        scrollMetrics = CayScrollMetrics()
                        proxy.scrollTo("cayTop", anchor: .top)
                    }
                    // 起点式点击：中间呼出/收起菜单，左/右边缘上一章/下一章（交互控件由 cayTapBlocker 屏蔽）
                    .simultaneousGesture(
                        SpatialTapGesture(coordinateSpace: .named("cayReader")).onEnded { value in
                            handleTap(at: value.location, width: geo.size.width)
                        }
                    )
                }
                .offset(x: exitDragX * 0.35)
                // 左缘右滑退出阅读（拖动跟手，超过阈值 dismiss）
                Color.clear
                    .frame(width: 24)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .gesture(
                        DragGesture(minimumDistance: 15, coordinateSpace: .global)
                            .onChanged { value in
                                guard overlay == nil,
                                      value.translation.width > 0,
                                      abs(value.translation.height) < 90 else { return }
                                exitDragX = min(160, value.translation.width)
                            }
                            .onEnded { value in
                                let shouldExit = exitDragX > 70 || value.predictedEndTranslation.width > 160
                                if shouldExit, overlay == nil {
                                    dismiss()
                                } else {
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                        exitDragX = 0
                                    }
                                }
                            }
                    )
            }
            .coordinateSpace(name: "cayReader")
            .onPreferenceChange(CayTapBlockerPreferenceKey.self) { blockedTapFrames = $0 }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        .safeAreaInset(edge: .top, spacing: 0) { topArea }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomArea }
        .overlay {
            switch overlay {
            case .comments(let target):
                commentOverlay(target)
            case .style:
                CayReaderStylePanel(
                    onClose: { closeOverlay() },
                    onMore: {
                        withAnimation(.easeOut(duration: 0.2)) { overlay = .fullSettings }
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            default:
                EmptyView()
            }
        }
        .animation(.easeOut(duration: 0.2), value: overlay)
        .sheet(isPresented: Binding(
            get: { overlay == .toc },
            set: { shown in if !shown, overlay == .toc { overlay = nil } }
        )) { tocSheet }
        .sheet(isPresented: Binding(
            get: { overlay == .fullSettings },
            set: { shown in if !shown, overlay == .fullSettings { overlay = nil } }
        )) { CayReaderSettingsView() }
        .task { await model.start() }
    }

    @ViewBuilder
    private var topArea: some View {
        if overlay == nil {
            if style.headerEnabled { headerBar }
        } else if overlay == .menu {
            menuTopBar
        }
    }

    @ViewBuilder
    private var bottomArea: some View {
        if overlay == nil {
            if style.footerEnabled { statusFooterBar }
        } else if overlay == .menu {
            menuBottomPanel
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
        if overlay != nil && overlay != .menu { return }
        if overlay == .menu {
            withAnimation(.easeInOut(duration: 0.18)) { overlay = nil }
            return
        }
        // 点在气泡/热评卡/按钮等交互控件上时不触发分区手势
        if blockedTapFrames.contains(where: { $0.insetBy(dx: -6, dy: -6).contains(point) }) { return }
        let ratio = point.x / max(1, width)
        if ratio < 0.28 {
            if model.index > 0 { Task { await model.previous() } }
        } else if ratio > 0.72 {
            if model.index + 1 < model.chapters.count { Task { await model.next() } }
        } else {
            withAnimation(.easeInOut(duration: 0.18)) { overlay = .menu }
        }
    }

    private func openPanel(_ target: CayCommentTarget) {
        withAnimation(.easeOut(duration: 0.2)) { overlay = .comments(target) }
    }

    private func closePanel() {
        withAnimation(.easeOut(duration: 0.2)) { overlay = nil }
    }

    private func closeOverlay() {
        withAnimation(.easeOut(duration: 0.2)) { overlay = nil }
    }

    private var currentChapter: CayChapterMeta {
        if model.chapters.indices.contains(model.index) { return model.chapters[model.index] }
        return CayChapterMeta(id: "", title: model.book.name)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(currentChapter.title)
                    .font(.system(size: style.fontSize + 7, weight: .bold))
                    .foregroundStyle(theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let titleParagraph = model.interactions.titleParagraph,
                   let count = model.interactions.paragraphCounts.first(where: { $0.paragraph == titleParagraph }),
                   count.count > 0 {
                    CayParagraphBubbleView(count: count.count, theme: theme) {
                        openPanel(.paragraph(index: titleParagraph, quote: currentChapter.title))
                    }
                    .cayTapBlocker()
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
            }
            HStack(spacing: 6) {
                if !model.book.name.isEmpty {
                    Text(model.book.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.accent)
                }
                if !model.book.author.isEmpty {
                    Text("·").font(.system(size: 12)).foregroundStyle(theme.secondary.opacity(0.7))
                    Text(model.book.author)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                }
                Spacer(minLength: 4)
            }
            Rectangle()
                .fill(LinearGradient(
                    colors: [theme.accent.opacity(0.45), theme.secondary.opacity(0.15), .clear],
                    startPoint: .leading, endPoint: .trailing))
                .frame(height: 1)
                .padding(.top, 4)
        }
        .padding(.bottom, 18)
    }

    private var loadingView: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<6, id: \.self) { row in
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(theme.card)
                    .frame(height: 15)
                    .frame(maxWidth: row % 3 == 2 ? 210 : .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 22)
        .opacity(loadingPulse ? 0.45 : 0.95)
        .animation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true), value: loadingPulse)
        .onAppear { loadingPulse = true }
        .onDisappear { loadingPulse = false }
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text(message).font(.system(size: 14)).foregroundStyle(.red)
            Button("重试") { Task { await model.loadChapter(model.index) } }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 50)
    }

    private static func indented(_ text: String, style: CayStyle) -> String {
        guard style.firstLineIndent else { return text }
        if text.hasPrefix("　") || text.hasPrefix(" ") || text.hasPrefix("\t") { return text }
        return "　　" + text
    }

    private var chapterFraction: Double {
        let scrollable = max(1, scrollMetrics.contentHeight - scrollMetrics.viewportHeight)
        let offset = min(max(0, scrollMetrics.offset), scrollable)
        return Double(offset / scrollable)
    }

    private var overallFraction: Double {
        let total = max(1, model.chapters.count)
        return min(1, max(0, (Double(model.index) + chapterFraction) / Double(total)))
    }

    @ViewBuilder
    private var chapterBody: some View {
        let base = model.paragraphBase
        if let titleParagraph = model.interactions.titleParagraph,
           let titleHot = model.interactions.hotComments.first(where: { $0.paragraph == titleParagraph }) {
            CayHotCommentCardView(
                hot: titleHot, style: style.hotStyle, lines: style.hotLines,
                fontSize: style.hotFontSize, showsAvatar: style.hotShowsAvatar,
                theme: theme, emoji: emoji,
                onTap: { openPanel(.paragraph(index: titleParagraph, quote: "")) }
            )
            .cayTapBlocker()
            .padding(.bottom, 12)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
        ForEach(Array(paragraphs.enumerated()), id: \.offset) { offset, paragraph in
            let paragraphNumber = base + offset
            VStack(alignment: .leading, spacing: 6) {
                if let text = paragraph.text, !text.isEmpty {
                    CayParagraphTextView(
                        text: Self.indented(text, style: style),
                        commentCount: model.interactions.paragraphCounts
                            .first(where: { $0.paragraph == paragraphNumber })?.count ?? 0,
                        fontSize: CGFloat(style.fontSize),
                        lineSpacingFactor: CGFloat(style.lineSpacing),
                        kerning: CGFloat(style.letterSpacing),
                        textColor: UIColor(theme.text),
                        accentColor: UIColor(bubbleAccentColor),
                        backgroundColor: UIColor(theme.background),
                        onBubbleTap: {
                            openPanel(.paragraph(index: paragraphNumber,
                                                 quote: paragraph.text ?? ""))
                        },
                        onBodyTap: { toggleMenuFromBodyTap() }
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cayTapBlocker()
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
                // 热评卡片（只按段号精确匹配，避免 0 基 offset 串段）
                if let hot = model.interactions.hotComments.first(where: { $0.paragraph == paragraphNumber }) {
                    CayHotCommentCardView(
                        hot: hot, style: style.hotStyle, lines: style.hotLines,
                        fontSize: style.hotFontSize, showsAvatar: style.hotShowsAvatar,
                        theme: theme, emoji: emoji,
                        onTap: {
                            openPanel(.paragraph(index: paragraphNumber,
                                                 quote: paragraph.text ?? ""))
                        }
                    )
                    .cayTapBlocker()
                    .padding(.top, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.bottom, style.paragraphSpacing)
        }
        chapterEnd
    }

    private var chapterEndMark: some View {
        HStack(spacing: 10) {
            Rectangle().fill(theme.secondary.opacity(0.18)).frame(height: 1)
            Text("本章完")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.secondary.opacity(0.85))
            Rectangle().fill(theme.secondary.opacity(0.18)).frame(height: 1)
        }
        .padding(.top, 18)
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private var chapterEnd: some View {
        chapterEndMark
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
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
        }
        if style.chapterStyle != .hidden, let page = model.interactions.chapterComments,
           !page.comments.isEmpty {
            chapterCommentsPreview(page)
                .cayTapBlocker()
                .padding(.top, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
        }
        chapterTurnFooter
            .padding(.top, 18)
            .padding(.bottom, 6)
    }

    private var chapterTurnFooter: some View {
        let hasNext = model.index + 1 < model.chapters.count
        return Button {
            guard hasNext else { return }
            Task { await model.next() }
        } label: {
            HStack(spacing: 6) {
                Text(hasNext ? "下一章" : "已是最后一章")
                    .font(.system(size: 15, weight: .semibold))
                if hasNext {
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                }
            }
            .foregroundStyle(hasNext ? theme.accent : theme.secondary.opacity(0.6))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(theme.accent.opacity(hasNext ? 0.28 : 0), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .disabled(!hasNext)
        .cayTapBlocker()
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
            Text(model.book.name.isEmpty ? currentChapter.title : "\(model.book.name) · \(currentChapter.title)")
                .font(.system(size: style.statusFontSize + 2))
                .foregroundStyle(theme.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { overlay = .menu }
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
        .overlay(alignment: .bottom) { Divider().opacity(0.12) }
    }

    private var statusFooterBar: some View {
        VStack(spacing: 0) {
            GeometryReader { bar in
                ZStack(alignment: .leading) {
                    Rectangle().fill(theme.secondary.opacity(0.12))
                    Rectangle().fill(theme.accent.opacity(0.7))
                        .frame(width: max(2, bar.size.width * overallFraction))
                }
            }
            .frame(height: 2)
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
                    Text(String(format: "本章 %.1f%% · 全书 %.2f%%", chapterFraction * 100, overallFraction * 100))
                        .font(.system(size: style.statusFontSize))
                        .monospacedDigit()
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .background(theme.background)
        .overlay(alignment: .top) { Divider().opacity(0.12) }
    }

    private var menuTopBar: some View {
        HStack(spacing: 12) {
            Button {
                overlay = nil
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
                overlay = .toc
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.text)
                    .frame(width: 34, height: 34)
            }
            Button {
                overlay = .style
            } label: {
                Text("Aa")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .frame(width: 34, height: 34)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(theme.background)
    }

    private var chapterSlider: some View {
        HStack(spacing: 10) {
            Text("\(model.index + 1)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.secondary)
                .frame(minWidth: 26, alignment: .trailing)
            Slider(
                value: Binding(
                    get: { sliderIndex ?? Double(model.index) },
                    set: { sliderIndex = $0 }
                ),
                in: 0...Double(max(1, model.chapters.count - 1)),
                step: 1,
                onEditingChanged: { editing in
                    guard !editing else { return }
                    let target = Int((sliderIndex ?? Double(model.index)).rounded())
                    sliderIndex = nil
                    guard !model.chapters.isEmpty else { return }
                    let clamped = max(0, min(model.chapters.count - 1, target))
                    if clamped != model.index {
                        Task { await model.loadChapter(clamped) }
                    }
                }
            )
            .tint(theme.accent)
            Text("\(max(1, model.chapters.count))")
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
                .frame(minWidth: 34, alignment: .leading)
        }
    }

    private var menuBottomPanel: some View {
        VStack(spacing: 14) {
            Capsule()
                .fill(theme.secondary.opacity(0.3))
                .frame(width: 36, height: 4)
                .padding(.top, -2)
            if model.chapters.count > 1 { chapterSlider }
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
                    overlay = .toc
                }
                menuButton("本章说", "text.bubble", enabled: true) {
                    openPanel(.chapter)
                }
                menuButton("作者说", "quote.opening", enabled: true) {
                    openPanel(.authorNote)
                }
                menuButton(style.isDark ? "日间" : "夜间", style.isDark ? "sun.max" : "moon", enabled: true) {
                    toggleDayNight()
                }
                menuButton("设置", "textformat", enabled: true) {
                    overlay = .style
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20, style: .continuous)
                .fill(theme.card)
                .shadow(color: Color.black.opacity(style.isDark ? 0.55 : 0.14), radius: 18, y: -4)
        )
    }

    private func chapterTurnButton(_ title: String, _ symbol: String, enabled: Bool,
                                   action: @escaping () -> Void) -> some View {
        Button {
            overlay = nil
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
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 40, height: 40)
                    .background(theme.background.opacity(0.92), in: Circle())
                Text(title).font(.system(size: 11, weight: .medium))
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
                            overlay = nil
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
                    Button("关闭") { overlay = nil }
                }
            }
        }
    }
}
