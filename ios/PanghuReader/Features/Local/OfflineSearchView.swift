import SwiftUI
import WebKit
import UIKit

// MARK: - 本地书源搜索

struct OfflineSearchView: View {
    @ObservedObject private var store = OfflineSourceStore.shared
    @ObservedObject private var library = LocalLibrary.shared
    @State private var keyword = ""
    @State private var searching = false
    @State private var results: [OfflineSearchBook] = []
    @State private var errors: [String] = []
    @State private var message: String?
    @State private var opening: OfflineSearchBook?
    @AppStorage("local.search.selectedSources") private var selectedSourceRaw = ""
    @State private var showSourcePicker = false
    @State private var showSourcesSheet = false
    @State private var autoSearchTask: Task<Void, Never>?
    @State private var keySource: OfflineSource?
    @State private var localDetail: LocalBook?
    private let initialSourceID: String?

    init(initialSourceID: String? = nil) {
        self.initialSourceID = initialSourceID
    }

    var body: some View {
        NavigationStack {
            Group {
                if searching && results.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在通过本地书源搜索…").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(.secondary)
                        Text(store.executableSources.isEmpty ? "还没有可离线运行的书源" : "输入书名开始搜索")
                            .font(.headline)
                        Text(store.executableSources.isEmpty
                             ? "先到「我的 → 本地书源与订阅」导入书源；WebView 源和规则源都支持离线运行。"
                             : "会依次使用已启用的书源搜索，速度取决于书源本身。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                        Text("已启用 \(store.enabledSources.count) 个 · 可执行 \(store.executableSources.count) 个")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        if !localMatches.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("本地书架").font(.caption.weight(.semibold))
                                ForEach(localMatches) { book in
                                    Button {
                                        localDetail = book
                                    } label: {
                                        HStack {
                                            Text(book.title).font(.subheadline).lineLimit(1)
                                            Spacer()
                                            Text("\(book.chapters.count) 章").font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 24)
                        }
                        if let keyless = keylessSource {
                            Button {
                                keySource = keyless
                            } label: {
                                Label("\(keyless.name) 需要密钥，点此填写", systemImage: "key.fill")
                                    .font(.caption)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.bordered)
                        }
                        if !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                runSearch()
                            } label: {
                                Label("搜索", systemImage: "magnifyingglass")
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 9)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        if !errors.isEmpty {
                            Text(errors.prefix(3).joined(separator: "\n"))
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(results) { book in
                            Button {
                                opening = book
                            } label: {
                                HStack(spacing: 12) {
                                    OfflineCoverImage(
                                        urlString: book.coverUrl,
                                        referer: book.referer,
                                        name: book.name
                                    )
                                    .frame(width: 46, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))

                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 5) {
                                            Text(book.name).font(.subheadline.weight(.medium)).lineLimit(2)
                                            if book.mediaType == 1 {
                                                Text("音频").font(.system(size: 10)).foregroundStyle(.orange)
                                            } else if book.mediaType == 2 {
                                                Text("漫画").font(.system(size: 10)).foregroundStyle(.orange)
                                            }
                                        }
                                        Text(book.author.isEmpty ? book.sourceName : "\(book.author) · \(book.sourceName)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        if !book.lastChapter.isEmpty {
                                            Text("最新：\(book.lastChapter)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        if !errors.isEmpty {
                            Section("部分书源失败") {
                                ForEach(errors.prefix(5), id: \.self) { error in
                                    Text(error).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if searching {
                            Section {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("正在并行搜索其他书源…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("停止") {
                                        store.cancelSearch()
                                        searching = false
                                    }
                                    .font(.caption)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("发现")
            .searchable(text: $keyword, prompt: "搜索书名或作者")
            .onSubmit(of: .search) {
                runSearch()
            }
            .onChange(of: keyword) { _, value in
                autoSearchTask?.cancel()
                let word = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !word.isEmpty, !searching else { return }
                autoSearchTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    guard !Task.isCancelled else { return }
                    runSearch()
                }
            }
            .onDisappear {
                autoSearchTask?.cancel()
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showSourcesSheet = true
                    } label: {
                        Image(systemName: "shippingbox")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showSourcePicker = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if searching {
                        Button("停止") {
                            store.cancelSearch()
                            searching = false
                        }
                    } else {
                        Button {
                            runSearch()
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .task {
                if let initialSourceID, !initialSourceID.isEmpty {
                    selectedSourceRaw = initialSourceID
                }
                // 记住的书源如果被删除，自动从选择里移除。
                let alive = Set(store.executableSources.map(\.bookSourceUrl))
                let saved = selectedSourceRaw.split(separator: "\n").map(String.init)
                let filtered = saved.filter { alive.contains($0) }
                if filtered != saved { selectedSourceRaw = filtered.joined(separator: "\n") }
            }
            .sheet(item: $localDetail) { book in
                NavigationStack { LocalBookDetailView(book: book) }
            }
            .sheet(item: $keySource, onDismiss: { runSearch() }) { source in
                OfflineSourceVarsView(source: source)
            }
            .sheet(isPresented: $showSourcesSheet) {
                LocalDiscoverSourcesView()
            }
            .sheet(isPresented: $showSourcePicker) {
                LocalSearchSourcePicker(sources: store.executableSources, selectedRaw: $selectedSourceRaw)
            }
            .fullScreenCover(item: $opening) { book in
                BookOpeningView(coverURL: URL(string: book.coverUrl), title: book.name) {
                    if book.mediaType != 0 {
                        LocalMediaBrowserView(book: book)
                    } else {
                        WebBookReaderView(book: book)
                    }
                }
            }
            .alert("提示", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("好") { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
    }

    private var localMatches: [LocalBook] {
        let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        return library.books.filter {
            $0.title.localizedCaseInsensitiveContains(key) || $0.author.localizedCaseInsensitiveContains(key)
        }
    }

    private var keylessSource: OfflineSource? {
        store.executableSources.first {
            $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
        }
    }

    private var scopeGroups: [String] {
        Array(Set(store.executableSources.map { $0.group.isEmpty ? "__none__" : $0.group }))
            .sorted { scopeLabel($0).localizedStandardCompare(scopeLabel($1)) == .orderedAscending }
    }

    private func scopeLabel(_ value: String) -> String {
        value == "__none__" ? "未分组" : value
    }

    private func runSearch() {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !searching else { return }
        if store.enabledSources.isEmpty, !store.executableSources.isEmpty {
            store.enableAllExecutable()
        }
        guard !store.executableSources.isEmpty else {
            message = "没有可执行的本地书源，请先在「书源与订阅」导入并启用"
            return
        }
        if let keyless = keylessSource {
            keySource = keyless
            message = "《\(keyless.name)》需要密钥，填写后会自动重新搜索"
            return
        }
        let alive = Set(store.executableSources.map(\.bookSourceUrl))
        let chosen = selectedSourceRaw.split(separator: "\n").map(String.init).filter { alive.contains($0) }
        if chosen.count != selectedSourceRaw.split(separator: "\n").count {
            selectedSourceRaw = chosen.joined(separator: "\n")
        }
        searching = true
        errors = []
        results = []
        store.searchStreaming(
            word,
            group: nil,
            sourceID: nil,
            sourceIDs: chosen,
            concurrency: 4,
            onBooks: { books in
                guard searching else { return }
                append(books)
            },
            onError: { message in
                guard searching else { return }
                errors.append(message)
            },
            onEnd: {
                guard searching else { return }
                searching = false
                if results.isEmpty, let first = errors.first {
                    message = first
                }
            }
        )
    }

    private func append(_ books: [OfflineSearchBook]) {
        var seen = Set(results.map(\.id))
        for book in books where !seen.contains(book.id) {
            seen.insert(book.id)
            results.append(book)
        }
    }
}

// MARK: - 离线书源阅读器

struct WebBookReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = OfflineSourceStore.shared
    @ObservedObject private var replaceStore = LocalReplaceRulesStore.shared

    let book: OfflineSearchBook

    @State private var chapters: [OfflineChapter] = []
    @State private var index = 0
    @State private var text = ""
    @State private var loadingChapters = true
    @State private var loadingContent = false
    @State private var error: String?
    @State private var showTOC = false
    @State private var showAppearance = false
    @State private var cache: [Int: String] = [:]
    @State private var notice: String?
    @State private var dpMarkers: [LocalDpMarker] = []
    @State private var dpTarget: LocalDpMarker?

    @AppStorage("reader.fontSize") private var fontSize = 19.0
    @AppStorage("reader.lineHeight") private var lineHeight = 1.9
    @AppStorage("reader.theme") private var themeRaw = "paper"
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = 0.85
    @AppStorage("reader.letterSpacing") private var letterSpacing = 0.0
    @AppStorage("reader.horizontalPadding") private var horizontalPadding = 8.0
    @AppStorage("reader.leftPadding") private var leftPadding = 8.0
    @AppStorage("reader.rightPadding") private var rightPadding = 8.0
    @AppStorage("reader.topPadding") private var topPadding = 0.0
    @AppStorage("reader.bottomPadding") private var bottomPadding = 0.0
    @AppStorage("reader.firstLineIndent") private var firstLineIndent = 2.0
    @AppStorage("reader.textAlignment") private var textAlignment = "leading"
    @AppStorage("reader.turnMode") private var turnMode = "curl"

    private var theme: ReaderTheme {
        if themeRaw == "auto" {
            return colorScheme == .dark ? .dark : .paper
        }
        return ReaderTheme(rawValue: themeRaw) ?? .paper
    }

    private var paragraphs: [String] {
        text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { replaceStore.apply($0) }
    }

    private var progressKey: String { "offline.progress.\(book.bookUrl)" }

    var body: some View {
        ZStack(alignment: .top) {
            themeBackground
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: max(0, fontSize * paragraphSpacing)) {
                        if chapters.indices.contains(index) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(chapters[index].title)
                                    .font(.system(size: fontSize * 1.3, weight: .bold))
                                    .foregroundStyle(theme.text)
                                if let marker = dpMarkers.first(where: { $0.paragraph == -1 }) {
                                    dpBubble(marker)
                                }
                            }
                            .padding(.top, 76)
                            .padding(.bottom, 6)
                            .id("title")
                        }
                        if loadingContent {
                            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40)
                        } else if let error {
                            ErrorState(message: error) { Task { await loadContent(index, force: true) } }
                        } else {
                            ForEach(Array(paragraphs.enumerated()), id: \.offset) { offset, paragraph in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(paragraph)
                                        .font(.system(size: fontSize))
                                        .lineSpacing(max(0, fontSize * (lineHeight - 1)))
                                        .tracking(letterSpacing)
                                        .foregroundStyle(theme.text)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if let marker = dpMarkers.first(where: { $0.paragraph == offset }) {
                                        dpBubble(marker)
                                    }
                                }
                            }
                            if paragraphs.isEmpty, !loadingContent {
                                Text("这一章没有返回正文").font(.footnote).foregroundStyle(.secondary)
                            }
                            Button {
                                Task { await jump(index + 1) }
                            } label: {
                                Text(index + 1 < chapters.count ? "下一章 →" : "已是最后一章")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(theme.text.opacity(0.7))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 34)
                            }
                            .disabled(index + 1 >= chapters.count)
                        }
                    }
                    .padding(.leading, leftPadding)
                    .padding(.trailing, rightPadding)
                    .padding(.top, topPadding)
                    .padding(.bottom, bottomPadding)
                    .padding(.bottom, 120)
                }
                .onChange(of: index) { _ in
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo("title", anchor: .top)
                    }
                }
            }
            topBar
                .frame(maxHeight: .infinity, alignment: .top)
            bottomBar
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showTOC) {
            NavigationStack {
                List(chapters) { chapter in
                    Button {
                        showTOC = false
                        Task { await jump(chapter.index) }
                    } label: {
                        HStack {
                            Text(chapter.title).font(.subheadline).lineLimit(1)
                            Spacer()
                            if chapter.index == index { Image(systemName: "checkmark").font(.caption) }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .toolbarBackground(.hidden, for: .navigationBar)
                .background {
                    Rectangle().fill(.clear)
                        .glassEffect(.regular, in: .rect(cornerRadius: 0))
                        .ignoresSafeArea()
                }
                .navigationTitle("目录 · \(chapters.count) 章")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("完成") { showTOC = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $dpTarget) { marker in
            LocalDpPanelView(url: marker.url, theme: theme)
                .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showAppearance) {
            ReaderDisplayPanel(
                fontSize: $fontSize,
                lineHeight: $lineHeight,
                paragraphSpacing: $paragraphSpacing,
                letterSpacing: $letterSpacing,
                firstLineIndent: $firstLineIndent,
                textAlignment: $textAlignment,
                themeRaw: $themeRaw,
                turnMode: $turnMode,
                leftPadding: $leftPadding,
                rightPadding: $rightPadding,
                topPadding: $topPadding,
                bottomPadding: $bottomPadding,
                titleScale: .constant(1.3),
                fontName: .constant(""),
                convertMode: .constant(""),
                showChapterHUD: .constant(true),
                chapterHUDAlign: .constant("leading"),
                showPageHUD: .constant(true),
                pageHUDAlign: .constant("leading"),
                showPercentHUD: .constant(true),
                percentHUDAlign: .constant("trailing"),
                onApply: {},
                showsTypographyExtras: false
            )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.clear)
                .preferredColorScheme(.dark)
        }
        .alert("提示", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("好") { notice = nil }
        } message: {
            Text(notice ?? "")
        }
        .task { await loadChapters() }
    }

    @ViewBuilder
    private var themeBackground: some View {
        if let name = theme.backgroundImage {
            GeometryReader { geometry in
                Image(name)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            }
            .ignoresSafeArea()
        } else {
            theme.background.ignoresSafeArea()
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left").font(.headline).frame(width: 38, height: 38)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(book.name).font(.footnote.weight(.semibold)).lineLimit(1)
                Text(chapters.isEmpty ? book.sourceName : "\(chapters[index].title) · \(index + 1)/\(chapters.count)")
                    .font(.caption2)
                    .opacity(0.6)
                    .lineLimit(1)
            }
            Spacer()
            Text("离线").font(.caption2).opacity(0.55)
        }
        .foregroundStyle(theme.text)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .panghuGlass(cornerRadius: 18)
        .padding(.horizontal, 10)
    }

    private var bottomBar: some View {
        HStack {
            Button("上一章") { Task { await jump(index - 1) } }
                .disabled(index <= 0)
            Spacer()
            Button { showTOC = true } label: { Label("目录", systemImage: "list.bullet") }
            Spacer()
            Button { showAppearance = true } label: { Label("外观", systemImage: "circle.lefthalf.filled") }
            Spacer()
            Button("下一章") { Task { await jump(index + 1) } }
                .disabled(chapters.isEmpty || index + 1 >= chapters.count)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(theme.text)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .panghuGlass(cornerRadius: 18)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func dpBubble(_ marker: LocalDpMarker) -> some View {
        Button {
            dpTarget = marker
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "text.bubble")
                Text("\(marker.count)")
            }
            .font(.caption2)
            .foregroundStyle(theme.text.opacity(0.65))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(theme.text.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func loadChapters() async {
        guard chapters.isEmpty else { return }
        loadingChapters = true
        error = nil
        do {
            let runtime = try await store.runtime(forBook: book)
            chapters = try await store.chapters(for: book, runtime: runtime)
            guard !chapters.isEmpty else {
                error = "书源没有返回目录"
                loadingChapters = false
                return
            }
            let saved = UserDefaults.standard.integer(forKey: progressKey)
            index = min(max(0, saved), chapters.count - 1)
            await loadContent(index)
        } catch {
            self.error = error.localizedDescription
        }
        loadingChapters = false
    }

    private func jump(_ target: Int) async {
        guard chapters.indices.contains(target) else { return }
        index = target
        await loadContent(target)
    }

    private func loadContent(_ target: Int, force: Bool = false) async {
        guard chapters.indices.contains(target) else { return }
        if !force {
            let cached = cache[target] ?? ReaderCache.loadChapter(bookUrl: book.bookUrl, index: target)?.text
            if let cached {
                cache[target] = cached
                let parsed = LocalDpParser.parse(cached)
                text = parsed.text
                dpMarkers = parsed.markers
                UserDefaults.standard.set(target, forKey: progressKey)
                return
            }
        }
        loadingContent = true
        error = nil
        do {
            let runtime = try await store.runtime(forBook: book)
            let content = try await runtime.content(chapterUrl: chapters[target].url)
            cache[target] = content
            ReaderCache.saveChapter(
                bookUrl: book.bookUrl,
                index: target,
                title: chapters[target].title,
                text: content
            )
            let parsed = LocalDpParser.parse(content)
            text = parsed.text
            dpMarkers = parsed.markers
            UserDefaults.standard.set(target, forKey: progressKey)
        } catch {
            self.error = error.localizedDescription
        }
        loadingContent = false
    }
}

/// 本地书源段评：直接打开源里的 qddp/段评网页，并套用阅读主题的深浅色。
struct LocalDpPanelView: View {
    let url: String
    let theme: ReaderTheme
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ZStack {
                (theme.isDark ? Color(red: 0.06, green: 0.06, blue: 0.07) : Color(uiColor: .systemBackground))
                    .ignoresSafeArea()
                if let error {
                    ErrorState(message: error) {}
                } else {
                    LocalDpWebView(url: url, dark: theme.isDark) { result in
                        loading = false
                        if let result { error = result }
                    }
                    if loading { ProgressView().tint(theme.text.opacity(0.5)) }
                }
            }
            .navigationTitle("段评 · 本章说")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct LocalDpWebView: UIViewRepresentable {
    let url: String
    let dark: Bool
    let onFinish: (String?) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let userScript = WKUserScript(
            source: dark ? "document.documentElement.style.colorScheme='dark';document.documentElement.style.background='#111';document.body.style.background='#111';document.body.style.color='#ddd';" : "document.documentElement.style.colorScheme='light';",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(userScript)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.overrideUserInterfaceStyle = dark ? .dark : .light
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        if let target = URL(string: url) {
            webView.load(URLRequest(url: target))
        } else {
            onFinish("段评地址无效")
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onFinish: (String?) -> Void
        init(onFinish: @escaping (String?) -> Void) { self.onFinish = onFinish }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish(nil) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { onFinish(error.localizedDescription) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { onFinish(error.localizedDescription) }
    }
}

private final class OfflineCoverCache {
    static let shared = NSCache<NSString, UIImage>()
}

/// 离线书源封面：补 Referer 后再下载，避免部分源图床 403。
private struct OfflineCoverImage: View {
    let urlString: String
    let referer: String
    let name: String

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .overlay(
                        Text(String(name.prefix(2)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    )
            }
        }
        .task(id: "\(urlString)|\(referer)") {
            await load()
        }
    }

    private func load() async {
        guard let url = URL(string: urlString), !urlString.isEmpty else { return }
        let key = "\(urlString)|\(referer)" as NSString
        if let cached = OfflineCoverCache.shared.object(forKey: key) {
            image = cached
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if !referer.isEmpty {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = UIImage(data: data) else { return }
        OfflineCoverCache.shared.setObject(decoded, forKey: key)
        image = decoded
    }
}
