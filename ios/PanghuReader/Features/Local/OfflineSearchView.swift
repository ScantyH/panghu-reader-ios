import SwiftUI
import WebKit
import UIKit
import AVFoundation

// MARK: - 本地书源搜索

struct OfflineSearchView: View {
    @ObservedObject private var store = OfflineSourceStore.shared
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var shelf = LocalSourceShelf.shared
    @State private var keyword = ""
    @State private var searching = false
    @State private var searched = false
    @State private var results: [OfflineSearchBook] = []
    @State private var errors: [String] = []
    @State private var message: String?
    @State private var opening: OfflineSearchBook?
    @State private var previewBook: OfflineSearchBook?
    @AppStorage("local.search.selectedSources") private var selectedSourceRaw = ""
    @AppStorage("local.search.precise") private var preciseSearch = false
    @AppStorage("local.search.concurrency") private var searchConcurrency = 6
    @State private var showSourcePicker = false
    @State private var showSourcesSheet = false
    @State private var autoSearchTask: Task<Void, Never>?
    private let initialSourceID: String?

    private let columns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
    ]

    init(initialSourceID: String? = nil) {
        self.initialSourceID = initialSourceID
    }

    private var selectedURLs: [String] {
        selectedSourceRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    private var selectedSources: [OfflineSource] {
        let urls = selectedURLs
        guard !urls.isEmpty else { return [] }
        return store.executableSources.filter { urls.contains($0.bookSourceUrl) }
    }

    private var scopeSummary: String {
        let urls = selectedURLs
        if urls.isEmpty { return "未选择书源" }
        let enabled = enabledSelected
        let names = enabled.map(\.name)
        let disabledCount = urls.count - enabled.count
        let base: String
        if names.isEmpty {
            base = "所选书源都已停用"
        } else if names.count == 1 {
            base = names[0]
        } else if names.count <= 3 {
            base = names.joined(separator: "、")
        } else {
            base = "已选 \(names.count) 个书源"
        }
        return disabledCount > 0 ? base + "（\(disabledCount) 个已停用，跳过）" : base
    }

    /// 本次真正会搜的源：所选 ∩ 已启用且可执行。
    private var enabledSelected: [OfflineSource] {
        let urls = selectedURLs
        guard !urls.isEmpty else { return [] }
        return store.executableSources.filter { urls.contains($0.bookSourceUrl) }
    }

    /// 有选择就只搜选中的；没有选择才是全部已启用书源。
    private var scopeURLs: [String] {
        let urls = selectedURLs
        if urls.isEmpty { return [] }
        return enabledSelected.map(\.bookSourceUrl)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                content
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $keyword,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "书名 / 作者"
            )
            .onSubmit(of: .search) { runSearch() }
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
                if searching {
                    store.cancelSearch()
                    searching = false
                }
            }
            .task {
                if let initialSourceID, !initialSourceID.isEmpty {
                    selectedSourceRaw = initialSourceID
                }
                // 选择是“想搜哪些源”，书源管理的开关是“这个源能不能用”。
                // 这里不再改写用户的选择，开关变化只在搜索时跳过停用的源。
            }
            .sheet(isPresented: $showSourcesSheet) {
                NavigationStack {
                    LocalSourceManagerView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showSourcesSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showSourcePicker) {
                LocalSearchSourcePicker(
                    sources: store.executableSources,
                    selectedRaw: $selectedSourceRaw
                )
            }
            .sheet(item: $previewBook) { book in
                LocalSearchBookDetailView(book: book) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        opening = book
                    }
                }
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

    @ViewBuilder
    private var content: some View {
        if searching && results.isEmpty {
            EmptyStateView(
                icon: "magnifyingglass",
                title: "正在搜索…",
                message: "\(scopeSummary) 并发搜索，结果会陆续出现。"
            )
        } else if results.isEmpty {
            VStack(spacing: 0) {
                EmptyStateView(
                    icon: searched ? "sparkle.magnifyingglass" : "sparkle.magnifyingglass",
                    title: searched ? "没有找到" : "搜索书籍",
                    message: searched
                        ? "换个书名或作者再试；需要密钥的书源会自动跳过。"
                        : "输入书名或作者，回车开始跨书源搜索。\n当前范围：\(scopeSummary)"
                )
                if !errors.isEmpty {
                    Text(errors.prefix(2).joined(separator: "\n"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.bottom, 30)
                }
            }
        } else {
            Text("搜索范围：\(scopeSummary) · 共 \(scopeURLs.count) 个书源")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                ForEach(results) { book in
                    Button {
                        previewBook = book
                    } label: {
                        LocalSearchCard(book: book)
                    }
                    .buttonStyle(PressableCardStyle())
                    .contextMenu {
                        if shelf.contains(book.bookUrl) {
                            Label("已在书架", systemImage: "books.vertical.fill")
                        } else {
                            Button {
                                addToShelf(book)
                            } label: {
                                Label("加入书架", systemImage: "plus")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            statusFooter
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Toggle("精准搜索", isOn: $preciseSearch)
                Stepper("并发数 \(searchConcurrency)", value: $searchConcurrency, in: 1...30)
                Button {
                    showSourcePicker = true
                } label: {
                    Label("书源范围 · \(scopeSummary)", systemImage: "scope")
                }
                Button {
                    showSourcesSheet = true
                } label: {
                    Label("管理书源", systemImage: "network")
                }
                if searching {
                    Button("停止搜索", systemImage: "stop.fill", role: .destructive) {
                        store.cancelSearch()
                        searching = false
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("搜索选项")
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                showSourcePicker = true
            } label: {
                Image(systemName: "checklist")
            }
            .accessibilityLabel("选择搜索书源")
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        if searching {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在搜索其他书源…")
                Spacer()
                Button("停止") {
                    store.cancelSearch()
                    searching = false
                }
                .font(.caption.weight(.medium))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .padding(.bottom, 20)
        } else if !errors.isEmpty {
            Text("部分书源暂时不可用，已跳过；已找到的结果不受影响")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .padding(.bottom, 20)
        } else {
            Color.clear.frame(height: 24)
        }
    }

    private func open(_ book: OfflineSearchBook) {
        opening = book
    }

    /// 把书源书放进本机书架，并在后台补全章节数与当前章节标题。
    private func addToShelf(_ book: OfflineSearchBook) {
        let entry = shelf.add(book)
        guard entry.chapterCount == 0 else { return }
        Task {
            guard let runtime = try? await store.runtime(forBook: book) else { return }
            let chapters = (try? await store.chapters(for: book, runtime: runtime)) ?? []
            guard !chapters.isEmpty else { return }
            let index = min(max(0, entry.progressIndex), chapters.count - 1)
            shelf.updateProgress(
                bookUrl: entry.bookUrl,
                index: index,
                title: chapters[index].title,
                chapterCount: chapters.count
            )
        }
    }

    private func runSearch() {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !searching else { return }
        let rawSelection = selectedURLs
        if rawSelection.isEmpty {
            message = "还没有选择搜索书源：请在发现页右上角 ⋯ →「书源选择」里勾选要搜的书源（可点「全选」），再回来搜索"
            return
        }
        if scopeURLs.isEmpty {
            message = "所选书源都已在「书源管理」里停用；请打开对应开关，或重新选择要搜的书源"
            return
        }
        let chosen = scopeURLs
        guard !store.executableSources.isEmpty else {
            message = "没有可执行的本地书源，请先在「书源管理」导入并启用"
            return
        }
        // 登录态在 WKWebView 里，搜索前先同步 Cookie 到原生请求。
        CookieSync.syncAll {
            startSearch(word, chosen: chosen)
        }
    }

    private func startSearch(_ word: String, chosen: [String]) {
        searching = true
        searched = true
        errors = []
        results = []
        store.searchStreaming(
            word,
            group: nil,
            sourceID: nil,
            sourceIDs: chosen,
            concurrency: max(1, min(30, searchConcurrency)),
            onBooks: { books in
                guard searching else { return }
                append(books)
            },
            onError: { error in
                guard searching else { return }
                errors.append(error)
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
            if preciseSearch {
                let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard book.name.caseInsensitiveCompare(key) == .orderedSame
                        || book.author.caseInsensitiveCompare(key) == .orderedSame else { continue }
            }
            if library.books.contains(where: {
                $0.id == book.bookUrl ||
                ($0.title.caseInsensitiveCompare(book.name) == .orderedSame &&
                 $0.author.caseInsensitiveCompare(book.author) == .orderedSame)
            }) { continue }
            seen.insert(book.id)
            results.append(book)
        }
    }
}

private struct LocalSearchCard: View {
    let book: OfflineSearchBook

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            OfflineCoverImage(urlString: book.coverUrl, referer: book.referer, name: book.name)
                .aspectRatio(3.0 / 4.0, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
            Text(book.name)
                .font(.footnote.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
            Text(book.author.isEmpty ? book.sourceName : book.author)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(book.sourceName)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }
}

// MARK: - 离线书源阅读器


struct WebBookReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = OfflineSourceStore.shared
    @ObservedObject private var replaceStore = LocalReplaceRulesStore.shared

    @State private var book: OfflineSearchBook

    init(book: OfflineSearchBook) {
        _book = State(initialValue: book)
    }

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
    @State private var showBookmarks = false
    @State private var showNotes = false
    @State private var noteText = ""
    @State private var notes: [String] = []
    @State private var showSwitch = false
    @State private var switchCandidates: [OfflineSearchBook] = []
    @State private var loadingSwitch = false
    @State private var lastParagraph = 0
    @State private var pendingParagraph: Int?
    @State private var jsAction: SourceJSRequest?
    @StateObject private var speech = SourceSpeechReader()
    @ObservedObject private var bookmarkStore = LocalBookmarksStore.shared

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
    @AppStorage("reader.titleScale") private var titleScale = 1.3
    @AppStorage("reader.fontName") private var fontName = ""
    @State private var tocQuery = ""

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
    }

    /// 把一段正文按 <img> 拆成文字/图片片段，图片支持 headers / js / imageDecode / dp:。
    static func parseSegments(_ raw: String) -> [SourceSegment] {
        let pattern = "<img[^>]*src\\s*=\\s*[\"']([^\"']*)[\"'][^>]*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return [.text(raw)]
        }
        let ns = raw as NSString
        var segments: [SourceSegment] = []
        var cursor = 0
        for match in regex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                let value = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                segments.append(.text(value))
            }
            let src = ns.substring(with: match.range(at: 1))
            segments.append(.image(parseImage(src)))
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            segments.append(.text(ns.substring(from: cursor)))
        }
        return segments
    }

    static func parseImage(_ src: String) -> SourceImage {
        var urlPart = src
        var headers: [String: String] = [:]
        var js = ""
        var imageDecode = false
        var dpCount: Int?

        if let range = src.range(of: ",\\s*\\{", options: .regularExpression) {
            urlPart = String(src[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            var jsonText = String(src[range.lowerBound...])
            if let comma = jsonText.firstIndex(of: ",") { jsonText = String(jsonText[jsonText.index(after: comma)...]) }
            jsonText = jsonText.replacingOccurrences(of: "'", with: "\"")
            if let data = jsonText.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let map = dict["headers"] as? [String: Any] {
                    for (key, value) in map { headers[key] = String(describing: value) }
                }
                js = (dict["js"] as? String) ?? ""
                imageDecode = (dict["imageDecode"] as? Bool) ?? false
            }
        }

        if urlPart.hasPrefix("dp:") {
            let raw = String(urlPart.dropFirst(3))
            dpCount = Int(raw.components(separatedBy: CharacterSet.decimalDigits.inverted).first ?? "") ?? 0
            urlPart = ""
        }

        return SourceImage(url: urlPart, headers: headers, js: js, imageDecode: imageDecode, dpCount: dpCount)
    }

    /// 按书源规则说明处理正文：img 标签由专门视图渲染，段评图片转成段评气泡，其余 HTML 去掉。
    static func plainText(_ value: String) -> String {
        var text = value
        if text.hasPrefix("@html:") { text = String(text.dropFirst(6)) }
        let dpPattern = "<img[^>]*src=[\"']dp:(\\d+)[^>]*>"
        if let regex = try? NSRegularExpression(pattern: dpPattern, options: [.caseInsensitive]) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                var count = "评论"
                if match.numberOfRanges > 1 { count = ns.substring(with: match.range(at: 1)) }
                text = (text as NSString).replacingCharacters(in: match.range, with: "［段评 \(count)］")
            }
        }
        text = text.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return text.replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
                                    .font(Self.font(name: fontName, size: fontSize * titleScale, weight: .bold))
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
                                    let inline = !Self.plainText(paragraph).isEmpty
                                    ForEach(Array(Self.parseSegments(paragraph).enumerated()), id: \.offset) { _, segment in
                                        switch segment {
                                        case .text(let value):
                                            let cleaned = replaceStore.apply(Self.plainText(value))
                                            if !cleaned.isEmpty {
                                                Text(cleaned)
                                                    .font(.system(size: fontSize))
                                                    .lineSpacing(max(0, fontSize * (lineHeight - 1)))
                                                    .tracking(letterSpacing)
                                                    .foregroundStyle(theme.text)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        case .image(let image):
                                            if let count = image.dpCount {
                                                Button {
                                                    if !image.js.isEmpty {
                                                        jsAction = SourceJSRequest(js: image.js)
                                                    }
                                                } label: {
                                                    Label("段评 \(count)", systemImage: "text.bubble")
                                                        .font(.caption2)
                                                        .foregroundStyle(theme.text.opacity(0.7))
                                                        .padding(.horizontal, 9)
                                                        .padding(.vertical, 4)
                                                        .background(theme.text.opacity(0.08), in: Capsule())
                                                }
                                                .buttonStyle(.plain)
                                            } else {
                                                Button {
                                                    if !image.js.isEmpty {
                                                        jsAction = SourceJSRequest(js: image.js)
                                                    }
                                                } label: {
                                                    SourceImageView(image: image, compact: inline)
                                                }
                                                .buttonStyle(.plain)
                                                .disabled(image.js.isEmpty)
                                            }
                                        }
                                    }
                                    if let marker = dpMarkers.first(where: { $0.paragraph == offset }) {
                                        dpBubble(marker)
                                    }
                                }
                                .id(offset)
                                .onAppear { lastParagraph = offset }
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
                .onChange(of: pendingParagraph) { _, value in
                    guard let value else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(value, anchor: .top)
                    }
                    pendingParagraph = nil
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
                List {
                    Section {
                        Slider(value: Binding(
                            get: { Double(index) },
                            set: { value in
                                let target = Int(value.rounded())
                                guard chapters.indices.contains(target) else { return }
                                showTOC = false
                                Task { await jump(target) }
                            }
                        ), in: 0...Double(max(1, chapters.count - 1)), step: 1)
                        Text("第 \(index + 1) / \(chapters.count) 章")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(chapters.filter { tocQuery.isEmpty || $0.title.localizedCaseInsensitiveContains(tocQuery) }) { chapter in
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
                }
                .searchable(text: $tocQuery, prompt: "搜索章节")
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
                titleScale: $titleScale,
                fontName: $fontName,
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
                .sheet(item: $jsAction) { request in
            NavigationStack {
                SourceJSRunner(js: request.js)
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle("书源交互")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { jsAction = nil }
                        }
                    }
            }
        }
        .sheet(isPresented: $showBookmarks) { bookmarkSheet }
        .sheet(isPresented: $showNotes) { notesSheet }
        .sheet(isPresented: $showSwitch) { switchSheet }
.alert("提示", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("好") { notice = nil }
        } message: {
            Text(notice ?? "")
        }
        .task { await loadChapters() }
        .onDisappear {
            persistParagraph()
            speech.stop()
        }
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
            Menu {
                Button { addBookmark() } label: { Label("添加书签", systemImage: "bookmark") }
                Button {
                    showBookmarks = true
                } label: {
                    Label("书签列表", systemImage: "bookmark.fill")
                }
                Button {
                    noteText = ""
                    notes = loadNotes()
                    showNotes = true
                } label: {
                    Label("笔记", systemImage: "note.text")
                }
                Button {
                    toggleSpeech()
                } label: {
                    Label(speech.isSpeaking ? "停止朗读" : "朗读本章", systemImage: "speaker.wave.2")
                }
                Button {
                    showSwitch = true
                    loadSwitchCandidates()
                } label: {
                    Label("换源", systemImage: "arrow.triangle.2.circlepath")
                }
                Button {
                    Task { await cacheNext() }
                } label: {
                    Label("缓存后 20 章", systemImage: "arrow.down.circle")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("阅读选项")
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

    static func font(name: String, size: Double, weight: Font.Weight = .regular) -> Font {
        if name.isEmpty { return .system(size: size, weight: weight) }
        return .custom(name, size: size)
    }

    private func cacheNext() async {
        guard !chapters.isEmpty else { return }
        let start = max(0, index + 1)
        let end = min(chapters.count, start + 20)
        guard end > start else {
            notice = "已经是最后几章了"
            return
        }
        notice = "正在缓存后 \(end - start) 章…"
        for target in start..<end {
            if ReaderCache.loadChapter(bookUrl: book.bookUrl, index: target) != nil { continue }
            do {
                let runtime = try await store.runtime(forBook: book)
                let content = try await runtime.content(chapterUrl: chapters[target].url)
                ReaderCache.saveChapter(
                    bookUrl: book.bookUrl,
                    index: target,
                    title: chapters[target].title,
                    text: content
                )
            } catch {
                notice = "缓存中断：\(error.localizedDescription)"
                return
            }
        }
        notice = "已缓存后 \(end - start) 章"
    }

    private var progressParagraphKey: String { progressKey + ".p" }

    private func persistParagraph() {
        guard chapters.indices.contains(index) else { return }
        UserDefaults.standard.set(lastParagraph, forKey: progressParagraphKey)
        LocalSourceShelf.shared.updateProgress(
            bookUrl: book.bookUrl,
            index: index,
            title: chapters[index].title,
            chapterCount: chapters.count,
            paragraph: lastParagraph
        )
    }

    private func addBookmark() {
        guard chapters.indices.contains(index) else { return }
        let excerpt = paragraphs.indices.contains(lastParagraph)
            ? String(paragraphs[lastParagraph].prefix(48))
            : ""
        bookmarkStore.add(LocalBookmark(
            id: UUID().uuidString,
            bookID: book.bookUrl,
            chapterIndex: index,
            chapterTitle: chapters[index].title,
            paragraph: lastParagraph,
            excerpt: excerpt,
            createdAt: Date().timeIntervalSince1970
        ))
        notice = "已添加书签"
    }

    private func jumpTo(_ target: Int, paragraph: Int) {
        guard chapters.indices.contains(target) else { return }
        index = target
        lastParagraph = max(0, paragraph)
        Task {
            await loadContent(target)
            pendingParagraph = lastParagraph
        }
    }

    private func toggleSpeech() {
        if speech.isSpeaking {
            speech.stop()
        } else {
            speech.speak(text)
            if !speech.isSpeaking { notice = "本章没有可朗读的正文" }
        }
    }

    private func loadSwitchCandidates() {
        guard !loadingSwitch else { return }
        loadingSwitch = true
        switchCandidates = []
        Task {
            let result = await store.search(book.name)
            switchCandidates = result.results.filter {
                $0.bookUrl != book.bookUrl &&
                ($0.name.caseInsensitiveCompare(book.name) == .orderedSame
                 || (!book.author.isEmpty && $0.author.caseInsensitiveCompare(book.author) == .orderedSame))
            }
            loadingSwitch = false
            if switchCandidates.isEmpty { notice = "没有找到同名书源" }
        }
    }

    private func switchTo(_ candidate: OfflineSearchBook) {
        LocalSourceShelf.shared.add(candidate)
        book = candidate
        chapters = []
        cache = [:]
        text = ""
        index = 0
        lastParagraph = 0
        showSwitch = false
        Task { await loadChapters() }
    }

    private var notesKey: String { "offline.notes.\(book.bookUrl)" }

    private func loadNotes() -> [String] {
        UserDefaults.standard.stringArray(forKey: notesKey) ?? []
    }

    private func addNote(_ value: String) {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var list = loadNotes()
        list.insert(text, at: 0)
        UserDefaults.standard.set(list, forKey: notesKey)
        notes = list
        noteText = ""
        notice = "已保存笔记"
    }

    private func deleteNote(_ value: String) {
        var list = loadNotes()
        list.removeAll { $0 == value }
        UserDefaults.standard.set(list, forKey: notesKey)
        notes = list
    }

    private var bookmarkSheet: some View {
        NavigationStack {
            List {
                let items = bookmarkStore.forBook(book.bookUrl)
                if items.isEmpty {
                    Text("还没有书签").foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    Button {
                        showBookmarks = false
                        jumpTo(item.chapterIndex, paragraph: item.paragraph)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.chapterTitle).font(.subheadline).lineLimit(1)
                            if !item.excerpt.isEmpty {
                                Text(item.excerpt).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    let list = bookmarkStore.forBook(book.bookUrl)
                    for offset in offsets where list.indices.contains(offset) {
                        bookmarkStore.remove(list[offset])
                    }
                }
            }
            .navigationTitle("书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showBookmarks = false }
                }
            }
        }
    }

    private var notesSheet: some View {
        NavigationStack {
            List {
                Section("新建笔记") {
                    TextEditor(text: $noteText)
                        .frame(minHeight: 90)
                    Button("保存笔记") { addNote(noteText) }
                        .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section("已保存") {
                    if notes.isEmpty {
                        Text("还没有笔记").foregroundStyle(.secondary)
                    }
                    ForEach(notes, id: \.self) { note in
                        Text(note).font(.subheadline)
                    }
                    .onDelete { offsets in
                        let list = notes
                        for offset in offsets where list.indices.contains(offset) {
                            deleteNote(list[offset])
                        }
                    }
                }
            }
            .navigationTitle("笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showNotes = false }
                }
            }
        }
    }

    private var switchSheet: some View {
        NavigationStack {
            List {
                if loadingSwitch {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在搜索同名书源…").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if switchCandidates.isEmpty {
                    Text("没有找到同名书源").foregroundStyle(.secondary)
                }
                ForEach(switchCandidates) { candidate in
                    Button {
                        switchTo(candidate)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.name).font(.subheadline).lineLimit(1)
                            Text(candidate.author.isEmpty ? candidate.sourceName : "\(candidate.author) · \(candidate.sourceName)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("换源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showSwitch = false }
                }
            }
        }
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
            lastParagraph = UserDefaults.standard.integer(forKey: progressKey + ".p")
            LocalSourceShelf.shared.updateProgress(
                bookUrl: book.bookUrl,
                index: index,
                title: chapters[index].title,
                chapterCount: chapters.count,
                paragraph: lastParagraph
            )
            await loadContent(index)
            pendingParagraph = lastParagraph
        } catch {
            self.error = error.localizedDescription
        }
        loadingChapters = false
    }

    private func jump(_ target: Int) async {
        guard chapters.indices.contains(target) else { return }
        index = target
        lastParagraph = 0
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
                LocalSourceShelf.shared.updateProgress(
                    bookUrl: book.bookUrl,
                    index: target,
                    title: chapters[target].title,
                    chapterCount: chapters.count
                )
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
            LocalSourceShelf.shared.updateProgress(
                bookUrl: book.bookUrl,
                index: target,
                title: chapters[target].title,
                chapterCount: chapters.count
            )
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
struct OfflineCoverImage: View {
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


// MARK: - 书源正文图片 / 段评

enum SourceSegment {
    case text(String)
    case image(SourceImage)
}

struct SourceImage {
    let url: String
    let headers: [String: String]
    let js: String
    let imageDecode: Bool
    let dpCount: Int?
}

struct SourceJSRequest: Identifiable {
    let id = UUID()
    let js: String
}

private struct SourceImageView: View {
    let image: SourceImage
    let compact: Bool
    @State private var loaded: UIImage?

    var body: some View {
        Group {
            if let loaded {
                Image(uiImage: loaded)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: compact ? 120 : .infinity)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.gray.opacity(0.12))
                    .frame(height: compact ? 72 : 160)
                    .overlay(ProgressView().controlSize(.small))
                    .frame(maxWidth: compact ? 120 : .infinity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: image.url) { await load() }
    }

    private func load() async {
        guard !image.url.isEmpty, let url = URL(string: image.url) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        for (key, value) in image.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let (data, _) = try? await URLSession.shared.data(for: request),
           let uiImage = UIImage(data: data) {
            loaded = uiImage
        }
    }
}

private struct SourceJSRunner: UIViewRepresentable {
    let js: String

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}
