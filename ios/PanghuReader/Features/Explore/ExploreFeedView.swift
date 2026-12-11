import SwiftUI

/// 发现页内容流（1.9.99，第 13 条）：模板 exploreItems 动态内容网格的胖虎版。
/// 数据源 App 侧已有，不分模式各走各的同一条口径：
/// - 后端模式：POST reader3/getExploreKinds + POST reader3/exploreBook
///   （APIClient.exploreKinds / exploreBooks，SourceExploreView 同款）；
/// - 本地模式：书源 exploreUrl + ruleExplore 原生解析
///   （NativeRuleExplore.explore，LocalSourceExploreView 同款）。
/// 书源有没有探索能力：后端靠调 getExploreKinds 探（有分类才算有），
/// 本地直接看 rawJSON 里有没有 exploreUrl，不用后端加任何新接口。
@MainActor
final class ExploreFeedLoader: ObservableObject {
    enum Phase { case idle, loading, loaded, empty, failed }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var sourceName = ""
    @Published private(set) var kinds: [ExploreKind] = []
    @Published private(set) var selectedKind: ExploreKind?
    @Published private(set) var books: [ExploreFeedCache.FeedBook] = []
    @Published private(set) var errorText: String?
    @Published private(set) var switchingKind = false

    private var mode = ""
    private var sourceUrl = ""
    private var loadTask: Task<Void, Never>?

    /// 最大探源数：用户选中的源优先，上次可用的源其次，全部可用源最后；
    /// 探到第一个有探索内容的源就停，不把所有源都拉一遍。
    private let maxProbes = 5

    func load(localMode: Bool, client: APIClient?, backendSources: [BookSourceRow],
              selectedBackendRaw: String, localSources: [OfflineSource],
              selectedLocalRaw: String, forceRefresh: Bool = false) async {
        loadTask?.cancel()
        let task = Task {
            await loadNow(localMode: localMode, client: client, backendSources: backendSources,
                          selectedBackendRaw: selectedBackendRaw, localSources: localSources,
                          selectedLocalRaw: selectedLocalRaw, forceRefresh: forceRefresh)
        }
        loadTask = task
        await task.value
    }

    private func loadNow(localMode: Bool, client: APIClient?, backendSources: [BookSourceRow],
                         selectedBackendRaw: String, localSources: [OfflineSource],
                         selectedLocalRaw: String, forceRefresh: Bool) async {
        if books.isEmpty { phase = .loading }
        errorText = nil
        if localMode {
            await loadLocal(localSources: localSources, selectedRaw: selectedLocalRaw, forceRefresh: forceRefresh)
        } else {
            await loadBackend(client: client, sources: backendSources, selectedRaw: selectedBackendRaw, forceRefresh: forceRefresh)
        }
        if Task.isCancelled { return }
        if books.isEmpty && phase == .loading { phase = .empty }
    }

    // MARK: - 后端模式

    private func loadBackend(client: APIClient?, sources: [BookSourceRow], selectedRaw: String, forceRefresh: Bool) async {
        mode = "backend"
        guard let client else { phase = .empty; return }
        let enabled = sources.filter { $0.enabled }
        var ordered = orderedBackendCandidates(enabled: enabled, selectedRaw: selectedRaw)
        if let last = ExploreFeedCache.lastSourceUrl(mode: mode),
           let hit = enabled.first(where: { $0.bookSourceUrl == last }) {
            ordered.removeAll { $0.bookSourceUrl == hit.bookSourceUrl }
            ordered.insert(hit, at: 0)
        }
        var probed = 0
        for source in ordered {
            if Task.isCancelled { return }
            guard probed < maxProbes else { break }
            probed += 1
            // 先读缓存：上次看的分类有新鲜快照就直接用，不发请求。
            if !forceRefresh,
               let kindUrl = ExploreFeedCache.lastKindUrl(mode: mode, sourceUrl: source.bookSourceUrl),
               let snap = ExploreFeedCache.snapshot(mode: mode, sourceUrl: source.bookSourceUrl, kindUrl: kindUrl),
               !snap.books.isEmpty {
                applyBackendSnapshot(snap, sourceName: source.bookSourceName)
                return
            }
            do {
                let kinds = try await client.exploreKinds(bookSourceUrl: source.bookSourceUrl)
                try Task.checkCancellation()
                guard let first = kinds.first else { continue }
                let kind = kinds.first { $0.url == ExploreFeedCache.lastKindUrl(mode: mode, sourceUrl: source.bookSourceUrl) } ?? first
                let list = try await client.exploreBooks(bookSourceUrl: source.bookSourceUrl, categoryUrl: kind.url)
                try Task.checkCancellation()
                guard !list.isEmpty else { continue }
                let snap = ExploreFeedCache.Snapshot(
                    mode: mode, sourceName: source.bookSourceName, sourceUrl: source.bookSourceUrl,
                    kindTitle: kind.title, kindUrl: kind.url,
                    kinds: kinds.map { ExploreFeedCache.Kind(title: $0.title, url: $0.url) },
                    books: list.map { ExploreFeedCache.FeedBook(
                        name: $0.name, author: $0.author, bookUrl: $0.bookUrl, coverUrl: $0.coverUrl,
                        intro: $0.intro, sourceID: source.bookSourceUrl, sourceName: source.bookSourceName,
                        origin: source.bookSourceUrl) },
                    fetchedAt: Date())
                ExploreFeedCache.saveSnapshot(snap)
                applyBackendSnapshot(snap, sourceName: source.bookSourceName)
                return
            } catch {
                if Task.isCancelled { return }
                continue
            }
        }
        if books.isEmpty {
            phase = .empty
            errorText = "所选书源暂无探索内容，可在右上角切换书源试试"
        }
    }

