import SwiftUI

/// Cay 孤岛书源搜索页（只搜 `.cay` 源）。原「发现」里的阅读3/Legado 搜索仍保留在独立页签。
/// 「孤岛」tab 直接用它（`MainTabView`），右上角「书源」进入 `CaySourcesView`。
/// 全屏覆盖打开阅读页（不走 NavigationStack push，避免系统返回键和 TabBar 残留）。
struct CayReaderTarget: Identifiable {
    let source: CayBookSource
    let book: CayBookMeta
    var id: String { source.id + "|" + book.id }
}

struct CaySearchView: View {
    @State private var query = ""
    @State private var results: [CaySearchHit] = []
    @State private var sources: [CayBookSource] = []
    @State private var searching = false
    @State private var error: String?
    @State private var showSources = false
    @State private var searchTask: Task<Void, Never>?
    @State private var readerTarget: CayReaderTarget?

    struct CaySearchHit: Identifiable {
        let sourceId: String
        let book: CayBookMeta
        var id: String { sourceId + "|" + book.id }
    }


    var body: some View {
        NavigationStack {
            List {
                if let error, !error.isEmpty {
                    Section {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if searching && results.isEmpty {
                    Section {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在搜索孤岛书源…").foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    if results.isEmpty && !searching && searchedOnce && error == nil {
                        Text("没有找到《\(query)》").foregroundStyle(.secondary).font(.callout)
                    }
                    ForEach(results) { hit in
                        Button {
                            if let source = sources.first(where: { $0.id == hit.sourceId }) {
                                readerTarget = CayReaderTarget(source: source, book: hit.book)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: URL(string: hit.book.cover)) { phase in
                                    if let image = phase.image {
                                        image.resizable().scaledToFill()
                                    } else {
                                        RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                                    }
                                }
                                .frame(width: 44, height: 60)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(hit.book.name)
                                        .font(.system(size: 16, weight: .semibold))
                                        .lineLimit(1)
                                    Text(hit.book.author)
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if !hit.book.lastChapter.isEmpty {
                                        Text(hit.book.lastChapter)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    if !results.isEmpty {
                        Text("共 \(results.count) 条结果 · 孤岛书源 \(sources.count) 个")
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("搜索")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "书名 / 作者")
            .onSubmit(of: .search) { runSearch() }
            .onChange(of: query) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results = []
                    error = nil
                    searchedOnce = false
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSources = true
                    } label: {
                        Image(systemName: "doc.text")
                    }
                    .accessibilityLabel("孤岛书源管理")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        runSearch()
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("搜索")
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .sheet(isPresented: $showSources) {
                NavigationStack {
                    CaySourcesView()
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("关闭") { showSources = false }
                            }
                        }
                }
            }
            .fullScreenCover(item: $readerTarget) { target in
                CayReaderView(source: target.source, book: target.book)
            }
            .onAppear { reloadSources() }
        }
    }

    @State private var searchedOnce = false

    private func reloadSources() {
        sources = CaySourceFiles.loadAll().filter { $0.enabled }
    }

    private func runSearch() {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        searchTask?.cancel()
        reloadSources()
        let active = sources
        searching = true
        searchedOnce = true
        error = nil
        results = []
        if active.isEmpty {
            searching = false
            error = "还没有启用的孤岛书源：点右上角书源按钮导入 .cay 并启用。"
            return
        }
        searchTask = Task {
            let collected = await withTaskGroup(of: (String, [CayBookMeta]).self) { group -> [(String, CayBookMeta)] in
                for source in active {
                    group.addTask {
                        let engine = CaySourceEngine(source: source)
                        let books = (try? await engine.search(keyword: key, page: 1)) ?? []
                        return (source.id, books)
                    }
                }
                var output: [(String, CayBookMeta)] = []
                for await (sourceId, books) in group {
                    for book in books { output.append((sourceId, book)) }
                }
                return output
            }
            guard !Task.isCancelled else { return }
            let hits = collected.map { CaySearchHit(sourceId: $0.0, book: $0.1) }
            await MainActor.run {
                results = hits
                searching = false
                if hits.isEmpty && error == nil {
                    error = "没有搜索结果（如果书源需要密钥，请到书源管理填写并验证）。"
                }
            }
        }
    }
}
