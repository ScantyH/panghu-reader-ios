import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var session: Session
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var bundles: [SourceBundle] = []
    @AppStorage("search.scope") private var scope = ""
    @State private var searching = false
    @State private var error: String?
    @State private var sourceError: String?
    @State private var searched = false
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
            .navigationTitle("发现")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "书名 / 作者")
            .onSubmit(of: .search) { runSearch() }
            .toolbar { toolbar }
            .task { await loadBundles() }
            .onAppear {
                if !bundles.isEmpty {
                    Task { await loadBundles() }
                }
            }
            .onDisappear { stream.stop() }
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            if searching {
                Button("取消") {
                    stream.stop()
                    searching = false
                }
            } else {
                Menu {
                    Button {
                        scope = ""
                    } label: {
                        if scope.isEmpty { Label("全部书源", systemImage: "checkmark") } else { Text("全部书源") }
                    }
                    ForEach(bundles) { bundle in
                        Button {
                            scope = bundle.name
                        } label: {
                            if scope == bundle.name { Label(bundle.name, systemImage: "checkmark") } else { Text(bundle.name) }
                        }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
            }
        }
    }

    private func coverURL(for hit: SearchHit) -> URL? {
        session.client?.coverProxyURL(path: hit.coverUrl)
    }

    private func loadBundles() async {
        guard let client = session.client else { return }
        bundles = (try? await client.sourceBundles()) ?? []
        // 记住的书源批次如果已经被删除/改名，回到“全部书源”。
        if !scope.isEmpty, !bundles.contains(where: { $0.name == scope }) {
            scope = ""
        }
    }

    private func runSearch() {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !searching, let client = session.client else { return }
        searching = true
        searched = true
        error = nil
        sourceError = nil
        hits = []
        stream.start(
            baseURL: client.baseURL,
            token: client.token,
            key: key,
            bundle: scope.isEmpty ? nil : scope,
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
            }
            .font(.caption)
            .foregroundStyle(.secondary)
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