    /// 用户选中的源在前，其余可用源按列表顺序在后。
    private func orderedBackendCandidates(enabled: [BookSourceRow], selectedRaw: String) -> [BookSourceRow] {
        let selectedIDs = selectedRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        var ordered: [BookSourceRow] = []
        for id in selectedIDs {
            if let hit = enabled.first(where: { $0.bookSourceUrl == id }) { ordered.append(hit) }
        }
        for source in enabled where !ordered.contains(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
            ordered.append(source)
        }
        return ordered
    }

    private func applyBackendSnapshot(_ snap: ExploreFeedCache.Snapshot, sourceName: String) {
        mode = snap.mode
        sourceUrl = snap.sourceUrl
        self.sourceName = sourceName
        kinds = snap.kinds.map { ExploreKind(title: $0.title, url: $0.url) }
        selectedKind = kinds.first { $0.url == snap.kindUrl } ?? kinds.first
        books = snap.books
        phase = .loaded
    }

    /// 后端分类切换：先读该分类的缓存，过期再拉；失败留旧书，不白屏。
    func openKind(_ kind: ExploreKind, client: APIClient?) async {
        guard mode == "backend", !sourceUrl.isEmpty, kind.url != selectedKind?.url else { return }
        if let snap = ExploreFeedCache.snapshot(mode: mode, sourceUrl: sourceUrl, kindUrl: kind.url) {
            selectedKind = kind
            books = snap.books
            phase = .loaded
            return
        }
        guard let client else { return }
        switchingKind = true
        defer { switchingKind = false }
        do {
            let list = try await client.exploreBooks(bookSourceUrl: sourceUrl, categoryUrl: kind.url)
            try Task.checkCancellation()
            guard !list.isEmpty else { return }
            let snap = ExploreFeedCache.Snapshot(
                mode: mode, sourceName: sourceName, sourceUrl: sourceUrl,
                kindTitle: kind.title, kindUrl: kind.url,
                kinds: kinds.map { ExploreFeedCache.Kind(title: $0.title, url: $0.url) },
                books: list.map { ExploreFeedCache.FeedBook(
                    name: $0.name, author: $0.author, bookUrl: $0.bookUrl, coverUrl: $0.coverUrl,
                    intro: $0.intro, sourceID: sourceUrl, sourceName: sourceName, origin: sourceUrl) },
                fetchedAt: Date())
            ExploreFeedCache.saveSnapshot(snap)
            selectedKind = kind
            books = snap.books
            phase = .loaded
        } catch {
            if !Task.isCancelled { errorText = "这个分类加载失败，稍后再试" }
        }
    }

    // MARK: - 本地模式

    private func loadLocal(localSources: [OfflineSource], selectedRaw: String, forceRefresh: Bool) async {
        mode = "local"
        let withExplore = localSources.filter { !Self.exploreUrl(of: $0).isEmpty }
        var ordered = orderedLocalCandidates(sources: withExplore, selectedRaw: selectedRaw)
        if let last = ExploreFeedCache.lastSourceUrl(mode: mode),
           let hit = withExplore.first(where: { $0.bookSourceUrl == last }) {
            ordered.removeAll { $0.bookSourceUrl == hit.bookSourceUrl }
            ordered.insert(hit, at: 0)
        }
        for source in ordered {
            if Task.isCancelled { return }
            if !forceRefresh,
               let snap = ExploreFeedCache.snapshot(mode: mode, sourceUrl: source.bookSourceUrl, kindUrl: ""),
               !snap.books.isEmpty {
                applyLocalSnapshot(snap)
                return
            }
            guard let list = await NativeRuleExplore.explore(source: source) else { continue }
            if Task.isCancelled { return }
            guard !list.isEmpty else { continue }
            let snap = ExploreFeedCache.Snapshot(
                mode: mode, sourceName: source.name, sourceUrl: source.bookSourceUrl,
                kindTitle: "", kindUrl: "", kinds: [],
                books: list.map { ExploreFeedCache.FeedBook(
                    name: $0.name, author: $0.author, bookUrl: $0.bookUrl, tocUrl: $0.tocUrl,
                    coverUrl: $0.coverUrl, intro: $0.intro, kind: $0.kind, lastChapter: $0.lastChapter,
                    sourceID: $0.sourceID, sourceName: $0.sourceName, referer: $0.referer,
                    mediaType: $0.mediaType, origin: $0.sourceID) },
                fetchedAt: Date())
            ExploreFeedCache.saveSnapshot(snap)
            applyLocalSnapshot(snap)
            return
        }
        if books.isEmpty {
            phase = .empty
            errorText = "所选书源暂无探索内容，可在右上角切换书源试试"
        }
    }

