import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var session: Session
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var bundles: [SourceBundle] = []
    @State private var sources: [BookSourceRow] = []
    @State private var localBooks: [Book] = []
    @AppStorage("search.scope") private var scope = ""
    @AppStorage("search.group") private var groupScope = ""
    @AppStorage("search.source") private var sourceScope = ""
    @AppStorage("search.selectedSources") private var selectedSourceRaw = ""
    @AppStorage("search.precise") private var preciseSearch = false
    @AppStorage("search.concurrency") private var searchConcurrency = 6
    @State private var showScope = false
    @State private var showSourcePicker = false
    @State private var searching = false
    @State private var error: String?
    @State private var sourceError: String?
    @State private var searched = false
    @State private var currentKey = ""
    @State private var stream = SearchStream()
    @State private var timeoutTask: Task<Void, Never>?

    private let columns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                if !localMatches.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("本地书架").font(.headline).padding(.horizontal, 20)
                        ForEach(localMatches) { book in
                            NavigationLink(value: book) {
                                HStack(spacing: 12) {
                                    CoverImage(url: session.client?.coverURL(for: book), name: book.name)
                                        .frame(width: 40, height: 54)
                                        .clipShape(RoundedRectangle(cornerRadius: 5))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(book.name).font(.subheadline)
                                        Text(book.author).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 8)
                }
                if let error, hits.isEmpty {
                    ErrorState(message: error) { runSearch() }
                } else if hits.isEmpty {
                    EmptyStateView(
                        icon: searching ? "magnifyingglass" : "sparkle.magnifyingglass",
                        title: searching ? "正在搜索…" : (searched ? "没有找到" : "搜索书籍"),
                        message: searching ? "多个书源并发搜索，结果会陆续出现。" : "输入书名或作者，回车开始跨书源搜索。"
                    )
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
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
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("搜索")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "书名 / 作者")
            .onSubmit(of: .search) { runSearch() }
            .toolbar { toolbar }
            .task {
                await loadBundles()
                if let client = session.client {
                    localBooks = ((try? await client.bookshelf()) ?? []).filter { $0.origin.hasPrefix("local://") }
                }
            }
            .onAppear {
                if !bundles.isEmpty {
                    Task { await loadBundles() }
                }
            }
            .onDisappear { stream.stop() }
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
                        stream.stop()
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

    private var localMatches: [Book] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        return localBooks.filter {
            $0.name.localizedCaseInsensitiveContains(key) || $0.author.localizedCaseInsensitiveContains(key)
        }
    }

    private var selectedSourceUrls: [String] {
        selectedSourceRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    private func coverURL(for hit: SearchHit) -> URL? {
        session.client?.coverProxyURL(path: hit.coverUrl)
    }

    private func loadBundles() async {
        guard let client = session.client else { return }
        async let bundleList = client.sourceBundles()
        async let sourceList = client.sourceList()
        bundles = (try? await bundleList) ?? []
        sources = (try? await sourceList) ?? []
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
        let alive = Set(sources.filter(\.enabled).map(\.bookSourceUrl))
        let saved = selectedSourceRaw.split(separator: "\n").map(String.init)
        let filtered = saved.filter { alive.contains($0) }
        if filtered != saved { selectedSourceRaw = filtered.joined(separator: "\n") }
    }

    private func runSearch() {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !searching, let client = session.client else { return }
        searching = true
        searched = true
        error = nil
        sourceError = nil
        hits = []
        currentKey = key
        stream.start(
            baseURL: client.baseURL,
            token: client.token,
            key: key,
            bundle: scope.isEmpty ? nil : scope,
            group: groupScope.isEmpty ? nil : groupScope,
            sourceUrl: sourceScope.isEmpty ? nil : sourceScope,
            sourceUrls: selectedSourceUrls,
            concurrency: searchConcurrency,
            onBooks: { books in
                append(books)
            },
            onEnd: {
                searching = false
                // 有结果就保留；只有一条结果都没有时才把书源错误当成整页错误。
                if hits.isEmpty, error == nil, let message = sourceError {
                    error = message
                }
            },
            onSourceError: { message in
                // 单个书源连不上：只记下来，不打断其他书源，也不清掉已出的结果。
                sourceError = message
            },
            onError: { message in
                if hits.isEmpty {
                    error = message
                } else {
                    sourceError = message
                }
                searching = false
            }
        )
    }

    private func append(_ books: [SearchHit]) {
        var seen = Set(hits.map { "\($0.origin)::\($0.bookUrl)" })
        var next = hits
        for book in books {
            if preciseSearch {
                let name = book.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let author = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = currentKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard name.caseInsensitiveCompare(key) == .orderedSame
                        || author.caseInsensitiveCompare(key) == .orderedSame else { continue }
            }
            let identity = "\(book.origin)::\(book.bookUrl)"
            if seen.contains(identity) { continue }
            seen.insert(identity)
            next.append(book)
        }
        hits = next
    }

    @ViewBuilder
    private var statusFooter: some View {
        if searching {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在搜索其他书源…")
                Spacer()
                Button("停止") {
                    stream.stop()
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
