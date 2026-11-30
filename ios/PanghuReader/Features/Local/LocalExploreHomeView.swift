import SwiftUI

/// 本地发现页：按导入批次展示本地书源，点书源进入该源的本地搜索。
struct LocalExploreHomeView: View {
    @ObservedObject private var sourceStore = OfflineSourceStore.shared
    @ObservedObject private var fileStore = LocalSourcesStore.shared

    @State private var expanded: Set<String> = []
    @State private var limits: [String: Int] = [:]
    @State private var showSearchSheet = false
    @State private var showSourcePicker = false
    @State private var showDeleteAll = false
    @AppStorage("local.search.selectedSources") private var selectedSources = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    searchCard
                    if !sourceStore.sources.isEmpty {
                        Text("书源")
                            .font(.headline)
                            .padding(.horizontal, 20)
                        ForEach(fileStore.files) { file in
                            let sources = sourceStore.sources.filter { $0.fileID == file.id }
                            if !sources.isEmpty {
                                batch(file, sources: sources)
                            }
                        }
                    } else {
                        emptyState
                    }
                }
                .padding(.bottom, 28)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationBarHidden(true)
            .sheet(isPresented: $showSearchSheet) {
                NavigationStack {
                    OfflineSearchView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showSearchSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showSourcePicker) {
                LocalSearchSourcePicker(sources: sourceStore.executableSources, selectedRaw: $selectedSources)
            }
            .confirmationDialog("删除全部本地书源？", isPresented: $showDeleteAll, titleVisibility: .visible) {
                Button("全部删除", role: .destructive) {
                    for file in fileStore.files { fileStore.delete(file) }
                    sourceStore.reload()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("发现")
                .font(.largeTitle.bold())
            Spacer()
            Button {
                showSearchSheet = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 21))
                    .frame(width: 44, height: 44)
                    .panghuGlass(cornerRadius: 15)
            }
            .buttonStyle(.plain)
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
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private var searchCard: some View {
        Button {
            showSearchSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                Text("搜索本地书源里的书")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 20)
        }
        .buttonStyle(.plain)
    }

    private func batch(_ file: LocalSourceFile, sources: [OfflineSource]) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    if expanded.contains(file.id) { expanded.remove(file.id) }
                    else { expanded.insert(file.id) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: expanded.contains(file.id) ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(file.name).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text("\(sources.count) 个书源")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { sources.allSatisfy { sourceStore.isEnabled($0) } },
                    set: { enabled in
                        for source in sources { sourceStore.setEnabled(source, enabled: enabled) }
                    }
                ))
                .labelsHidden()
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if expanded.contains(file.id) {
                let limit = limits[file.id] ?? 20
                let shown = Array(sources.prefix(limit))
                ForEach(shown) { source in
                    NavigationLink {
                        OfflineSearchView(initialSourceID: source.bookSourceUrl)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "globe").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.name).font(.subheadline).lineLimit(1)
                                Text(source.group.isEmpty ? "未分组" : source.group)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if source.bookSourceUrl == shown.last?.bookSourceUrl,
                           shown.count < sources.count {
                            limits[file.id] = limit + 20
                        }
                    }
                }
                if shown.count < sources.count {
                    Button("加载更多（\(shown.count)/\(sources.count)）") {
                        limits[file.id] = limit + 20
                    }
                    .font(.caption)
                }
            }
        }
        .padding(.horizontal, 20)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.secondary)
            Text("还没有导入本地书源")
                .font(.headline)
            Text("导入书源后，这里会按批次显示；点书源即可用该源搜索。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            NavigationLink {
                LocalSourcesView()
            } label: {
                Label("去导入书源", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
        .padding(.top, 80)
    }
}
