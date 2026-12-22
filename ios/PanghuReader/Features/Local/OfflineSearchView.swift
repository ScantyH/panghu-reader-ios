import SwiftUI
import UIKit
import AVFoundation

// MARK: - 本地书源搜索

struct OfflineSearchView: View {
    @ObservedObject private var store = OfflineSourceStore.shared
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var shelf = LocalSourceShelf.shared
    @EnvironmentObject private var session: Session
    @State private var keyword = ""
    @State private var searching = false
    @State private var searched = false
    @State private var results: [OfflineSearchBook] = []
    @State private var errors: [String] = []
    @State private var message: String?
    @State private var opening: OfflineSearchBook?
    @State private var previewBook: OfflineSearchBook?
    /// 1.9.92：搜索结果卡片封面的屏幕坐标（按 bookUrl 记），点卡片进详情、
    /// 再从详情进阅读器时，放大从当初点按的那张封面起跳。
    @State private var coverFrames: [String: CGRect] = [:]
    @AppStorage("local.search.selectedSources") private var selectedSourceRaw = ""
    @AppStorage("local.search.precise") private var preciseSearch = false
    @AppStorage("local.search.concurrency") private var searchConcurrency = 6
    /// 1.9.97：搜索历史（第 14 条），后端与本地搜索共用同一份。
    @AppStorage("search.history") private var searchHistoryRaw = ""
    private var searchHistory: [String] { SearchHistoryStore.history(from: searchHistoryRaw) }
    @State private var showSourcePicker = false
    @State private var showSourcesSheet = false
    @State private var autoSearchTask: Task<Void, Never>?
    private let initialSourceID: String?

    /// 1.9.106（第 22 条）：搜索结果网格按实际宽度算列数（见 iPadLayout），
    /// iPhone 宽度算出来正好是现在的 3 列，外观不变。
    private func searchGridColumns(for width: CGFloat) -> [GridItem] {
        iPadLayout.gridColumns(for: width, compact: false, spacing: 14)
    }

    init(initialSourceID: String? = nil) {
        self.initialSourceID = initialSourceID
    }

    private var selectedURLs: [String] {
        selectedSourceRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    private var selectedSources: [OfflineSource] {
        let urls = selectedURLs
        guard !urls.isEmpty else { return [] }
        return store.executableSources.filter { urls.contains($0.bookSourceUrl) }
    }

    private var scopeSummary: String {
        let urls = selectedURLs
        if urls.isEmpty {
            let all = store.executableSources
            return all.isEmpty ? "暂无已启用书源" : "全部已启用书源（\(all.count) 个）"
        }
        let enabled = enabledSelected
        let names = enabled.map(\.name)
        let disabledCount = urls.count - enabled.count
        let base: String
        if names.isEmpty {
            base = "所选书源都已停用"
        } else if names.count == 1 {
            base = names[0]
        } else if names.count <= 3 {
            base = names.joined(separator: "、")
        } else {
            base = "已选 \(names.count) 个书源"
        }
        return disabledCount > 0 ? base + "（\(disabledCount) 个已停用，跳过）" : base
    }

    /// 本次真正会搜的源：所选 ∩ 已启用且可执行。
    private var enabledSelected: [OfflineSource] {
        let urls = selectedURLs
        guard !urls.isEmpty else { return store.executableSources }
        return store.executableSources.filter { urls.contains($0.bookSourceUrl) }
    }

    /// 有选择就只搜选中的；没有选择才是全部已启用书源。
    private var scopeURLs: [String] {
        return enabledSelected.map(\.bookSourceUrl)
    }

    var body: some View {
        NavigationStack {
            // 1.9.106：GeometryReader 量实际宽度（分屏/旋转后会变）。
            GeometryReader { geo in
                let gridWidth = max(280, geo.size.width - 40)
                ScrollView {
                    content(gridWidth: gridWidth)
                }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $keyword,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "书名 / 作者"
            )
            .onSubmit(of: .search) { runSearch() }
            .onChange(of: keyword) { _, value in
                autoSearchTask?.cancel()
                let word = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !word.isEmpty, !searching else { return }
                autoSearchTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    guard !Task.isCancelled else { return }
                    runSearch()
                }
            }
            .onDisappear {
                autoSearchTask?.cancel()
                if searching {
                    store.cancelSearch()
                    searching = false
                }
            }
            .task {
                if let initialSourceID, !initialSourceID.isEmpty {
                    selectedSourceRaw = initialSourceID
                }
                // 选择是“想搜哪些源”，书源管理的开关是“这个源能不能用”。
                // 这里不再改写用户的选择，开关变化只在搜索时跳过停用的源。
            }
            .sheet(isPresented: $showSourcesSheet) {
                NavigationStack {
                    LocalSourceManagerView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showSourcesSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showSourcePicker) {
                LocalSearchSourcePicker(
                    sources: store.executableSources,
                    selectedRaw: $selectedSourceRaw
                )
            }
            .sheet(item: $previewBook) { book in
                LocalSearchBookDetailView(book: book) {
                    // 等详情 sheet 退场露出网格封面，再封面放大打开。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        // 离线封面本就是原图，coverURL 传 nil 跳过高清换图
                        // （CoverCache 回源下载没带 Referer，可能 403）。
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
                    coverURL: nil, title: book.name, key: book.bookUrl,
                    sourceFrame: coverFrames[book.bookUrl],
                    // 离线封面走自己的 OfflineCoverCache（带 Referer 下载），
                    // CoverCache 里查不到，必须在这里同步取出来传进去，
                    // 否则 BookOpeningView 拿不到图、放大动画直接没了。
                    coverImage: OfflineCoverCache.shared.object(
                        forKey: "\(book.coverUrl)|\(book.referer)" as NSString
                    )
                ) {
                    if book.mediaType != 0 {
                        LocalMediaBrowserView(book: book)
                    } else {
                        AdaptiveLocalReader(localBook: book)
                    }
                }
            }
            // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
            .transaction { $0.disablesAnimations = true }
            .alert("提示", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("好") { message = nil }
            } message: {
                Text(message ?? "")
            }
            }
        }
    }

