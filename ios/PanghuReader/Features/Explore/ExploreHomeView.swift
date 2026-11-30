import SwiftUI

/// 发现页：按 Legado 的结构，先展示“分类与榜单”的来源列表，再进入具体书源的发现页。
struct ExploreHomeView: View {
    @EnvironmentObject private var session: Session
    @State private var sources: [BookSourceRow] = []
    @State private var loading = true
    @State private var error: String?
    @State private var includeDisabled = false
    @State private var expandedBundles: Set<String> = []
    @State private var showSourcePicker = false
    @State private var showSearchSheet = false
    @State private var showDeleteAll = false
    @AppStorage("search.selectedSources") private var selectedSources = ""

    private var visibleSources: [BookSourceRow] {
        sources
            .filter { (includeDisabled || $0.enabled) && !$0.invalid }
            .sorted {
                if $0.bookSourceGroup != $1.bookSourceGroup {
                    return $0.bookSourceGroup.localizedStandardCompare($1.bookSourceGroup) == .orderedAscending
                }
                return $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending
            }
    }

    private var groupedSources: [(String, [BookSourceRow])] {
        Dictionary(grouping: visibleSources, by: { $0.bundle.isEmpty ? "未归类" : $0.bundle })
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    introCard
                    sectionHeading
                    if loading && sources.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    } else if let error, sources.isEmpty {
                        ErrorState(message: error) { Task { await load() } }
                            .padding(.top, 30)
                    } else if visibleSources.isEmpty {
                        emptyState
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(groupedSources, id: \.0) { bundle, items in
                                Button {
                                    if expandedBundles.contains(bundle) {
                                        expandedBundles.remove(bundle)
                                    } else {
                                        expandedBundles.insert(bundle)
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: expandedBundles.contains(bundle) ? "chevron.down" : "chevron.right")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 12)
                                        Image(systemName: "shippingbox")
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(bundle).font(.subheadline.weight(.medium)).lineLimit(1)
                                            Text("\(items.count) 个书源")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(14)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                                .buttonStyle(.plain)

                                if expandedBundles.contains(bundle) {
                                    ForEach(items) { source in
                                        NavigationLink {
                                            SourceExploreView(source: source)
                                        } label: {
                                            sourceRow(source)
                                        }
                                        .buttonStyle(.plain)
                                        .padding(.leading, 16)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 6)
                    }
                }
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 28)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationBarHidden(true)
            .task { await load() }
            .refreshable { await load() }
            .sheet(isPresented: $showSearchSheet) {
                NavigationStack {
                    SearchView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showSearchSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showSourcePicker) {
                BackendSearchSourcePicker(sources: sources, selectedRaw: $selectedSources)
            }
            .confirmationDialog("删除全部书源？", isPresented: $showDeleteAll, titleVisibility: .visible) {
                Button("全部删除", role: .destructive) {
                    Task {
                        try? await session.client?.deleteAllBookSources()
                        await load()
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Text("发现")
                    .font(.largeTitle.bold())
                Spacer()
                Button {
                    showSearchSheet = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 21, weight: .regular))
                        .frame(width: 44, height: 44)
                        .panghuGlass(cornerRadius: 15)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索")
                Menu {
                    Button {
                        showSourcePicker = true
                    } label: {
                        Label("选择搜索书源", systemImage: "checklist")
                    }
                    Button(role: .destructive) {
                        showDeleteAll = true
                    } label: {
                        Label("全部删除书源", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 21))
                        .frame(width: 44, height: 44)
                        .panghuGlass(cornerRadius: 15)
                }

                Menu {
                    NavigationLink {
                        SearchView()
                    } label: {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                    NavigationLink {
                        SourcesView()
                    } label: {
                        Label("书源管理", systemImage: "network")
                    }
                    Button {
                        Task { await load() }
                    } label: {
                        Label("刷新发现", systemImage: "arrow.clockwise")
                    }
                    Toggle("包含已停用书源", isOn: $includeDisabled)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        )
                }
                .accessibilityLabel("发现选项")
            }
            Text("下一本好书，在这里遇见")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 24)
    }

    private var introCard: some View {
        NavigationLink {
            SourcesView()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "books.vertical")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.blue)
                    .frame(width: 46, height: 46)
                    .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text("从喜欢的书源开始")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("浏览分类与榜单，发现更多故事")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
    }

    private var sectionHeading: some View {
        HStack {
            Text("分类与榜单").font(.headline)
            Spacer()
            Text("\(visibleSources.count) 个书源")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.top, 26)
        .padding(.bottom, 10)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "safari")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.secondary)
            Text("暂无发现书源").font(.headline)
            Text("添加带有发现分类的书源，即可在这里浏览书籍。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            NavigationLink {
                SourcesView()
            } label: {
                Label("添加书源", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 36)
        .padding(.top, 50)
    }

    private func sourceRow(_ source: BookSourceRow) -> some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.blue.opacity(0.10))
                Text(String(source.bookSourceName.prefix(1)))
                    .font(.headline)
                    .foregroundStyle(.blue)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 4) {
                Text(source.bookSourceName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle(source))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func subtitle(_ source: BookSourceRow) -> String {
        let parts = [source.bookSourceGroup, source.bundle]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? source.bookSourceUrl : parts.joined(separator: " · ")
    }

    private func load() async {
        guard let client = session.client else {
            loading = false
            return
        }
        loading = true
        do {
            sources = try await client.sourceList()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}
