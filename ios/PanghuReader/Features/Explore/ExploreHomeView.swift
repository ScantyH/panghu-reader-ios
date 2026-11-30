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
    @State private var showSourcesSheet = false
    @State private var showBundlePicker = false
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
            .sheet(isPresented: $showSourcesSheet) {
                NavigationStack {
                    SourcesView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showSourcesSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showBundlePicker) {
                BackendBundlePicker(sources: sources, selectedRaw: $selectedSources)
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
                Menu {
                    Button {
                        showSourcesSheet = true
                    } label: {
                        Label("管理书源", systemImage: "network")
                    }
                    Button {
                        showBundlePicker = true
                    } label: {
                        Label("书源选择", systemImage: "checklist")
                    }
                    Button {
                        showSearchSheet = true
                    } label: {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 21))
                        .frame(width: 44, height: 44)
                        .panghuGlass(cornerRadius: 15)
                }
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
