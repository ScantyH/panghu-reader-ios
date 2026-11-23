import SwiftUI

// MARK: - 离线书源搜索

struct OfflineSearchView: View {
    @ObservedObject private var store = OfflineSourceStore.shared
    @State private var keyword = ""
    @State private var searching = false
    @State private var results: [OfflineSearchBook] = []
    @State private var errors: [String] = []
    @State private var message: String?
    @State private var opening: OfflineSearchBook?

    var body: some View {
        NavigationStack {
            Group {
                if searching && results.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在通过离线书源搜索…").font(.footnote).foregroundStyle(.secondary)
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
                             ? "先到「我的 → 本地书源与订阅」导入 WebView 书源；纯规则书源离线引擎还在接入。"
                             : "会依次使用已启用的 WebView 书源搜索，速度取决于书源本身。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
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
                                    AsyncImage(url: URL(string: book.coverUrl)) { phase in
                                        if let image = phase.image {
                                            image.resizable().scaledToFill()
                                        } else {
                                            RoundedRectangle(cornerRadius: 6)
                                                .fill(Color(uiColor: .tertiarySystemFill))
                                                .overlay(Image(systemName: "book.closed").foregroundStyle(.secondary))
                                        }
                                    }
                                    .frame(width: 46, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(book.name).font(.subheadline.weight(.medium)).lineLimit(2)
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
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("发现")
            .searchable(text: $keyword, prompt: "搜索书名或作者")
            .onSubmit(of: .search) {
                Task { await runSearch() }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await runSearch() }
                    } label: {
                        if searching {
                            ProgressView()
                        } else {
                            Image(systemName: "magnifyingglass")
                        }
                    }
                    .disabled(searching || keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .fullScreenCover(item: $opening) { book in
                BookOpeningView(coverURL: URL(string: book.coverUrl), title: book.name) {
                    WebBookReaderView(book: book)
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

    private func runSearch() async {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !searching else { return }
        searching = true
        errors = []
        results = []
        let outcome = await store.search(word)
        results = outcome.results
        errors = outcome.errors
        if results.isEmpty, !errors.isEmpty {
            message = errors.first
        }
        searching = false
    }
}

// MARK: - 离线书源阅读器

struct WebBookReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = OfflineSourceStore.shared

    let book: OfflineSearchBook

    @State private var chapters: [OfflineChapter] = []
    @State private var index = 0
    @State private var text = ""
    @State private var loadingChapters = true
    @State private var loadingContent = false
    @State private var error: String?
    @State private var showTOC = false
    @State private var showSettings = false
    @State private var cache: [Int: String] = [:]
    @State private var notice: String?

    @AppStorage("reader.fontSize") private var fontSize = 19.0
    @AppStorage("reader.lineHeight") private var lineHeight = 1.9
    @AppStorage("reader.theme") private var themeRaw = "paper"
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = 0.85
    @AppStorage("reader.letterSpacing") private var letterSpacing = 0.0
    @AppStorage("reader.horizontalPadding") private var horizontalPadding = 24.0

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

    private var progressKey: String { "offline.progress.\(book.bookUrl)" }

    var body: some View {
        ZStack(alignment: .top) {
            themeBackground
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: max(4, fontSize * paragraphSpacing)) {
                        if let chapter = chapters.indices.contains(index) ? chapters[index] : nil {
                            Text(chapter.title)
                                .font(.system(size: fontSize * 1.3, weight: .bold))
                                .foregroundStyle(theme.text)
                                .padding(.top, 76)
                                .padding(.bottom, 6)
                                .id("title")
                        }
                        if loadingContent {
                            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40)
                        } else if let error {
                            ErrorState(message: error) { Task { await loadContent(index, force: true) } }
                        } else {
                            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                                Text(paragraph)
                                    .font(.system(size: fontSize))
                                    .lineSpacing(fontSize * (lineHeight - 1))
                                    .tracking(letterSpacing)
                                    .foregroundStyle(theme.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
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
                    .padding(.horizontal, horizontalPadding)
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
        .sheet(isPresented: $showSettings) {
            LocalReadingSettings(
                fontSize: $fontSize,
                lineHeight: $lineHeight,
                themeRaw: $themeRaw,
                paragraphSpacing: $paragraphSpacing,
                letterSpacing: $letterSpacing,
                horizontalPadding: $horizontalPadding
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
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
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.primary.opacity(0.06)))
        .padding(.horizontal, 10)
    }

    private var bottomBar: some View {
        HStack {
            Button("上一章") { Task { await jump(index - 1) } }
                .disabled(index <= 0)
            Spacer()
            Button { showTOC = true } label: { Label("目录", systemImage: "list.bullet") }
            Spacer()
            Button { showSettings = true } label: { Label("设置", systemImage: "textformat.size") }
            Spacer()
            Button("下一章") { Task { await jump(index + 1) } }
                .disabled(chapters.isEmpty || index + 1 >= chapters.count)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(theme.text)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.primary.opacity(0.06)))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func loadChapters() async {
        guard chapters.isEmpty else { return }
        loadingChapters = true
        error = nil
        do {
            let runtime = try await store.runtime(forBook: book)
            chapters = try await runtime.chapters(for: book.bookUrl)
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
        if !force, let cached = cache[target] {
            text = cached
            UserDefaults.standard.set(target, forKey: progressKey)
            return
        }
        loadingContent = true
        error = nil
        do {
            let runtime = try await store.runtime(forBook: book)
            let content = try await runtime.content(for: chapters[target].url)
            cache[target] = content
            text = content
            UserDefaults.standard.set(target, forKey: progressKey)
        } catch {
            self.error = error.localizedDescription
        }
        loadingContent = false
    }
}