    private func orderedLocalCandidates(sources: [OfflineSource], selectedRaw: String) -> [OfflineSource] {
        let selectedIDs = selectedRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        var ordered: [OfflineSource] = []
        for id in selectedIDs {
            if let hit = sources.first(where: { $0.bookSourceUrl == id }) { ordered.append(hit) }
        }
        for source in sources where !ordered.contains(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
            ordered.append(source)
        }
        return ordered
    }

    private func applyLocalSnapshot(_ snap: ExploreFeedCache.Snapshot) {
        mode = snap.mode
        sourceUrl = snap.sourceUrl
        sourceName = snap.sourceName
        kinds = []
        selectedKind = nil
        books = snap.books
        phase = .loaded
    }

    /// 本地书源有没有探索能力直接看 rawJSON，不用发请求。
    static func exploreUrl(of source: OfflineSource) -> String {
        guard let data = source.rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return dict["exploreUrl"] as? String ?? ""
    }
}

// MARK: - DTO 还原

extension ExploreFeedCache.FeedBook {
    /// 后端模式：进 BookDetailView（SourceExploreView 同款 asBook 口径）。
    func asBook() -> Book {
        Book(bookUrl: bookUrl, name: name, author: author, intro: intro, coverUrl: coverUrl,
             origin: origin, originName: sourceName)
    }

    /// 本地模式：进 LocalSearchBookDetailView（OfflineSearchView 同款）。
    func asOfflineSearchBook() -> OfflineSearchBook {
        OfflineSearchBook(name: name, author: author, bookUrl: bookUrl, tocUrl: tocUrl,
                          coverUrl: coverUrl, intro: intro, kind: kind, lastChapter: lastChapter,
                          sourceID: sourceID, sourceName: sourceName, referer: referer, mediaType: mediaType)
    }
}

// MARK: - 内容流视图

/// 发现页正文：一组推荐内容（一个书源 + 一个分类），三列网格，点书进详情。
/// 没内容时不留空页，给一句提示；有缓存先上旧内容再后台刷新（SWR）。
struct ExploreFeedSection: View {
    @EnvironmentObject private var session: Session
    @Environment(\.appPalette) private var palette
    @ObservedObject var loader: ExploreFeedLoader
    var onRetry: () -> Void

    @State private var previewBook: OfflineSearchBook?
    @State private var opening: OfflineSearchBook?
    /// 1.9.142：发现卡片封面屏幕坐标（按 bookUrl 记），封面放大从原位起跳。
    @State private var coverFrames: [String: CGRect] = [:]
    /// 1.9.106：本节实测宽度（onGeometryChange 量到，分屏/旋转后会变），
    /// 网格列数按它算；量到之前按 3 列先排一帧。
    @State private var sectionWidth: CGFloat = 0

