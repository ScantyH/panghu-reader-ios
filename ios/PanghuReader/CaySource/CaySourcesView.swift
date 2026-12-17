import SwiftUI
import UniformTypeIdentifiers

/// Cay 书源管理 + 搜索 + 打开阅读。入口：我的 → Cay 书源（`.cay` 文件）。
@MainActor
struct CaySourcesView: View {
    @State private var sources: [CayBookSource] = CaySourceStore.shared.sources
    @State private var showingImport = false
    @State private var pasted = ""
    @State private var message = ""
    @State private var selectedID: String?

    var body: some View {
        List {
            Section("书源") {
                ForEach(sources) { source in
                    Button {
                        selectedID = source.id
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.name).font(.body)
                            Text("\(source.baseUrl)｜\(source.id)")
                                .font(.caption).foregroundStyle(.secondary)
                            if !source.group.isEmpty {
                                Text(source.group).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                    .swipeActions {
                        Button("删除", role: .destructive) {
                            CaySourceStore.shared.remove(id: source.id)
                            sources = CaySourceStore.shared.sources
                        }
                    }
                }
            }
            Section("导入") {
                TextField("粘贴 .cay JSON（单源或数组）", text: $pasted, axis: .vertical)
                    .lineLimit(3...8)
                    .font(.system(.caption, design: .monospaced))
                HStack {
                    Button("粘贴导入") { importPasted() }
                    Button("选择文件") { showingImport = true }
                    Spacer()
                }
                if !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Cay 书源")
        .fileImporter(isPresented: $showingImport,
                      allowedContentTypes: [.json, .data, .item],
                      allowsMultipleSelection: false) { result in
            importFile(result)
        }
        .navigationDestination(item: $selectedID) { id in
            if let source = sources.first(where: { $0.id == id }) {
                CaySourceSearchView(source: source)
            }
        }
    }

    private func importPasted() {
        do {
            let added = try CaySourceStore.shared.importText(pasted)
            sources = CaySourceStore.shared.sources
            message = "已导入 \(added.count) 个书源"
            pasted = ""
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }

    private func importFile(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            message = "没有选中文件"
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let added = try CaySourceStore.shared.importData(data)
            sources = CaySourceStore.shared.sources
            message = "已导入 \(added.count) 个书源"
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }
}

/// 书源搜索 → 点结果进阅读器（复用胖虎 ReaderView，数据走 CayReaderDataProvider）。
@MainActor
struct CaySourceSearchView: View {
    let source: CayBookSource
    @State private var keyword = ""
    @State private var results: [CayBookMeta] = []
    @State private var loading = false
    @State private var error = ""

    var body: some View {
        List {
            if loading {
                HStack { ProgressView(); Text("搜索中…").foregroundStyle(.secondary) }
            }
            if !error.isEmpty {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            ForEach(results, id: \.id) { book in
                NavigationLink(value: book.id) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.name)
                        Text("\(book.author)｜\(book.lastChapter)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .searchable(text: $keyword, prompt: "书名")
        .onSubmit(of: .search) { Task { await search() } }
        .navigationDestination(for: String.self) { id in
            if let book = results.first(where: { $0.id == id }) {
                // 孤岛 UI：直接用 CayReaderView（不再走胖虎的 ReaderView / DpPanelView）。
                CayReaderView(source: source, bookMeta: book)
            }
        }
        .navigationTitle(source.name)
    }

    private func makeBook(_ meta: CayBookMeta) -> Book {
        Book(
            bookUrl: CayReaderDataProvider.bookURL(sourceId: source.id, bookId: meta.id),
            name: meta.name,
            author: meta.author,
            kind: meta.kind,
            intro: meta.intro,
            coverUrl: meta.cover,
            origin: source.id,
            originName: source.name,
            tocUrl: meta.url,
            latestChapterTitle: meta.lastChapter
        )
    }

    private func search() async {
        let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        loading = true
        error = ""
        defer { loading = false }
        let engine = CaySourceEngine(source: source)
        do {
            results = try await engine.search(keyword: key, page: 1)
            if results.isEmpty { error = "没有结果" }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