    @ViewBuilder
    private func content(gridWidth: CGFloat) -> some View {
        if searching && results.isEmpty {
            EmptyStateView(
                icon: "magnifyingglass",
                title: "正在搜索…",
                message: "\(scopeSummary) 并发搜索，结果会陆续出现。"
            )
        } else if results.isEmpty {
            VStack(spacing: 0) {
                EmptyStateView(
                    icon: searched ? "sparkle.magnifyingglass" : "sparkle.magnifyingglass",
                    title: searched ? "没有找到" : "搜索书籍",
                    message: searched
                        ? "换个书名或作者再试；需要密钥的书源会自动跳过。"
                        : "输入书名或作者，回车开始跨书源搜索。\n当前范围：\(scopeSummary)"
                )
                if !errors.isEmpty {
                    Text(errors.prefix(2).joined(separator: "\n"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.bottom, 30)
                }
                if !searching, !searchHistory.isEmpty,
                   keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchHistorySection
                }
            }
        } else {
            Text("搜索范围：\(scopeSummary) · 共 \(scopeURLs.count) 个书源")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            LazyVGrid(columns: searchGridColumns(for: gridWidth), alignment: .leading, spacing: 22) {
                ForEach(results) { book in
                    Button {
                        previewBook = book
                    } label: {
                        LocalSearchCard(book: book) {
                            coverFrames[book.bookUrl] = $0
                            CoverFrameRegistry.shared.register(key: book.bookUrl, frame: $0, cornerRadius: 8)
                        }
                    }
                    .buttonStyle(PressableCardStyle())
                    .contextMenu {
                        if shelf.contains(book.bookUrl) {
                            Label("已在书架", systemImage: "books.vertical.fill")
                        } else {
                            Button {
                                addToShelf(book)
                            } label: {
                                Label("加入书架", systemImage: "plus")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            statusFooter
        }
    }

    /// 1.9.97：搜索历史（第 14 条）——没输关键词时列在空态下面，
    /// 点一下直接搜（与后端搜索共用同一份历史）。
    private var searchHistorySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("搜索历史").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("清除") { SearchHistoryStore.clear(raw: &searchHistoryRaw) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            ForEach(searchHistory, id: \.self) { word in
                Button {
                    keyword = word
                    runSearch(keyword: word)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                        Text(word).lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.left")
                            .foregroundStyle(.tertiary)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 20)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Toggle("精准搜索", isOn: $preciseSearch)
                Stepper("并发数 \(searchConcurrency)", value: $searchConcurrency, in: 1...30)
                Button {
                    showSourcePicker = true
                } label: {
                    Label("书源范围 · \(scopeSummary)", systemImage: "scope")
                }
                Button {
                    showSourcesSheet = true
                } label: {
                    Label("管理书源", systemImage: "network")
                }
                if searching {
                    Button("停止搜索", systemImage: "stop.fill", role: .destructive) {
                        store.cancelSearch()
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

    @ViewBuilder
    private var statusFooter: some View {
        if searching {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在搜索其他书源…")
                Spacer()
                Button("停止") {
                    store.cancelSearch()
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
        } else if !errors.isEmpty {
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

    private func open(_ book: OfflineSearchBook) {
        opening = book
    }

    /// 把书源书放进本机书架，并在后台补全章节数与当前章节标题。
    private func addToShelf(_ book: OfflineSearchBook) {
        let entry = shelf.add(book)
        let needsTOC = entry.chapterCount == 0
        Task {
            // APP 本地书架始终可用；登录后端时把同一本书的元数据登记到后端书架，
            // 让书仓/阅读进度有稳定关联。只保存 book 元数据，不上传书源或正文。
            if !session.localMode, let client = session.client {
                _ = try? await client.saveBook(LocalReaderDataProvider.makeBook(for: book))
            }
            guard needsTOC else { return }
            guard let runtime = try? await store.runtime(forBook: book) else { return }
            let chapters = (try? await store.chapters(for: book, runtime: runtime)) ?? []
            guard !chapters.isEmpty else { return }
            let index = min(max(0, entry.progressIndex), chapters.count - 1)
            shelf.updateProgress(
                bookUrl: entry.bookUrl,
                index: index,
                title: chapters[index].title,
                chapterCount: chapters.count
            )
        }
    }

    private func runSearch(keyword overrideKeyword: String? = nil) {
        let word = (overrideKeyword ?? keyword).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !searching else { return }
        if scopeURLs.isEmpty {
            message = selectedURLs.isEmpty
                ? "还没有可执行的本地书源，请先在「书源管理」导入并启用"
                : "所选书源都已在「书源管理」里停用；请打开开关或重新选择要搜的书源"
            return
        }
        let chosen = scopeURLs
        guard !store.executableSources.isEmpty else {
            message = "没有可执行的本地书源，请先在「书源管理」导入并启用"
            return
        }
        // 登录态在 WKWebView 里，搜索前先同步 Cookie 到原生请求。
        CookieSync.syncAll {
            startSearch(word, chosen: chosen)
        }
    }

    private func startSearch(_ word: String, chosen: [String]) {
        searching = true
        searched = true
        errors = []
        results = []
        SearchHistoryStore.record(word, raw: &searchHistoryRaw)
        store.searchStreaming(
            word,
            group: nil,
            sourceID: nil,
            sourceIDs: chosen,
            concurrency: max(1, min(30, searchConcurrency)),
            onBooks: { books in
                guard searching else { return }
                append(books)
            },
            onError: { error in
                guard searching else { return }
                errors.append(error)
            },
            onEnd: {
                guard searching else { return }
                searching = false
                if results.isEmpty, let first = errors.first {
                    message = first
                }
            }
        )
    }

    private func append(_ books: [OfflineSearchBook]) {
        var seen = Set(results.map(\.id))
        for book in books where !seen.contains(book.id) {
            if preciseSearch {
                let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard book.name.caseInsensitiveCompare(key) == .orderedSame
                        || book.author.caseInsensitiveCompare(key) == .orderedSame else { continue }
            }
            if library.books.contains(where: {
                $0.id == book.bookUrl ||
                ($0.title.caseInsensitiveCompare(book.name) == .orderedSame &&
                 $0.author.caseInsensitiveCompare(book.author) == .orderedSame)
            }) { continue }
            seen.insert(book.id)
            results.append(book)
        }
    }
}

private struct LocalSearchCard: View {
    let book: OfflineSearchBook
    /// 封面屏幕坐标上报（1.9.92：放大从点按的封面起跳）。
    var onCoverFrame: ((CGRect) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            OfflineCoverImage(urlString: book.coverUrl, referer: book.referer, name: book.name)
                .aspectRatio(3.0 / 4.0, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                    onCoverFrame?($0)
                }
            Text(book.name)
                .font(.footnote.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
            Text(book.author.isEmpty ? book.sourceName : book.author)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(book.sourceName)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }
}

// MARK: - 离线书源阅读器


final class OfflineCoverCache {
    static let shared = NSCache<NSString, UIImage>()
}

/// 离线书源封面：补 Referer 后再下载，避免部分源图床 403。
struct OfflineCoverImage: View {
    let urlString: String
    let referer: String
    let name: String

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .overlay(
                        Text(String(name.prefix(2)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    )
            }
        }
        .task(id: "\(urlString)|\(referer)") {
            await load()
        }
    }

    private func load() async {
        guard let url = URL(string: urlString), !urlString.isEmpty else { return }
        let key = "\(urlString)|\(referer)" as NSString
        if let cached = OfflineCoverCache.shared.object(forKey: key) {
            image = cached
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if !referer.isEmpty {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = UIImage(data: data) else { return }
        OfflineCoverCache.shared.setObject(decoded, forKey: key)
        image = decoded
    }
}
