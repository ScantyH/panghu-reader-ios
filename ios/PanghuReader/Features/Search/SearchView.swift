import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var session: Session
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var bundles: [SourceBundle] = []
    @State private var scope = ""
    @State private var searching = false
    @State private var error: String?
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
                if let error {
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
                    .padding(.bottom, 28)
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
    }

    private func runSearch() {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !searching, let client = session.client else { return }
        searching = true
        searched = true
        error = nil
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
            },
            onError: { message in
                self.error = message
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