    /// 1.9.106（第 22 条）：发现网格按实际宽度算列数（见 iPadLayout），
    /// iPhone 宽度算出来正好是现在的 3 列，外观不变。
    private var columns: [GridItem] {
        iPadLayout.gridColumns(for: max(280, sectionWidth - 40), compact: false, spacing: 14)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch loader.phase {
            case .idle, .loading where loader.books.isEmpty:
                ProgressView("正在找好书…")
                    .frame(maxWidth: .infinity)
                    .padding(.top, 30)
            case .empty, .failed where loader.books.isEmpty:
                VStack(alignment: .leading, spacing: 8) {
                    Text(loader.errorText ?? "暂无探索内容")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("重新加载") { onRetry() }
                        .font(.subheadline)
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)
            default:
                sectionHeader
                if loader.kinds.count > 1 {
                    kindChips
                }
                if loader.switchingKind {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
                LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                    ForEach(loader.books, id: \.bookUrl) { feedBook in
                        bookCell(feedBook)
                    }
                }
                .padding(.horizontal, 20)
                // 1.9.106：量本节实际宽度，列数随宽度变（分屏/旋转后重算）。
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { _, newWidth in
                    if abs(newWidth - sectionWidth) > 1 { sectionWidth = newWidth }
                }
                if let error = loader.errorText, !loader.books.isEmpty {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                }
            }
        }
        .padding(.top, 6)
        .sheet(item: $previewBook) { book in
            LocalSearchBookDetailView(book: book) {
                // 等详情 sheet 退场露出网格封面，再封面放大打开。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    // 离线封面本就是原图，coverURL 传 nil 跳过高清换图。
                    CoverZoomOverlay.shared.open(CoverZoomRequest(
                        key: book.bookUrl, title: book.name,
                        image: OfflineCoverCache.shared.object(
                            forKey: "\(book.coverUrl)|\(book.referer)" as NSString),
                        sourceFrame: coverFrames[book.bookUrl], cornerRadius: 8
                    )) { opening = book }
                }
            }
        }
        .fullScreenCover(item: $opening) { book in
            BookOpeningView(
                coverURL: nil,
                title: book.name,
                key: book.bookUrl,
                sourceFrame: coverFrames[book.bookUrl],
                coverImage: OfflineCoverCache.shared.object(
                    forKey: "\(book.coverUrl)|\(book.referer)" as NSString),
                cornerRadius: 8
            ) {
                if book.mediaType != 0 {
                    LocalMediaBrowserView(book: book)
                } else {
                    ReaderView(localBook: book)
                }
            }
        }
        // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
        .transaction { $0.disablesAnimations = true }
    }

    private var sectionHeader: some View {
        HStack(spacing: 6) {
            Text("推荐")
                .font(.headline)
            if !loader.sourceName.isEmpty {
                Text("· \(loader.sourceName)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let kind = loader.selectedKind, !kind.title.isEmpty {
                Text("· \(kind.title)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
    }

    private var kindChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(loader.kinds) { kind in
                    let active = loader.selectedKind?.id == kind.id
                    Button {
                        Task { await loader.openKind(kind, client: session.client) }
                    } label: {
                        Text(kind.title)
                            .font(.subheadline.weight(active ? .semibold : .regular))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 8)
                            .background(active ? Color.primary : palette.cardFill, in: Capsule())
                            .foregroundStyle(active ? Color(uiColor: .systemBackground) : Color.secondary)
                    }
                    .buttonStyle(PressableCardStyle())
                    .disabled(loader.switchingKind)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    @ViewBuilder
    private func bookCell(_ feedBook: ExploreFeedCache.FeedBook) -> some View {
        if session.localMode {
            Button {
                previewBook = feedBook.asOfflineSearchBook()
            } label: {
                card(feedBook, coverURL: URL(string: feedBook.coverUrl))
            }
            .buttonStyle(PressableCardStyle())
        } else {
            NavigationLink(value: feedBook.asBook()) {
                card(feedBook, coverURL: session.client?.coverProxyURL(path: feedBook.coverUrl))
            }
            .buttonStyle(PressableCardStyle())
        }
    }

    private func card(_ feedBook: ExploreFeedCache.FeedBook, coverURL: URL?) -> some View {
        // 六期 bookRow 区域（发现卡与书架行共用）：无自定义文档时
        // fallback 原生卡逐字不变，封面坐标注册仍在原生卡内。
        LayoutAreaHost(
            area: .bookRow,
            slots: [
                LayoutSlot("card") { nativeCard(feedBook, coverURL: coverURL) },
                LayoutSlot("cover") {
                    CoverImage(url: coverURL, name: feedBook.name)
                        .aspectRatio(3.0 / 4.0, contentMode: .fill)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                },
                LayoutSlot("title") {
                    Text(feedBook.name).font(.footnote.weight(.semibold)).lineLimit(2)
                },
                LayoutSlot("author") {
                    Text(feedBook.author.isEmpty ? "未知作者" : feedBook.author)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                },
            ],
            context: exploreBookContext(feedBook)
        ) {
            nativeCard(feedBook, coverURL: coverURL)
        }
    }

    private func exploreBookContext(
        _ feedBook: ExploreFeedCache.FeedBook
    ) -> LayoutContext {
        var context = LayoutContext(area: .bookRow)
        context.book = [
            "name": .string(feedBook.name),
            "author": .string(feedBook.author),
            "bookUrl": .string(feedBook.bookUrl),
            "coverUrl": .string(feedBook.coverUrl),
        ]
        return context
    }

    private func nativeCard(_ feedBook: ExploreFeedCache.FeedBook, coverURL: URL?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImage(url: coverURL, name: feedBook.name)
                .aspectRatio(3.0 / 4.0, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                    coverFrames[feedBook.bookUrl] = $0
                    CoverFrameRegistry.shared.register(key: feedBook.bookUrl, frame: $0, cornerRadius: 8)
                }
            Text(feedBook.name)
                .font(.footnote.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
            Text(feedBook.author.isEmpty ? "未知作者" : feedBook.author)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}
