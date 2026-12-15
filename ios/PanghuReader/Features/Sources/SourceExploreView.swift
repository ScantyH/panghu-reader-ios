import SwiftUI

struct SourceExploreView: View {
    @EnvironmentObject private var session: Session
    let source: BookSourceRow

    @State private var kinds: [ExploreKind] = []
    @State private var selected: ExploreKind?
    @State private var books: [ExploreBook] = []
    @State private var loadingKinds = true
    @State private var loadingBooks = false
    @State private var error: String?
    @State private var loadTask: Task<Void, Never>?

    /// 1.9.106（第 22 条）：探索网格按实际宽度算列数（见 iPadLayout），
    /// iPhone 宽度算出来正好是现在的 3 列，外观不变。
    private func exploreGridColumns(for width: CGFloat) -> [GridItem] {
        iPadLayout.gridColumns(for: width, compact: false, spacing: 14)
    }

    var body: some View {
        Group {
            if loadingKinds && kinds.isEmpty {
                ProgressView()
            } else if kinds.isEmpty {
                ErrorState(message: error ?? "这个书源没有配置探索分类") { Task { await loadKinds() } }
            } else {
                // 1.9.106：GeometryReader 量实际宽度（分屏/旋转后会变）。
                GeometryReader { geo in
                    let gridWidth = max(280, geo.size.width - 40)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            kindChips
                            if loadingBooks {
                                ProgressView().frame(maxWidth: .infinity).padding(.top, 30)
                            } else if let error, books.isEmpty {
                                Text(error).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20)
                            } else if books.isEmpty {
                                EmptyStateView(icon: "square.grid.2x2", title: "还没有内容", message: "选一个分类试试。")
                            } else {
                                LazyVGrid(columns: exploreGridColumns(for: gridWidth), alignment: .leading, spacing: 22) {
                                    ForEach(books) { book in
                                        NavigationLink(value: book.asBook(origin: source.bookSourceUrl, originName: source.bookSourceName)) {
                                            card(book)
                                        }
                                        .buttonStyle(PressableCardStyle())
                                    }
                                }
                                .padding(.horizontal, 20)
                            }
                        }
                        .padding(.bottom, 28)
                    }
                }
            }
        }
        .navigationTitle("探索 · \(source.bookSourceName)")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
        .toolbar {
            if loadingKinds || loadingBooks {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("停止") { stopLoading() }
                }
            }
        }
        .task { await startLoading() }
        .onDisappear { loadTask?.cancel() }
    }

    private var kindChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(kinds) { kind in
                    let active = selected?.id == kind.id
                    Button {
                        Task { await open(kind) }
                    } label: {
                        Text(kind.title)
                            .font(.subheadline.weight(active ? .semibold : .regular))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 8)
                            .background(active ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                            .foregroundStyle(active ? Color(uiColor: .systemBackground) : Color.secondary)
                    }
                    .buttonStyle(PressableCardStyle())
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }
    }

    private func card(_ book: ExploreBook) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImage(url: URL(string: book.coverUrl), name: book.name)
                .aspectRatio(3.0 / 4.0, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
            Text(book.name)
                .font(.footnote.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
            Text(book.author.isEmpty ? "未知作者" : book.author)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func startLoading() async {
        loadTask?.cancel()
        let task = Task { await loadKinds() }
        loadTask = task
        await task.value
    }

    private func stopLoading() {
        loadTask?.cancel()
        loadTask = nil
        loadingKinds = false
        loadingBooks = false
        error = "已停止加载"
    }

    /// 探索本地直连：先把该书源+密钥同步到本地，分类与书单
    /// 都在本机解析，不再经后端转发。
    private func localSource() async -> OfflineSource? {
        if let client = session.client {
            await BackendSourceSync.shared.ensureSource(
                client: client, url: source.bookSourceUrl)
        }
        return OfflineSourceStore.shared.sources
            .first { $0.bookSourceUrl == source.bookSourceUrl }
    }

    private func loadKinds() async {
        loadingKinds = true
        error = nil
        guard let local = await localSource() else {
            error = "书源还没同步到本地，请检查后端连接后重试"
            loadingKinds = false
            return
        }
        kinds = NativeRuleExplore.kinds(source: local)
        if let first = kinds.first {
            await open(first)
        }
        loadingKinds = false
    }

    private func open(_ kind: ExploreKind) async {
        selected = kind
        loadingBooks = true
        error = nil
        guard let local = await localSource(),
              let loaded = await NativeRuleExplore.explore(
                source: local, categoryUrl: kind.url) else {
            if !Task.isCancelled {
                books = []
                error = "这个分类加载失败，稍后再试"
            }
            loadingBooks = false
            return
        }
        books = loaded.map {
            ExploreBook(name: $0.name, author: $0.author,
                        bookUrl: $0.bookUrl, coverUrl: $0.coverUrl,
                        intro: $0.intro)
        }
        loadingBooks = false
    }
}
