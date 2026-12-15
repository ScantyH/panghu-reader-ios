import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var session: Session
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var bundles: [SourceBundle] = []
    @State private var sources: [BookSourceRow] = []
    @State private var shelfBooks: [Book] = []
    @AppStorage("search.scope") private var scope = ""
    @AppStorage("search.group") private var groupScope = ""
    @AppStorage("search.source") private var sourceScope = ""
    @AppStorage("search.selectedSources") private var selectedSourceRaw = ""
    @AppStorage("search.precise") private var preciseSearch = false
    @AppStorage("search.concurrency") private var searchConcurrency = 4
    /// 1.9.97：搜索历史（第 14 条），后端与本地搜索共用同一份。
    @AppStorage("search.history") private var searchHistoryRaw = ""
    private var searchHistory: [String] { SearchHistoryStore.history(from: searchHistoryRaw) }
    @State private var showScope = false
    @State private var showSourcePicker = false
    @State private var searching = false
    @State private var error: String?
    @State private var sourceError: String?
    @State private var searched = false
    @State private var currentKey = ""
    @ObservedObject private var sourceStore = OfflineSourceStore.shared
    // PF-13：持久化去重集合与书架索引，随 hits 增量维护，不再每批重建/
    // 线性扫。seenHitIDs 必须在新搜索开始时同步清空（见 resetResults），
    // 否则旧搜索结果会污染新搜索；书架索引与书架绑定，不随搜索清空。
    @State private var seenHitIDs: Set<String> = []
    @State private var shelfURLSet: Set<String> = []
    @State private var shelfNameAuthorSet: Set<String> = []
    /// 超大单批的剩余部分：每批最多并入 50 本，余量 100ms 后再并入。
    @State private var pendingHits: [SearchHit] = []
    @State private var appendFlushTask: Task<Void, Never>?
    /// PF-20：进行中的 loadBundles() 复用，.task 重跑或重复进入时不再
    /// 并发拉两份书源列表。
    @State private var loadBundlesTask: Task<Void, Never>?
    /// 结果总数软上限 500 本。
    @State private var hitLimitReached = false

    /// 1.9.106（第 22 条）：搜索结果网格按实际宽度算列数（见 iPadLayout），
    /// iPhone 宽度算出来正好是现在的 3 列，外观不变。
    private func searchGridColumns(for width: CGFloat) -> [GridItem] {
        iPadLayout.gridColumns(for: width, compact: false, spacing: 14)
    }

    var body: some View {
        NavigationStack {
            // 1.9.106：GeometryReader 量实际宽度（分屏/旋转后会变）。
            GeometryReader { geo in
                let gridWidth = max(280, geo.size.width - 40)
                ScrollView {
                // 六期 search 区域：无自定义文档时 fallback 原生逐字不变。
                LayoutAreaHost(
                    area: .search,
                    slots: [
                        LayoutSlot.when(!hits.isEmpty, "results") {
                            resultsGrid(gridWidth: gridWidth)
                        },
                        LayoutSlot.when(
                            !searching && !searchHistory.isEmpty
                                && query.trimmingCharacters(
                                    in: .whitespacesAndNewlines).isEmpty,
                            "history") {
                            searchHistorySection
                        },
                        LayoutSlot("footer") { statusFooter },
                    ],
                    context: searchLayoutContext
                ) {
                    searchContent(gridWidth: gridWidth)
                }
                .readerCSSRegion(.explore, part: "body", extra: ["mode": "search", "query": query, "count": String(hits.count)])
                }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("搜索")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "书名 / 作者")
            .onSubmit(of: .search) { runSearch() }
            .task {
                // PF-20：书架与书源列表并行拉，不再串行等 loadBundles 结束；
                // .onAppear 的重复 loadBundles() 已删，只留 .task。
                // 注意 .task 取消语义：视图消失会取消这里的等待，但
                // loadBundlesTask 是非结构化任务，会跑完再写回状态——
                // 写回已消失视图的 @State 是无害的，下次进入 .task 重跑。
                async let loadedBundles: Void = loadBundles()
                async let loadedShelf: [Book] = fetchShelfBooks()
                await loadedBundles
                shelfBooks = await loadedShelf
                // 书架晚到：在架书可能已在 shelfBooks 为空时混入结果，
                // 这里补一次过滤（只在已有结果时跑一次）。
                if !hits.isEmpty { refilterHitsAgainstShelf() }
            }
            .onDisappear {
                sourceStore.cancelSearch()
                searching = false
            }
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
            .sheet(isPresented: $showSourcePicker) {
                BackendSearchSourcePicker(
                    sources: sources,
                    selectedRaw: $selectedSourceRaw
                )
            }
            .sheet(isPresented: $showScope) {
                SearchScopeSheet(
                    bundles: bundles,
                    sources: sources,
                    scope: $scope,
                    groupScope: $groupScope,
                    sourceScope: $sourceScope,
                    selectedRaw: $selectedSourceRaw
                )
            }
            }
        }
    }

    private var searchLayoutContext: LayoutContext {
        var context = LayoutContext(area: .search)
        context.params = [
            "query": .string(query),
            "count": .number(Double(hits.count)),
            "searching": .bool(searching),
        ]
        return context
    }

    @ViewBuilder
    private func searchContent(gridWidth: CGFloat) -> some View {
                if let error, hits.isEmpty {
                    ErrorState(message: error) { runSearch() }
                } else if hits.isEmpty {
                    VStack(spacing: 0) {
                        EmptyStateView(
                            icon: searching ? "magnifyingglass" : "sparkle.magnifyingglass",
                            title: searching ? "正在搜索…" : (searched ? "没有找到" : "搜索书籍"),
                            message: searching ? "多个书源并发搜索，结果会陆续出现。" : "输入书名或作者，回车开始跨书源搜索。"
                        )
                        if !searching, !searchHistory.isEmpty,
                           query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            searchHistorySection
                        }
                    }
                } else {
                    LazyVGrid(columns: searchGridColumns(for: gridWidth), alignment: .leading, spacing: 22) {
                        ForEach(hits) { hit in
                            NavigationLink(value: hit.asBook) {
                                SearchCard(hit: hit, coverURL: coverURL(for: hit))
                            }
                            .buttonStyle(PressableCardStyle())
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    statusFooter
                }
    }

    private func resultsGrid(gridWidth: CGFloat) -> some View {
        LazyVGrid(columns: searchGridColumns(for: gridWidth), alignment: .leading, spacing: 22) {
            ForEach(hits) { hit in
                NavigationLink(value: hit.asBook) {
                    SearchCard(hit: hit, coverURL: coverURL(for: hit))
                }
                .buttonStyle(PressableCardStyle())
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Toggle("精准搜索", isOn: $preciseSearch)
                Button {
                    showScope = true
                } label: {
                    Label("分组或书源 · \(scopeSummary)", systemImage: "scope")
                }
                NavigationLink {
                    SourcesView()
                } label: {
                    Label("书源管理", systemImage: "network")
                }
                if searching {
                    Button("停止搜索", systemImage: "stop.fill", role: .destructive) {
                        sourceStore.cancelSearch()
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

    private var scopeSummary: String {
        let selectedCount = selectedSourceRaw.split(separator: "\n").filter { !$0.isEmpty }.count
        if selectedCount > 0 { return "已选 \(selectedCount) 个书源" }
        if !scope.isEmpty { return scope }
        if !groupScope.isEmpty { return groupScope }
        if !sourceScope.isEmpty {
            return sources.first(where: { $0.bookSourceUrl == sourceScope })?.bookSourceName ?? "单个书源"
        }
        return "全部书源"
    }

    private var selectedSourceUrls: [String] {
        selectedSourceRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    private func coverURL(for hit: SearchHit) -> URL? {
        // 封面直连书源原图，不走后端代理。
        URL(string: hit.coverUrl)
    }

    private func fetchShelfBooks() async -> [Book] {
        guard let client = session.client else { return [] }
        return (try? await client.bookshelf()) ?? []
    }

    private func loadBundles() async {
        if let task = loadBundlesTask {
            await task.value
            return
        }
        let task = Task { await performLoadBundles() }
        loadBundlesTask = task
        await task.value
        loadBundlesTask = nil
    }

    private func performLoadBundles() async {
        guard let client = session.client else { return }
        async let bundleList = client.sourceBundles()
        async let sourceList = client.sourceList()
        bundles = (try? await bundleList) ?? []
        sources = (try? await sourceList) ?? []
        // 书源+密钥同步到本地，搜索在 App 本地直连执行。
        await BackendSourceSync.shared.sync(client: client)
        // 记住的范围如果已经被删除/改名，回到“全部书源”。
        if !scope.isEmpty, !bundles.contains(where: { $0.name == scope }) {
            scope = ""
        }
        if !groupScope.isEmpty,
           !sources.contains(where: { $0.bookSourceGroup == groupScope }) {
            groupScope = ""
        }
        if !sourceScope.isEmpty,
           !sources.contains(where: { $0.bookSourceUrl == sourceScope }) {
            sourceScope = ""
        }
        // 书源管理里的开关只决定“能不能用”，不覆盖用户在“书源选择”里的勾选：
        // 不再把已停用的源从选择里删掉，只在搜索时跳过。
    }

    private func runSearch(key overrideKey: String? = nil) {
        let key = (overrideKey ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let client = session.client else { return }
        let chosen = selectedSourceUrls
        // 搜索范围（批次/分组/单个书源）与书源多选互斥；范围在
        // 本地按后端拉下来的书源列表解析成 URL 集合，不再传服务端。
        let useScope = chosen.isEmpty
            && (!scope.isEmpty || !groupScope.isEmpty || !sourceScope.isEmpty)
        if chosen.isEmpty, !useScope {
            searched = true
            resetResults()
            searching = false
            error = "还没有选择搜索书源：请在发现页右上角 ⋯ →「书源选择」里勾选要搜的批次，再回来搜索"
            return
        }
        let enabledRows = sources.filter(\.enabled)
        let targetURLs: [String]
        if useScope {
            if !scope.isEmpty {
                targetURLs = enabledRows.filter { $0.bundle == scope }
                    .map(\.bookSourceUrl)
            } else if !groupScope.isEmpty {
                targetURLs = enabledRows.filter { $0.bookSourceGroup == groupScope }
                    .map(\.bookSourceUrl)
            } else {
                targetURLs = enabledRows.filter { $0.bookSourceUrl == sourceScope }
                    .map(\.bookSourceUrl)
            }
        } else if sources.isEmpty {
            targetURLs = chosen
        } else {
            let enabledURLs = Set(enabledRows.map(\.bookSourceUrl))
            targetURLs = chosen.filter { enabledURLs.contains($0) }
        }
        if targetURLs.isEmpty {
            searched = true
            resetResults()
            searching = false
            error = "所选书源都已在「书源管理」里停用，请先打开对应开关"
            return
        }
        searching = true
        searched = true
        error = nil
        sourceError = nil
        resetResults()
        currentKey = key
        SearchHistoryStore.record(key, raw: &searchHistoryRaw)
        // 后端模式全本地直连：先把书源+密钥同步到本地，再用本地
        // runtime 并行搜索（与本地模式同一套 searchStreaming）。
        Task {
            await BackendSourceSync.shared.sync(client: client)
            guard searching, currentKey == key else { return }
            CookieSync.syncAll {
                sourceStore.searchStreaming(
                    key,
                    sourceIDs: targetURLs,
                    concurrency: max(1, min(30, searchConcurrency)),
                    onBooks: { books in
                        guard searching, currentKey == key else { return }
                        append(books.map { book in
                            SearchHit(
                                bookUrl: book.bookUrl, name: book.name,
                                author: book.author, kind: book.kind,
                                coverUrl: book.coverUrl, origin: book.sourceID,
                                originName: book.sourceName, intro: book.intro)
                        })
                    },
                    onError: { message in
                        guard searching, currentKey == key else { return }
                        sourceError = message
                    },
                    onEnd: {
                        guard currentKey == key else { return }
                        searching = false
                        if hits.isEmpty, error == nil, let message = sourceError {
                            error = message
                        }
                    }
                )
            }
        }
    }

    /// PF-13：新搜索开始时清空去重集合、缓冲队列与上限标记；
    /// 书架索引不清空（书架没变），下次 append 继续复用。
    private func resetResults() {
        hits = []
        seenHitIDs = []
        pendingHits = []
        hitLimitReached = false
        appendFlushTask?.cancel()
        appendFlushTask = nil
    }

    private func rebuildShelfIndex() {
        shelfURLSet = Set(shelfBooks.map(\.bookUrl))
        shelfNameAuthorSet = Set(shelfBooks.map { "\($0.name.lowercased())|\($0.author.lowercased())" })
    }

    private func isOnShelf(_ book: SearchHit) -> Bool {
        if shelfURLSet.contains(book.bookUrl) { return true }
        return shelfNameAuthorSet.contains("\(book.name.lowercased())|\(book.author.lowercased())")
    }

    /// 书架晚到时的补过滤：去掉已混入的在架书，并同步去重集合。
    private func refilterHitsAgainstShelf() {
        rebuildShelfIndex()
        hits = hits.filter { !isOnShelf($0) }
        seenHitIDs = Set(hits.map { "\($0.origin)::\($0.bookUrl)" })
    }

    private func append(_ books: [SearchHit]) {
        if shelfURLSet.isEmpty, !shelfBooks.isEmpty { rebuildShelfIndex() }
        var admitted: [SearchHit] = []
        admitted.reserveCapacity(min(books.count, 50))
        var index = 0
        while index < books.count, admitted.count < 50 {
            let book = books[index]
            index += 1
            if hits.count + admitted.count >= 500 {
                hitLimitReached = true
                break
            }
            if preciseSearch {
                let name = book.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let author = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = currentKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard name.caseInsensitiveCompare(key) == .orderedSame
                        || author.caseInsensitiveCompare(key) == .orderedSame else { continue }
            }
            let identity = "\(book.origin)::\(book.bookUrl)"
            if seenHitIDs.contains(identity) { continue }
            if isOnShelf(book) { continue }
            seenHitIDs.insert(identity)
            admitted.append(book)
        }
        if index < books.count, !hitLimitReached {
            // 本批剩余未处理部分进缓冲队列，100ms 后继续并入。
            pendingHits.append(contentsOf: books[index...])
            schedulePendingFlush()
        }
        if !admitted.isEmpty {
            // 增量追加，不再全量复制 hits 再整体赋值。
            hits.append(contentsOf: admitted)
        }
    }

    private func schedulePendingFlush() {
        guard appendFlushTask == nil else { return }
        appendFlushTask = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            appendFlushTask = nil
            let queued = pendingHits
            pendingHits = []
            if !queued.isEmpty { append(queued) }
        }
    }

    /// 1.9.97：搜索历史（第 14 条）——没输关键词时列在空态下面，
    /// 点一下直接搜；只在真正开始搜索时记，不记没发出去的词。
    private var searchHistorySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("搜索历史").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("清除") { SearchHistoryStore.clear(raw: &searchHistoryRaw) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            ForEach(searchHistory, id: \.self) { word in
                Button {
                    query = word
                    runSearch(key: word)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                        Text(word).lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.left")
                            .foregroundStyle(.tertiary)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private var statusFooter: some View {
        if searching {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在搜索其他书源…")
                Spacer()
                Button("停止") {
                    sourceStore.cancelSearch()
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
        } else if hitLimitReached {
            Text("已显示前 500 条，缩小范围或换关键词")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .padding(.bottom, 20)
        } else if sourceError != nil {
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
}

private struct SearchScopeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let bundles: [SourceBundle]
    let sources: [BookSourceRow]
    @Binding var scope: String
    @Binding var groupScope: String
    @Binding var sourceScope: String
    @Binding var selectedRaw: String

    @State private var query = ""

    private var groups: [String] {
        Array(Set(sources.filter(\.enabled).map(\.bookSourceGroup).filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var visibleSources: [BookSourceRow] {
        let enabled = sources.filter(\.enabled)
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return enabled.sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }
        }
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return enabled
            .filter {
                $0.bookSourceName.localizedCaseInsensitiveContains(key)
                    || $0.bookSourceGroup.localizedCaseInsensitiveContains(key)
                    || $0.bookSourceUrl.localizedCaseInsensitiveContains(key)
            }
            .sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("全部书源", selected: scope.isEmpty && groupScope.isEmpty && sourceScope.isEmpty) {
                        select(bundle: "", group: "", source: "")
                    }
                }
                if !bundles.isEmpty {
                    Section("书源批次") {
                        ForEach(bundles) { bundle in
                            row(bundle.name, selected: scope == bundle.name) {
                                select(bundle: bundle.name, group: "", source: "")
                            }
                        }
                    }
                }
                if !groups.isEmpty {
                    Section("分组") {
                        ForEach(groups, id: \.self) { group in
                            row(group, selected: groupScope == group) {
                                select(bundle: "", group: group, source: "")
                            }
                        }
                    }
                }
                Section("单个书源") {
                    ForEach(visibleSources) { source in
                        row(source.bookSourceName, subtitle: source.bookSourceGroup,
                            selected: sourceScope == source.bookSourceUrl) {
                            select(bundle: "", group: "", source: source.bookSourceUrl)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "搜索书源")
            .navigationTitle("搜索范围")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func select(bundle: String, group: String, source: String) {
        selectedRaw = ""
        scope = bundle
        groupScope = group
        sourceScope = source
        dismiss()
    }

    private func row(_ title: String, subtitle: String = "", selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

private struct SearchCard: View {
    let hit: SearchHit
    let coverURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImage(url: coverURL, name: hit.name)
                .aspectRatio(3.0 / 4.0, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
            Text(hit.name)
                .font(.footnote.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
            Text(hit.author)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if !hit.originName.isEmpty {
                Text(hit.originName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }
}
