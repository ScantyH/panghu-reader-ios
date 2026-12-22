import SwiftUI
import UIKit

struct BookshelfView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.appPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    /// 五期书架区域 CSS（空 = 现有行为）；远程到数经 store bump 重绘。
    @ObservedObject private var themeOverlays = ReaderThemeOverlayStore.shared
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var sourceShelf = LocalSourceShelf.shared
    @ObservedObject private var audiobookStore = AudiobookStore.shared
    @ObservedObject private var videoStore = VideoStore.shared
    // 1.9.105：MCP app_open 打开阅读器走这里（fullScreenCover 订阅 openBook）。
    @StateObject private var mcpNavigator = MCPNavigator.shared
    @State private var showAudiobookPlayer = false
    @State private var showVideoPlayer = false
    @State private var books: [Book] = []
    @State private var groups: [BookGroup] = []
    @AppStorage("shelf.activeGroup") private var activeGroup = 0
    @State private var loading = false
    /// load() 并发守卫：新加载取消旧加载，只采纳最新一次的结果；
    /// loading 也只由最新任务复位，避免慢请求覆盖新数据、提前关掉加载态。
    @State private var loadGeneration = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var displayLimit = 60
    /// PF-11/PF-41：visibleBooks 的缓存值，只在 books/activeGroup/shelfQuery
    /// 变化时重算一次，不再每次 body 求值全量 filter + sort。
    @State private var cachedVisibleBooks: [Book] = []
    @State private var cachedUngroupedCount = 0
    @State private var cachedContinueBook: Book?
    /// PF-41：本地分支 snapshot 自带的 lookup/sources 字典，封面/详情
    /// 查找走字典，不再每次线性扫全库。
    @State private var localLookup: [String: LocalBook] = [:]
    @State private var sourceLookup: [String: LocalSourceBook] = [:]
    @State private var shelfQuery = ""
    @State private var showShelfSearch = false
    @State private var error: String?
    /// error 是否来自书架加载失败（是则横幅写“显示的是缓存”，否则原样展示）。
    @State private var errorFromLoad = false
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var updateChecking = false
    @State private var updateMessage: String?
    /// CT-B11：检查进行中的进度文案（updateMessage 是弹窗，轮询时不能用它报进度，
    /// 否则每 2 秒弹一次窗）。显示为书架顶部的常驻横幅。
    @State private var updateProgress: String?
    @State private var showGroupManager = false
    @AppStorage("shelf.viewMode") private var viewMode = 0
    /// 1.9.96（第 12 条）：书架进度图形样式 bar / ring / percent，
    /// 默认 bar（现在的进度条 + 已读 %），外观不变。
    @AppStorage("shelf.progressStyle") private var shelfProgressStyle = "bar"

    init() {
        // PF-11：快照在 init 时同步读（轻量 Book 数组），@State books 用
        // 快照做初始值，首帧直接出书，再由 load() 在后台刷新覆盖。
        // session 尚未注入，用 loadLatest()（记在 UserDefaults 里的 lastKey）找回快照。
        let cached = ShelfSnapshotCache.loadLatest()
        let initialBooks = cached?.books ?? []
        let initialGroups = cached?.groups.filter { $0.groupId != 0 } ?? []
        let initialGroup = UserDefaults.standard.integer(forKey: "shelf.activeGroup")
        let visible = Self.computeVisibleBooks(books: initialBooks, activeGroup: initialGroup, query: "")
        _books = State(initialValue: initialBooks)
        _groups = State(initialValue: initialGroups)
        _cachedVisibleBooks = State(initialValue: visible)
        _cachedUngroupedCount = State(initialValue: initialBooks.reduce(0) { $0 + ($1.group == 0 ? 1 : 0) })
        _cachedContinueBook = State(initialValue: visible.first { $0.durChapterTime > 0 } ?? visible.first)
    }

    /// 五期书架区域 sheet（当前阅读主题叠加层，空表 = 现有行为）。
    private var shelfSheet: ReaderCSSSheet {
        ReaderCSSRegionResolver.sheet(region: .shelf,
                                      dark: colorScheme == .dark)
    }
    private var shelfOverallStyle: ReaderCSSStyle {
        // part=body 只取页级规则，不把 .card 卡片底色铺满整页。
        shelfSheet.resolve(
            part: "body",
            context: ReaderCSSContext(
                count: books.count, dark: colorScheme == .dark,
                width: Double(UIScreen.main.bounds.width),
                height: Double(UIScreen.main.bounds.height)),
            baseFontSize: 16)
    }

    /// 1.9.106（第 22 条）：书架网格按实际宽度算列数（见 iPadLayout），
    /// iPhone 宽度算出来正好是现在的 3 / 4 列，外观不变。
    private func shelfGridColumns(for width: CGFloat, compact: Bool) -> [GridItem] {
        iPadLayout.gridColumns(for: width, compact: compact, spacing: compact ? 10 : 14)
    }

    /// 大屏内容列居中封顶（1.9.106）：列宽超过 720 时居中；宽度不足 720 时
    /// 两侧 Spacer 为 0，外观与现在完全一致。
    private func centeredColumn<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            content().frame(maxWidth: iPadLayout.maxContentColumnWidth)
            Spacer(minLength: 0)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let error, books.isEmpty {
                    ErrorState(message: error) { Task { await load() } }
                } else if loading && books.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    shelf
                }
            }
            .background {
                ZStack {
                    palette.base
                    ReaderCSSBackgroundView(style: shelfOverallStyle)
                }
                .ignoresSafeArea()
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) {
                if selecting && !books.isEmpty {
                    selectionBar
                }
            }
            .refreshable { await load() }
            .task {
                if !session.localMode, books.isEmpty, let cached = ShelfSnapshotCache.load(key: cacheKey) {
                    books = cached.books
                    groups = cached.groups.filter { $0.groupId != 0 }
                }
                await load()
            }
            .onChange(of: activeGroup) { _, _ in
                displayLimit = 60
                recomputeVisibleBooks()
            }
            .onChange(of: shelfQuery) { _, _ in
                displayLimit = 60
                recomputeVisibleBooks()
            }
            .onAppear {
                // 从阅读器 / 详情页返回时刷新进度；首次出现交给 task
                if !books.isEmpty {
                    Task { await load() }
                }
            }
            .onChange(of: library.books) { _, _ in
                // 本地书仓在两种模式下都存在，导入/删除后书架立即刷新。
                Task { await load() }
            }
            .onChange(of: library.groups) { _, _ in
                guard session.localMode else { return }
                Task { await load() }
            }
            .onChange(of: sourceShelf.books) { _, _ in
                guard session.localMode else { return }
                Task { await load() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .phShelfChanged)) { _ in
                Task { await load() }
            }
            .task {
                // 后端模式书架常驻前台时每 30 秒静默同步一次。
                guard !session.localMode else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if Task.isCancelled { break }
                    if !books.isEmpty { await load() }
                }
            }
            .navigationDestination(for: Book.self) { book in
                destination(for: book)
            }
            .sheet(isPresented: $showGroupManager, onDismiss: { Task { await load() } }) {
                groupManager
            }
            .sheet(item: $mcpNavigator.requestedPage) { request in
                MCPPageDestinationView(page: request.page)
            }
            .sheet(isPresented: $showAudiobookPlayer) {
                if let book = audiobookStore.continueListeningBook {
                    NavigationStack {
                        AudiobookPlayerView(bookID: book.id)
                            .readerCSSRegion(.audio, part: "body", extra: ["title": book.title])
                    }
                }
            }
            .sheet(isPresented: $showVideoPlayer) {
                if let item = videoStore.continueWatchingSeries {
                    NavigationStack {
                        VideoPlayerView(seriesID: item.id)
                            .readerCSSRegion(.player, part: "body", extra: ["title": item.title])
                    }
                }
            }
            .alert("提示", isPresented: Binding(
                get: { updateMessage != nil },
                set: { if !$0 { updateMessage = nil } }
            )) {
                Button("好") { updateMessage = nil }
            } message: {
                Text(updateMessage ?? "")
            }
            // 1.9.105：MCP 打开阅读器（app_open read）。封面位置没有点按坐标，
            // 1.9.142：不做假放大，BookOpeningView 出现时降级淡入、关闭淡出。
            .fullScreenCover(item: $mcpNavigator.openBook) { request in
                BookOpeningView(
                    coverURL: request.book.flatMap { coverURL(for: $0) }
                        ?? request.localBook.flatMap { URL(string: $0.coverUrl) },
                    title: request.title,
                    sourceFrame: nil,
                    coverImage: nil
                ) {
                    if let book = request.book {
                        ReaderView(book: book, startChapter: request.chapterIndex)
                    } else if let localBook = request.localBook {
                        if localBook.mediaType != 0 {
                            LocalMediaBrowserView(book: localBook)
                        } else {
                            AdaptiveLocalReader(localBook: localBook, startChapter: request.chapterIndex)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 内容

    private var shelf: some View {
        // 1.9.106：GeometryReader 量实际宽度（分屏/旋转后会变），网格列数
        // 按宽度算；iPhone 上量出来就是现在的 3 / 4 列。
        GeometryReader { geo in
            let contentWidth = max(280, geo.size.width - 40)
            ScrollView {
            // 六期 shelf 区域：无自定义文档时 fallback 原生逐字不变。
            LayoutAreaHost(
                area: .shelf,
                slots: [
                    LayoutSlot("header") { shelfHeader },
                    LayoutSlot("continue") { continueCards },
                    LayoutSlot("groups") { groupChips },
                    LayoutSlot("books") {
                        shelfBooksHost(contentWidth: contentWidth)
                    },
                ],
                context: shelfLayoutContext
            ) {
            LazyVStack(alignment: .leading, spacing: 20) {
                shelfHeader
                shelfBanners
                shelfSearchField
                continueCards
                groupChips
                shelfBooksHost(contentWidth: contentWidth)
            }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 28)
            .readerCSSRegion(.shelf, part: "body", extra: ["layout": viewMode == 1 ? "list" : (viewMode == 2 ? "compact" : "grid"), "count": String(books.count), "group": String(activeGroup), "shelfProgressStyle": shelfProgressStyle])
        }
        }
    }

    // MARK: - 六期布局容器插槽区块（原 shelf 内联区块原样抽出）

    private var shelfLayoutContext: LayoutContext {
        var context = LayoutContext(area: .shelf)
        context.params = [
            "count": .number(Double(books.count)),
            "group": .number(Double(activeGroup)),
            "viewMode": .number(Double(viewMode)),
        ]
        return context
    }

    private func audioMiniContext(_ book: Audiobook) -> LayoutContext {
        var context = LayoutContext(area: .audioMini)
        context.book = [
            "name": .string(book.title),
            "author": .string(book.author),
            "coverUrl": .string(book.coverURL),
            "episodeCount": .number(Double(book.episodes.count)),
            "progressIndex": .number(Double(book.currentEpisodeIndex)),
        ]
        return context
    }

    private var shelfHeader: some View {
                HStack(alignment: .center) {
                    ReaderCSSRegionText(
                        text: "书架", region: .shelf, part: "header",
                        extra: ["count": String(books.count)],
                        baseFontSize: 34,
                        fallbackFont: .system(size: 34, weight: .bold),
                        fallbackColor: .primary)
                    Spacer(minLength: 12)
                    viewModeBar
                }
                .padding(.top, 2)
    }

    private var shelfBanners: some View {
        VStack(alignment: .leading, spacing: 20) {
                if session.localMode, let libraryError = library.loadError {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(libraryError)
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("重新加载") { library.reload() }
                            .font(.footnote)
                        Button { library.clearLoadError() } label: {
                            Image(systemName: "xmark").font(.caption)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if let error, !books.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorFromLoad ? "加载失败，显示的是缓存：\(error)" : error)
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("重试") { Task { await load() } }
                            .font(.footnote)
                        Button { self.error = nil } label: {
                            Image(systemName: "xmark").font(.caption)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if let updateProgress {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(updateProgress)
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
        }
    }

    @ViewBuilder
    private var shelfSearchField: some View {
                if showShelfSearch {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索书架中的书名或作者", text: $shelfQuery)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !shelfQuery.isEmpty {
                            Button { shelfQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(palette.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
    }

    private var continueCards: some View {
        VStack(alignment: .leading, spacing: 20) {
                if let continueBook, !showShelfSearch {
                    centeredColumn {
                        ContinueReadingCard(
                            book: continueBook,
                            coverURL: coverURL(for: continueBook),
                            localBook: localLookup[continueBook.bookUrl] ?? ShelfBridge.localBook(for: continueBook.bookUrl),
                            sourceBook: session.localMode
                                ? (sourceLookup[continueBook.bookUrl] ?? ShelfBridge.sourceBook(for: continueBook.bookUrl))
                                : nil
                        )
                    }
                }
                if let audiobook = audiobookStore.continueListeningBook, !showShelfSearch {
                    centeredColumn {
                        // 六期 audioMini 区域：无自定义文档时 fallback 原生卡不变。
                        LayoutAreaHost(
                            area: .audioMini,
                            slots: [
                                LayoutSlot("card") {
                                    ContinueListeningCard(book: audiobook) {
                                        showAudiobookPlayer = true
                                    }
                                },
                            ],
                            context: audioMiniContext(audiobook)
                        ) {
                            ContinueListeningCard(book: audiobook) {
                                showAudiobookPlayer = true
                            }
                        }
                    }
                }
                if let video = videoStore.continueWatchingSeries, !showShelfSearch {
                    centeredColumn {
                        ContinueWatchingCard(series: video) {
                            showVideoPlayer = true
                        }
                    }
                }
        }
    }

    /// 六期 shelfBooks 区域：书架书籍区（空态/搜索态/列表/网格/加载更多）。
    private func shelfBooksHost(contentWidth: CGFloat) -> some View {
        LayoutAreaHost(
            area: .shelfBooks,
            slots: [
                LayoutSlot("list") { shelfBooksNative(contentWidth: contentWidth) },
            ],
            context: shelfLayoutContext
        ) {
            shelfBooksNative(contentWidth: contentWidth)
        }
    }

    @ViewBuilder
    private func shelfBooksNative(contentWidth: CGFloat) -> some View {
                if books.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "books.vertical")
                            .font(.system(size: 46, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("书架还是空的").font(.headline)
                        Text("去「发现」搜索书籍，或在「我的 → 数据 → 本地书仓」导入 TXT / EPUB 加入书架阅读。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 56)
                } else if showShelfSearch, shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                        Text("输入书名或作者搜索书架").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 80)
                } else if visibleBooks.isEmpty, !shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                        Text("没有找到相关书籍").font(.headline)
                        Text("试试其他书名或作者").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 80)
                } else if viewMode == 1 {
                    centeredColumn {
                        LazyVStack(spacing: 0) {
                            ForEach(pagedBooks) { book in
                                bookItem(book, asRow: true)
                                    .onAppear { loadMoreIfNeeded(book) }
                                Divider().padding(.leading, 86)
                            }
                        }
                        .background(palette.cardFill,
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                } else {
                    LazyVGrid(columns: shelfGridColumns(for: contentWidth, compact: viewMode == 2), alignment: .leading, spacing: viewMode == 2 ? 14 : 22) {
                        ForEach(pagedBooks) { book in
                            bookItem(book, asRow: false)
                                .onAppear { loadMoreIfNeeded(book) }
                        }
                    }
                }
                if pagedBooks.count < visibleBooks.count {
                    Button {
                        displayLimit += 60
                    } label: {
                        Label("加载更多（已显示 \(pagedBooks.count)/\(visibleBooks.count)）", systemImage: "arrow.down.circle")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
    }

    private var viewModeBar: some View {
        HStack(spacing: 6) {
            viewModeButton(0, icon: "square.grid.2x2", title: "网格")
            viewModeButton(1, icon: "list.bullet", title: "列表")
            viewModeButton(2, icon: "rectangle.grid.1x2", title: "紧凑")
        }
        .padding(4)
        .panghuGlass(cornerRadius: 16)
        .readerCSSRegion(.shelf, part: "menu", extra: ["layout": viewMode == 1 ? "list" : (viewMode == 2 ? "compact" : "grid")])
    }

    private func viewModeButton(_ mode: Int, icon: String, title: String) -> some View {
        Button {
            // 大书架切换布局时不要给几百本书一起做动画，否则会卡死主线程。
            viewMode = mode
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium))
                if viewMode == mode { Text(title).font(.caption2.weight(.medium)) }
            }
            .foregroundStyle(viewMode == mode ? Color.primary : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(viewMode == mode ? Color.primary.opacity(0.14) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var groupChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("全部", 0).id(0)
                    if ungroupedCount > 0 {
                        chip("未分组", -1).id(-1)
                    }
                    ForEach(groups) { group in
                        chip(group.groupName, group.groupId).id(group.groupId)
                    }
                }
            }
            .onAppear {
                if activeGroup != 0 { proxy.scrollTo(activeGroup, anchor: .leading) }
            }
            .onChange(of: activeGroup) { _, value in
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(value, anchor: .leading) }
            }
        }
        .readerCSSRegion(.shelf, part: "capsule", extra: ["group": String(activeGroup), "count": String(groups.count)])
    }

    private func chip(_ title: String, _ id: Int) -> some View {
        let active = activeGroup == id
        return Button {
            withAnimation(.snappy(duration: 0.18)) { activeGroup = id }
        } label: {
            Text(title)
                .font(.subheadline.weight(active ? .semibold : .regular))
                .padding(.horizontal, 15)
                .padding(.vertical, 8)
                .background(active ? Color.primary : palette.cardFill, in: Capsule())
                .foregroundStyle(active ? Color(uiColor: .systemBackground) : Color.secondary)
        }
        .buttonStyle(PressableCardStyle())
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button(selecting ? "完成" : "选择") {
                selecting.toggle()
                if !selecting { selected.removeAll() }
            }
            .disabled(books.isEmpty)
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                showShelfSearch.toggle()
                if !showShelfSearch { shelfQuery = "" }
            } label: {
                Image(systemName: "magnifyingglass")
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Button {
                    Task { await refreshShelf() }
                } label: {
                    Label(updateChecking ? "更新中…" : "更新目录", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(updateChecking)
                NavigationLink {
                    LocalBooksView()
                } label: {
                    Label("本地书仓", systemImage: "plus")
                }
                Button {
                    showGroupManager = true
                } label: {
                    Label("书架分组", systemImage: "square.grid.2x2")
                }
                Menu {
                    Picker("进度样式", selection: $shelfProgressStyle) {
                        Text("进度条").tag("bar")
                        Text("圆环").tag("ring")
                        Text("百分比").tag("percent")
                    }
                } label: {
                    Label("进度显示", systemImage: "chart.bar")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    @ViewBuilder
    private var groupManager: some View {
        if session.localMode {
            LocalBookGroupManagerView()
        } else {
            ShelfGroupManagerView(
                groups: $groups,
                count: { group in books.filter { $0.group == group.groupId }.count },
                books: books,
                onChanged: { await load() }
            )
        }
    }

    private func destination(for book: Book) -> some View {
        Group {
            if let local = localLookup[book.bookUrl] ?? ShelfBridge.localBook(for: book.bookUrl) {
                LocalBookDetailView(book: local)
            } else if session.localMode, let source = sourceLookup[book.bookUrl] ?? ShelfBridge.sourceBook(for: book.bookUrl) {
                LocalSourceBookDetailView(book: source)
            } else {
                BookDetailView(book: book)
            }
        }
        .readerCSSRegion(.detail, part: "body", extra: ["book": book.name, "author": book.author])
    }

    // MARK: - 单个书籍（正常进详情 / 选择模式多选）

    @ViewBuilder
    private func bookItem(_ book: Book, asRow: Bool) -> some View {
        let nativeContent = Group {
            if asRow {
                BookRow(book: book, coverURL: coverURL(for: book), progressStyle: shelfProgressStyle, cssSheet: shelfSheet, cssDark: colorScheme == .dark)
            } else {
                BookCard(book: book, coverURL: coverURL(for: book), progressStyle: shelfProgressStyle, cssSheet: shelfSheet, cssDark: colorScheme == .dark)
            }
        }
        // 六期 bookRow 区域：无自定义文档时 fallback 原生卡/行不变；
        // 选择模式与长按菜单仍在布局外（包裹在 content 外层）。
        let content = LayoutAreaHost(
            area: .bookRow,
            slots: [
                LayoutSlot("card") { nativeContent },
                LayoutSlot("cover") {
                    CoverImage(url: coverURL(for: book), name: book.name)
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                },
                LayoutSlot("title") {
                    Text(book.name).font(.footnote.weight(.semibold)).lineLimit(2)
                },
                LayoutSlot("author") {
                    Text(book.author).font(.caption2)
                        .foregroundStyle(.secondary).lineLimit(1)
                },
                LayoutSlot.when(book.totalChapterNum > 0, "progress") {
                    ReadingProgressBar(value: book.progressFraction)
                },
            ],
            context: bookRowContext(book)
        ) {
            nativeContent
        }

        if selecting {
            Button {
                toggleSelection(book)
            } label: {
                content.overlay(alignment: .topTrailing) {
                    Image(systemName: selected.contains(book.bookUrl) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected.contains(book.bookUrl) ? Color.primary : Color.secondary)
                        .background(Circle().fill(Color(uiColor: .systemBackground)).padding(3))
                        .padding(6)
                }
            }
            .buttonStyle(PressableCardStyle())
        } else {
            NavigationLink(value: book) {
                content.overlay(alignment: .topLeading) {
                    // 1.9.112（第 1 条）：有更新就标，不再要求 newChapterCount > 0——
                    // 后端只给 hasUpdate、不给章节数时原来什么都不显示。
                    // 文案：有章节数显示“更新 N”，没数只显示“有更新”。
                    // 标记只由服务端同步结果决定，App 侧不改它：点进详情、
                    // 回书架都不会消，只在服务端再次同步无更新时消。
                    if book.hasUpdate {
                        Text(book.newChapterCount > 0 ? "更新 \(book.newChapterCount)" : "有更新")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.85, green: 0.26, blue: 0.22), in: Capsule())
                            .padding(6)
                    }
                }
            }
            .buttonStyle(PressableCardStyle())
            .contextMenu {
                // 后端账号的分组在服务器上；本地书仓的分类只在本机，不能混写。
                if session.localMode || localImportedBook(for: book) == nil {
                    Menu {
                        Button { Task { await move(book, to: 0) } } label: {
                            Label("未分组", systemImage: "tray")
                        }
                        ForEach(groups) { group in
                            Button { Task { await move(book, to: group.groupId) } } label: {
                                Label(group.groupName, systemImage: "folder")
                            }
                        }
                    } label: {
                        Label("移到分组", systemImage: "folder")
                    }
                }
                Button(role: .destructive) {
                    clearBookCache(book)
                } label: {
                    Label("清除本书缓存", systemImage: "trash.slash")
                }
                Button(role: .destructive) {
                    Task { await remove(book) }
                } label: {
                    Label(localImportedBook(for: book) != nil ? "删除本地书" : "从书架移除", systemImage: "trash")
                }
            }
        }
    }

    private func bookRowContext(_ book: Book) -> LayoutContext {
        var context = LayoutContext(area: .bookRow)
        context.book = LayoutContext.bookObject(book)
        return context
    }

    private var selectionBar: some View {
        HStack(spacing: 16) {
            ReaderCSSRegionText(
                text: "已选 \(selected.count)", region: .shelf,
                part: "footer",
                extra: ["selected": String(selected.count)],
                baseFontSize: 15,
                fallbackFont: .subheadline.weight(.medium),
                fallbackColor: .primary)
            Spacer()
            Menu {
                Button("未分组") { Task { await moveSelected(to: 0) } }
                ForEach(groups) { group in
                    Button(group.groupName) { Task { await moveSelected(to: group.groupId) } }
                }
            } label: {
                Label("移动分组", systemImage: "folder")
            }
            .disabled(selected.isEmpty)
            Button(role: .destructive) {
                Task { await deleteSelected() }
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(selected.isEmpty)
        }
        .font(.subheadline)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .panghuGlass(cornerRadius: 26)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .readerCSSRegion(.shelf, part: "footer", extra: ["selected": String(selected.count)])
    }

    private func toggleSelection(_ book: Book) {
        Haptics.select()
        if selected.contains(book.bookUrl) {
            selected.remove(book.bookUrl)
        } else {
            selected.insert(book.bookUrl)
        }
    }

    // MARK: - 操作

    private func resetEmptyUngroupedSelection(_ list: [Book]) {
        guard activeGroup == -1 else { return }
        guard !list.contains(where: { $0.group == 0 }) else { return }
        activeGroup = 0
    }

    private func clearBookCache(_ book: Book) {
        // 导入本机的正文在 LocalLibrary 里，不在 ReaderCache；不要显示“已清除”造成误解。
        if ShelfBridge.localBook(for: book.bookUrl) != nil {
            Haptics.success()
            updateMessage = "《\(book.name)》是本地文件，正文不在章节缓存中，无需清理"
            return
        }
        // 清除本书缓存只清 App 本机缓存，不清后端缓存，与服务端缓存独立。
        // 后端模式与本地模式一样：清完直接弹窗成功，不走服务端。
        let cleared = ReaderCache.clear(bookUrl: book.bookUrl)
        Haptics.success()
        if cleared {
            updateMessage = "已清除《\(book.name)》的本机缓存"
        } else {
            updateMessage = "《\(book.name)》缓存清理未完全成功，请稍后重试"
        }
    }

    private func move(_ book: Book, to groupId: Int) async {
        // 手动移组：记下来，自动分组以后不再动这本书。
        let scope = ShelfBridge.orderScope(session: session)
        if let local = localImportedBook(for: book) {
            guard session.localMode else {
                updateMessage = "《\(book.name)》是本地书，请在「我的 → 本地书仓」调整分类"
                return
            }
            library.setGroup(groupId > 0 ? ShelfBridge.groupName(for: groupId) : nil, for: local)
            ShelfGroupRuleStore.shared.markManual(bookUrl: book.bookUrl, scope: scope)
            await load()
            return
        }
        if session.localMode {
            let name = groupId > 0 ? ShelfBridge.groupName(for: groupId) : nil
            if let source = ShelfBridge.sourceBook(for: book.bookUrl) {
                sourceShelf.setGroup(name, for: source)
            }
            ShelfGroupRuleStore.shared.markManual(bookUrl: book.bookUrl, scope: scope)
            await load()
            return
        }
        guard let client = session.client else { return }
        do {
            try await client.saveBookGroupId(bookUrl: book.bookUrl, groupId: groupId)
            ShelfGroupRuleStore.shared.markManual(bookUrl: book.bookUrl, scope: scope)
        } catch { }
        await load()
    }

    private func moveSelected(to groupId: Int) async {
        let targets = books.filter { selected.contains($0.bookUrl) }
        guard !targets.isEmpty else {
            selected.removeAll()
            selecting = false
            return
        }
        // 手动移组：记下来，自动分组以后不再动这些书。
        let scope = ShelfBridge.orderScope(session: session)
        let remoteTargets = targets.filter { localImportedBook(for: $0) == nil }
        if session.localMode {
            let name = groupId > 0 ? ShelfBridge.groupName(for: groupId) : nil
            for book in targets {
                if let local = ShelfBridge.localBook(for: book.bookUrl) {
                    library.setGroup(name, for: local)
                } else if let source = ShelfBridge.sourceBook(for: book.bookUrl) {
                    sourceShelf.setGroup(name, for: source)
                }
                ShelfGroupRuleStore.shared.markManual(bookUrl: book.bookUrl, scope: scope)
            }
        } else if let client = session.client {
            guard !remoteTargets.isEmpty else {
                selected.removeAll()
                selecting = false
                updateMessage = "本地书不参与后端分组，请到「我的 → 本地书仓」调整分类"
                return
            }
            do {
                let result = try await client.saveBookGroupIds(
                    bookUrls: remoteTargets.map(\.bookUrl), groupId: groupId
                )
                for book in remoteTargets where !result.notFound.contains(book.bookUrl) {
                    ShelfGroupRuleStore.shared.markManual(bookUrl: book.bookUrl, scope: scope)
                }
                if !result.notFound.isEmpty {
                    // 批量移组只写了其中一部分：书架上找不到的书没动过，
                    // 保留它们的选择并提示，不退出选择模式，方便用户重试。
                    selected = Set(result.notFound)
                    self.error = "\(result.notFound.count) 本不在书架上，未移动"
                    errorFromLoad = false
                    await load()
                    return
                }
            } catch let error as APIError where error.isNotFound {
                // 老后端（2.0.15）没有批量端点：逐个走旧接口。
                for book in remoteTargets {
                    do {
                        try await client.saveBookGroupId(bookUrl: book.bookUrl, groupId: groupId)
                        ShelfGroupRuleStore.shared.markManual(bookUrl: book.bookUrl, scope: scope)
                    } catch { }
                }
            } catch {
                // 批量移组整体失败：书没动过（随后 load() 会刷新确认），
                // 用横幅提示，并且不清空选择、不退出选择模式，方便用户重试。
                self.error = "移组失败：\(error.localizedDescription)"
                errorFromLoad = false
                await load()
                return
            }
        }
        selected.removeAll()
        selecting = false
        await load()
    }

    private func deleteSelected() async {
        let targets = books.filter { selected.contains($0.bookUrl) }
        let remoteTargets = targets.filter { localImportedBook(for: $0) == nil }
        if session.localMode {
            for book in targets {
                if let local = ShelfBridge.localBook(for: book.bookUrl) {
                    library.delete(local)
                } else if let source = ShelfBridge.sourceBook(for: book.bookUrl) {
                    sourceShelf.remove(source)
                }
            }
        } else if let client = session.client {
            // 本机导入书先删除；远端账号书架里本来就没有它们，不必也不应调用后端删除。
            for book in targets where localImportedBook(for: book) != nil {
                if let local = ShelfBridge.localBook(for: book.bookUrl) { library.delete(local) }
            }
            if remoteTargets.isEmpty {
                selected.removeAll()
                selecting = false
                await load()
                return
            }
            do {
                try await client.deleteBooks(remoteTargets)
            } catch {
                // 批量删除失败：书还留在书架上（随后 load() 会刷新确认），用横幅提示，
                // 并且不清空选择、不退出选择模式，方便用户重试。
                self.error = "删除失败：\(error.localizedDescription)"
                errorFromLoad = false
                await load()
                return
            }
        }
        selected.removeAll()
        selecting = false
        await load()
    }

    private func remove(_ book: Book) async {
        if let local = localImportedBook(for: book) {
            // 本地导入书在两种阅读模式下都只删除本机副本。
            library.delete(local)
            books.removeAll { $0.bookUrl == book.bookUrl }
            localLookup.removeValue(forKey: book.bookUrl)
            recomputeVisibleBooks()
            return
        }
        if session.localMode {
            if let source = ShelfBridge.sourceBook(for: book.bookUrl) {
                sourceShelf.remove(source)
            }
            books.removeAll { $0.bookUrl == book.bookUrl }
            recomputeVisibleBooks()
            return
        }
        guard let client = session.client else { return }
        do {
            try await client.deleteBooks([book])
            books.removeAll { $0.bookUrl == book.bookUrl }
            recomputeVisibleBooks()
        } catch {
            // 删除失败：原书保留在书架上，用横幅提示，而不是静默以为删掉了。
            self.error = "删除《\(book.name)》失败：\(error.localizedDescription)"
            errorFromLoad = false
        }
    }

    // MARK: - 数据

    private func refreshShelf() async {
        if session.localMode {
            library.reload()
            await load()
            updateMessage = "已刷新本地书架"
            return
        }
        library.reload()
        await checkUpdates()
    }

    /// 检查更新本地直连：逐书本地拉目录与书架总章数对比，
    /// 结果（总章数/最新章节/更新标记）写回后端书籍信息；
    /// 不再用后端 checkChapterUpdates 代扫。
    private func checkUpdates() async {
        guard let client = session.client else { return }
        guard !updateChecking else { return }
        updateChecking = true
        updateMessage = nil
        updateProgress = "正在检查更新…"
        defer {
            updateChecking = false
            updateProgress = nil
        }
        let targets = Array(books.filter {
            !$0.isLocalUpload && !$0.origin.isEmpty && localImportedBook(for: $0) == nil
        }.prefix(30))
        guard !targets.isEmpty else {
            updateMessage = "书架里没有可检查更新的连载书"
            return
        }
        var updated: [(name: String, added: Int)] = []
        var failed = 0
        var checked = 0
        // 每批 4 本并发本地拉目录。
        for batchStart in stride(from: 0, to: targets.count, by: 4) {
            if Task.isCancelled { return }
            let batch = Array(targets[batchStart..<min(batchStart + 4, targets.count)])
            let results = await withTaskGroup(
                of: (Book, Int, String)?.self
            ) { group in
                for book in batch {
                    group.addTask { @MainActor in
                        let provider = BackendReaderDataProvider(
                            book: book, client: client)
                        guard let chapters = try? await provider.chapters(),
                              !chapters.isEmpty else { return nil }
                        return (book, chapters.count,
                                chapters.last?.title ?? "")
                    }
                }
                var collected: [(Book, Int, String)?] = []
                for await result in group { collected.append(result) }
                return collected
            }
            for result in results {
                checked += 1
                updateProgress = "正在检查更新：已检查 \(checked)/\(targets.count) 本"
                guard let (book, total, latest) = result else {
                    failed += 1
                    continue
                }
                let added = total - book.totalChapterNum
                if added > 0 || book.totalChapterNum == 0 {
                    var changed = book
                    changed.totalChapterNum = total
                    if !latest.isEmpty {
                        changed.latestChapterTitle = latest
                    }
                    changed.hasUpdate = added > 0
                    changed.newChapterCount = max(0, added)
                    _ = try? await client.saveBook(changed)
                    if added > 0 {
                        updated.append((book.name, added))
                    }
                }
            }
        }
        var lines: [String] = []
        if updated.isEmpty {
            lines.append("没有发现新章节")
        } else {
            lines.append("\(updated.count) 本有更新：")
            for book in updated.prefix(6) {
                lines.append("· \(book.name) +\(book.added) 章")
            }
        }
        if failed > 0 {
            lines.append("\(failed) 本检查失败")
        }
        updateMessage = lines.joined(separator: "\n")
        await load()
    }

    private var ungroupedCount: Int { cachedUngroupedCount }

    private var visibleBooks: [Book] { cachedVisibleBooks }

    /// PF-11/PF-41：只在 books/activeGroup/shelfQuery 变化时重算一次。
    private static func computeVisibleBooks(books: [Book], activeGroup: Int, query: String) -> [Book] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let grouped: [Book]
        if activeGroup == 0 {
            grouped = books
        } else if activeGroup == -1 {
            grouped = books.filter { $0.group == 0 }
        } else {
            grouped = books.filter { $0.group == activeGroup }
        }
        let filtered = key.isEmpty ? grouped : grouped.filter {
            $0.name.localizedCaseInsensitiveContains(key) || $0.author.localizedCaseInsensitiveContains(key)
        }
        return filtered.sorted {
            if $0.durChapterTime != $1.durChapterTime { return $0.durChapterTime > $1.durChapterTime }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func recomputeVisibleBooks() {
        cachedVisibleBooks = Self.computeVisibleBooks(books: books, activeGroup: activeGroup, query: shelfQuery)
        cachedUngroupedCount = books.reduce(0) { $0 + ($1.group == 0 ? 1 : 0) }
        cachedContinueBook = cachedVisibleBooks.first { $0.durChapterTime > 0 } ?? cachedVisibleBooks.first
    }

    private var pagedBooks: [Book] {
        Array(visibleBooks.prefix(displayLimit))
    }

    private func loadMoreIfNeeded(_ book: Book) {
        guard book.id == pagedBooks.last?.id, pagedBooks.count < visibleBooks.count else { return }
        displayLimit += 60
    }

    private var cacheKey: String {
        let base = session.client?.baseURL.absoluteString ?? "local"
        return base + "|" + session.username
    }

    private var continueBook: Book? { cachedContinueBook }

    /// 只认本机 LocalLibrary 中的书；不使用后端 origin 猜本地书。
    private func localImportedBook(for book: Book) -> LocalBook? {
        localLookup[book.bookUrl] ?? ShelfBridge.localBook(for: book.bookUrl)
    }

    private func coverURL(for book: Book) -> URL? {
        if let local = localImportedBook(for: book) {
            return LocalLibrary.shared.coverURL(for: local)
        }
        if session.localMode {
            // PF-41：先查本地分支的 lookup/sources 字典，找不到再线性查。
            if book.bookUrl.hasPrefix(ShelfBridge.prefix),
               let local = localLookup[book.bookUrl] {
                return LocalLibrary.shared.coverURL(for: local)
            }
            if let source = sourceLookup[book.bookUrl] {
                return LocalSourceShelf.shared.coverURL(for: source)
            }
            return ShelfBridge.coverURL(for: book.bookUrl)
        }
        return session.client?.coverURL(for: book)
    }

    private func load() async {
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        let task = Task {
            await performLoad(generation: generation)
        }
        loadTask = task
        await task.value
    }

    /// PF-11：书架首屏单独 15 秒超时（默认 40 秒太久）：超时即报错并
    /// fallback 到快照，不再白转 40 秒。
    private func withShelfTimeout<T>(_ work: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                throw APIError(message: "书架加载超时（15 秒），请检查网络后重试")
            }
            guard let result = try await group.next() else {
                throw APIError(message: "书架加载失败")
            }
            group.cancelAll()
            return result
        }
    }

    /// 问题1 恢复目标同源：书架卡显示与继续阅读恢复目标
    /// 必须同一份进度。旧版书架只显 getBookshelf 的
    /// durChapterIndex，恢复目标却由本地快照/远端按时间戳
    /// 竞选，卡片显第1章、点进去跳第5章。加载时按恢复
    /// 竞选同口径（快照 updatedAt >= 书架时间）把本地
    /// 快照合并进书架记录，卡片即恢复目标；远端更新时
    /// 开章横幅跟随属跨设备同步，保留。
    private func mergingLocalProgressSnapshots(
        _ input: [Book]
    ) -> [Book] {
        input.map { book in
            guard let snap = ReaderCache.loadLocalProgress(
                      bookUrl: book.bookUrl),
                  snap.updatedAt >= book.durChapterTime else {
                return book
            }
            var merged = book
            merged.durChapterIndex = max(0, snap.index)
            merged.durChapterPos = snap.position
            merged.durChapterTime = snap.updatedAt
            if !snap.chapterTitle.isEmpty {
                merged.durChapterTitle = snap.chapterTitle
            }
            return merged
        }
    }

    private func performLoad(generation: Int) async {
        guard !Task.isCancelled else { return }
        if session.localMode {
            if generation == loadGeneration { loading = books.isEmpty }
            let snapshot = ShelfBridge.snapshot()
            books = mergingLocalProgressSnapshots(snapshot.books)
            localLookup = snapshot.lookup
            sourceLookup = snapshot.sources
            resetEmptyUngroupedSelection(books)
            groups = snapshot.groups
            if activeGroup != 0, activeGroup != -1,
               !groups.contains(where: { $0.groupId == activeGroup }) {
                activeGroup = 0
            }
            recomputeVisibleBooks()
            if generation == loadGeneration { loading = false }
            return
        }
        guard let client = session.client else { return }
        let localSnapshot = ShelfBridge.snapshot()
        localLookup = localSnapshot.lookup
        var localOnly = localSnapshot.books.filter { localSnapshot.lookup[$0.bookUrl] != nil }
        for index in localOnly.indices { localOnly[index].group = 0 }
        if books.isEmpty { books = mergingLocalProgressSnapshots(localOnly) }
        if generation == loadGeneration {
            loading = true
            error = nil
        }
        do {
            // PF-11 分步赋值：书架列表先回先显示，不再等分组；
            // 分组后回再补，分组失败用缓存分组或空分组兜底，不丢已回的书架。
            let fetchedBooks = try await withShelfTimeout { try await client.bookshelf() }
            guard !Task.isCancelled, generation == loadGeneration else { return }
            // 后端账号仍管理远端书架；本机导入书独立合并，不写入远端书架。
            books = mergingLocalProgressSnapshots(localOnly + fetchedBooks)
            resetEmptyUngroupedSelection(books)
            recomputeVisibleBooks()
            do {
                let fetchedGroups = try await withShelfTimeout { try await client.groups() }
                guard !Task.isCancelled, generation == loadGeneration else { return }
                groups = ShelfBridge.orderedGroups(
                    fetchedGroups.filter { $0.groupId != 0 },
                    scope: ShelfBridge.orderScope(session: session),
                    local: false
                )
            } catch {
                // 分组抖动不拖垮首屏：已有分组不动；没有才用快照分组兜底。
                if groups.isEmpty, let cached = ShelfSnapshotCache.load(key: cacheKey) {
                    groups = cached.groups.filter { $0.groupId != 0 }
                }
            }
            if activeGroup != 0, activeGroup != -1,
               !groups.contains(where: { $0.groupId == activeGroup }) {
                activeGroup = 0
                recomputeVisibleBooks()
            }
            ShelfSnapshotCache.saveInBackground(books: books, groups: groups, key: cacheKey)
            if generation == loadGeneration { loading = false }
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            let remoteBooks = books.filter { localSnapshot.lookup[$0.bookUrl] == nil && localImportedBook(for: $0) == nil }
            books = mergingLocalProgressSnapshots(localOnly + remoteBooks)
            recomputeVisibleBooks()
            self.error = error.localizedDescription
            errorFromLoad = true
            loading = false
        }
    }
}

// MARK: - 卡片

private struct ContinueReadingCard: View {
    let book: Book
    let coverURL: URL?
    let localBook: LocalBook?
    let sourceBook: LocalSourceBook?
    @Environment(\.appPalette) private var palette
    @State private var showReader = false
    @State private var coverFrame: CGRect?
    @State private var zoomImage: UIImage?

    var body: some View {
        Button {
            zoomImage = coverURL.flatMap { CoverCache.shared.cached($0) }
            // 1.9.142：点封面/「继续阅读」字同一条路——封面从原位放大
            // 至全屏、淡出露阅读页（CoverZoomOverlay 先挂动画层再呈现）。
            CoverZoomOverlay.shared.open(CoverZoomRequest(
                key: book.bookUrl, title: book.name, coverURL: coverURL,
                image: zoomImage, sourceFrame: coverFrame, cornerRadius: 6
            )) { showReader = true }
        } label: {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(book.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(book.kind.isEmpty ? book.author : "\(book.author) · \(book.kind)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(book.totalChapterNum > 0
                         ? "第 \(book.durChapterIndex + 1) 章 · 共 \(book.totalChapterNum) 章"
                         : (book.durChapterTitle.isEmpty ? "上次读到第 \(book.durChapterIndex + 1) 章" : "上次读到：\(book.durChapterTitle)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                    if book.totalChapterNum > 0 {
                        HStack(spacing: 8) {
                            ReadingProgressBar(value: book.progressFraction).frame(width: 110)
                            Text("\(Int(book.progressFraction * 100))%")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 4)
                    }
                    Text("继续阅读")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Color.primary, in: Capsule())
                        .padding(.top, 10)
                }
                Spacer(minLength: 0)
                CoverImage(url: coverURL, name: book.name)
                    .frame(width: 94, height: 126)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 6)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                        coverFrame = $0
                        CoverFrameRegistry.shared.register(key: book.bookUrl, frame: $0, cornerRadius: 6)
                    }
            }
            .padding(20)
            .background(palette.cardFill,
                        in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(PressableCardStyle())
        .fullScreenCover(isPresented: $showReader) {
            BookOpeningView(
                coverURL: coverURL,
                title: book.name,
                key: book.bookUrl,
                sourceFrame: coverFrame,
                coverImage: zoomImage,
                cornerRadius: 6
            ) {
                if let localBook {
                    ReaderView(localFileBook: localBook)
                } else if let sourceBook {
                    if sourceBook.mediaType != 0 {
                        LocalMediaBrowserView(book: sourceBook.searchBook)
                    } else {
                        AdaptiveLocalReader(localBook: sourceBook.searchBook)
                    }
                } else {
                    ReaderView(book: book)
                }
            }
        }
        // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
        .transaction { $0.disablesAnimations = true }
    }
}

private struct BookCard: View {
    let book: Book
    let coverURL: URL?
    var progressStyle = "bar"
    /// 五期书架区域 CSS（空表 = 现有行为）。
    var cssSheet = ReaderCSSSheet()
    var cssDark = false

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(
            text: book.name, count: book.unreadCount, dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            extra: ["name": book.name, "author": book.author,
                    "kind": book.kind])
    }
    private var cardStyle: ReaderCSSStyle {
        cssSheet.resolve(part: nil, context: cssContext, baseFontSize: 16)
    }
    private var titleStyle: ReaderCSSStyle {
        cssSheet.resolve(part: "title", context: cssContext, baseFontSize: 16)
    }
    private var authorStyle: ReaderCSSStyle {
        cssSheet.resolve(part: "author", context: cssContext, baseFontSize: 16)
    }

    var body: some View {
        ReaderCSSCardSurface(style: cardStyle) {
        VStack(alignment: .leading, spacing: 6) {
            // 固定 3:4 容器：不管封面原图是什么比例都只做等比裁切，绝不拉伸，
            // 卡片高度也保持一致（1600×2678 这类长图不会把网格撑歪）。
            Color.clear
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .overlay {
                    CoverImage(url: coverURL, name: book.name)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if book.unreadCount > 0 {
                        Text(book.unreadCount > 99 ? "99+" : "\(book.unreadCount)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.red, in: Capsule())
                            .padding(5)
                    }
                }
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
            Text(titleStyle.contentText ?? book.name)
                .font(ReaderCSSRegionValues(style: titleStyle, baseFontSize: 13).font ?? .footnote.weight(.semibold))
                .foregroundStyle(titleStyle.swiftUIColor("color") ?? .primary)
                .lineLimit(ReaderCSSRegionValues(style: titleStyle, baseFontSize: 13).lineLimit ?? 2, reservesSpace: true)
                .multilineTextAlignment(.leading)
            Text(authorStyle.contentText
                 ?? (book.kind.isEmpty ? book.author : "\(book.author) · \(book.kind)"))
                .font(ReaderCSSRegionValues(style: authorStyle, baseFontSize: 11).font ?? .caption2)
                .foregroundStyle(authorStyle.swiftUIColor("color") ?? .secondary)
                .lineLimit(1)
            // 1.9.112（第 1 条）：网格卡片补“最新：”更新行，有更新时紫色；
            // 列表行 1.9.96 已有。只在有更新且有最新章标题时显示，没更新
            // 的卡片高度不变；有更新的卡片多一行，所在行会变高。
            if book.hasUpdate, !book.latestChapterTitle.isEmpty {
                Text("最新：\(book.latestChapterTitle)")
                    .font(.caption2)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
            }
            if book.totalChapterNum > 0 {
                ShelfProgressView(value: book.progressFraction, style: progressStyle)
                if progressStyle == "bar" {
                    Text("已读 \(Int(book.progressFraction * 100))%")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("章节数待同步")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        }
    }
}

private struct BookRow: View {
    let book: Book
    let coverURL: URL?
    var progressStyle = "bar"
    /// 五期书架区域 CSS（空表 = 现有行为）。
    var cssSheet = ReaderCSSSheet()
    var cssDark = false

    private var cssContext: ReaderCSSContext {
        ReaderCSSContext(
            text: book.name, count: book.unreadCount, dark: cssDark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            extra: ["name": book.name, "author": book.author,
                    "kind": book.kind])
    }
    private var cardStyle: ReaderCSSStyle {
        cssSheet.resolve(part: nil, context: cssContext, baseFontSize: 16)
    }
    private var titleStyle: ReaderCSSStyle {
        cssSheet.resolve(part: "title", context: cssContext, baseFontSize: 16)
    }
    private var authorStyle: ReaderCSSStyle {
        cssSheet.resolve(part: "author", context: cssContext, baseFontSize: 16)
    }

    var body: some View {
        ReaderCSSCardSurface(style: cardStyle) {
        HStack(spacing: 12) {
            CoverImage(url: coverURL, name: book.name)
                .frame(width: 56, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(titleStyle.contentText ?? book.name)
                    .font(ReaderCSSRegionValues(style: titleStyle, baseFontSize: 15).font ?? .subheadline.weight(.semibold))
                    .foregroundStyle(titleStyle.swiftUIColor("color") ?? .primary)
                    .lineLimit(1)
                Text(authorStyle.contentText
                     ?? (book.kind.isEmpty ? book.author : "\(book.author) · \(book.kind)"))
                    .font(ReaderCSSRegionValues(style: authorStyle, baseFontSize: 12).font ?? .caption)
                    .foregroundStyle(authorStyle.swiftUIColor("color") ?? .secondary)
                    .lineLimit(1)
                // 1.9.96（第 11 条）：当前章节行改紫色；有更新时“最新：”行
                // 也用紫色高亮，否则灰色。最新章标题直接用后端/本地已有的
                // latestChapterTitle 字段，不另拉。
                if book.durChapterTime > 0 {
                    Text("已读：\(book.durChapterTitle.isEmpty ? "第 \(book.durChapterIndex + 1) 章" : book.durChapterTitle)")
                        .font(.caption2)
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                } else {
                    Text(book.totalChapterNum > 0 ? "共 \(book.totalChapterNum) 章" : "章节数待同步")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !book.latestChapterTitle.isEmpty {
                    Text("最新：\(book.latestChapterTitle)")
                        .font(.caption2)
                        .foregroundStyle(book.hasUpdate ? Color.primary : .secondary)
                        .lineLimit(1)
                }
                ShelfProgressView(value: book.progressFraction, style: progressStyle).padding(.top, 2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        }
    }
}

/// 书架进度图形（1.9.96，第 12 条）：bar / ring / percent 三档，
/// 默认 bar（现在的进度条），外观不变；ring 与 percent 在图形旁
/// 带已读 %，网格（BookCard）与列表（BookRow）共用同一份。
/// ContinueReadingCard 的进度条固定不变（模板继续阅读也是固定进度条）。
private struct ShelfProgressView: View {
    let value: Double
    let style: String

    var body: some View {
        switch style {
        case "ring":
            HStack(spacing: 6) {
                ZStack {
                    Circle().stroke(Color(uiColor: .systemFill), lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: min(1, max(0, value)))
                        .stroke(Color.primary, lineWidth: 3)
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 22, height: 22)
                Text("\(Int(value * 100))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case "percent":
            Text("已读 \(Int(value * 100))%")
                .font(.caption2)
                .foregroundStyle(.secondary)
        default:
            ReadingProgressBar(value: value)
        }
    }
}
