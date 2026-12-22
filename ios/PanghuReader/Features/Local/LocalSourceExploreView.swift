import SwiftUI

@MainActor
enum NativeRuleExplore {
    /// 探索分类本地解析（与原后端 parseExploreKinds 同口径）：
    /// exploreUrl 两种写法 [{title,url}] 或「标题::地址」逐行。
    static func kinds(source: OfflineSource) -> [ExploreKind] {
        if source.isCaySource, let cay = caySource(source) {
            return cay.explore.enumerated().map { index, entry in
                ExploreKind(title: entry.title, url: "cay-explore://\(index)")
            }
        }
        guard let data = source.rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return [] }
        let raw = ((dict["exploreUrl"] as? String)
            ?? ((dict["ruleExplore"] as? [String: Any])?["findUrl"] as? String)
            ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        if raw.hasPrefix("["),
           let parsed = try? JSONSerialization.jsonObject(
            with: Data(raw.utf8)) as? [[String: Any]] {
            return parsed.compactMap { item in
                let title = item["title"] as? String ?? ""
                guard !title.isEmpty else { return nil }
                return ExploreKind(
                    title: title, url: item["url"] as? String ?? "")
            }
        }
        return raw.components(separatedBy: CharacterSet(charactersIn: "\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .compactMap { line in
                let parts = line.components(
                    separatedBy: CharacterSet(charactersIn: "|"))
                let pair: [String]
                if parts.count > 1 {
                    pair = parts
                } else {
                    pair = line.components(separatedBy: "::")
                }
                let title = (pair.first ?? line)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let url = pair.count > 1
                    ? pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                return url.isEmpty ? nil : ExploreKind(title: title, url: url)
            }
    }

    /// 打开某个探索分类页本地直连：ruleExplore 优先、退回
    /// ruleSearch，与原后端 rule-runtime explore 同口径。
    static func explore(source: OfflineSource, categoryUrl: String,
                        page: Int = 1) async -> [OfflineSearchBook]? {
        if source.isCaySource {
            return await exploreCay(source: source, categoryUrl: categoryUrl, page: page)
        }
        guard let list = await exploreLegacy(
            source: source, categoryUrl: categoryUrl, page: page
        ) else { return nil }
        return await SourceModuleEngine.transformBookList(
            books: list, operation: .explore, sourceID: source.id)
    }

    static func explore(source: OfflineSource) async -> [OfflineSearchBook]? {
        if source.isCaySource {
            return await exploreCay(source: source, categoryUrl: "", page: 1)
        }
        guard let list = await exploreLegacy(
            source: source, categoryUrl: nil, page: 1
        ) else { return nil }
        return await SourceModuleEngine.transformBookList(
            books: list, operation: .explore, sourceID: source.id)
    }

    /// 规则源探索：轻量 HTML 引擎可处理的先走 NativeHTMLSearch；
    /// 需要 JS、@js 字段、模块变换或复杂选择器时，用独立的有头
    /// 规则运行时重跑。临时源的 URL/ID 与原源相同，不能借用池，
    /// 否则可能误取已池化的 WebView 运行时；用完立即释放。
    private static func exploreLegacy(
        source: OfflineSource, categoryUrl: String?, page: Int
    ) async -> [OfflineSearchBook]? {
        guard let data = source.rawJSON.data(using: .utf8),
              var dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        let rules: [String: Any]?
        let targetUrl: String
        if let categoryUrl {
            rules = (dict["ruleExplore"] as? [String: Any])
                ?? (dict["ruleSearch"] as? [String: Any])
            targetUrl = categoryUrl
                .replacingOccurrences(of: "{{page}}", with: String(page))
        } else {
            guard let exploreUrl = dict["exploreUrl"] as? String,
                  !exploreUrl.isEmpty else { return nil }
            rules = dict["ruleExplore"] as? [String: Any]
            targetUrl = exploreUrl
        }
        guard let rules, rules["bookList"] != nil else { return nil }
        dict["searchUrl"] = targetUrl
        dict["ruleSearch"] = rules
        dict.removeValue(forKey: "html")
        guard let raw = try? JSONSerialization.data(withJSONObject: dict),
              let rawText = String(data: raw, encoding: .utf8) else { return nil }
        let temp = OfflineSource(
            bookSourceUrl: source.bookSourceUrl,
            name: source.name,
            group: source.group,
            html: "",
            searchUrl: targetUrl,
            loginUrl: source.loginUrl,
            rawJSON: rawText,
            rewrites: source.rewrites,
            fileID: source.fileID,
            fileName: source.fileName
        )
        if let list = await NativeHTMLSearch.search(source: temp, keyword: ""),
           !list.isEmpty {
            return list
        }
        do {
            let runtime = try RuleSourceRuntime(source: temp)
            try await runtime.prepare()
            defer { runtime.dispose() }
            let value = try await runtime.search("", page: max(1, page))
            return OfflineSourceStore.mapResults(value).compactMap {
                OfflineSourceStore.shared.makeBook($0, source: source)
            }
        } catch {
            Diagnostics.shared.record(
                "EXPLORE",
                "规则书源「\(source.name)」分类探索失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Cay Source v1 探索（与规则源共用同一发现页）

    /// 用 APP 内置 CaySourceEngine 执行源声明的 `explore` 操作；
    /// 返回的地址采用与本地 Cay 搜索/阅读相同的编码，规则源、WebView 源、Cay 源都可进本地书架。
    private static func exploreCay(source: OfflineSource, categoryUrl: String,
                                   page: Int) async -> [OfflineSearchBook]? {
        guard let cay = caySource(source), !cay.explore.isEmpty else { return nil }
        let index: Int
        if categoryUrl.hasPrefix("cay-explore://"),
           let parsed = Int(categoryUrl.dropFirst("cay-explore://".count)),
           cay.explore.indices.contains(parsed) {
            index = parsed
        } else {
            index = 0
        }
        let engine = CaySourceEngine(source: cay)
        do {
            let metas = try await engine.explore(entry: cay.explore[index], page: max(1, page))
            return metas.map { meta in
                let url = CayOfflineURLCodec.bookURL(sourceID: cay.id, meta: meta)
                return OfflineSearchBook(
                    name: meta.name,
                    author: meta.author,
                    bookUrl: url,
                    tocUrl: url,
                    coverUrl: meta.cover,
                    intro: meta.intro,
                    kind: meta.kind,
                    lastChapter: meta.lastChapter,
                    sourceID: source.id,
                    sourceName: source.name,
                    referer: source.isWebViewSource ? source.bookSourceUrl : "",
                    mediaType: 0
                )
            }
        } catch {
            Diagnostics.shared.record(
                "EXPLORE", "Cay 书源「\(source.name)」探索失败：\(error.localizedDescription)")
            return nil
        }
    }

    private static func caySource(_ source: OfflineSource) -> CayBookSource? {
        guard let data = source.rawJSON.data(using: .utf8),
              let json = try? CayJSON.parse(data) else { return nil }
        return try? CayBookSource.decode(json)
    }
}

struct LocalSourceExploreView: View {
    let source: OfflineSource
    @State private var books: [OfflineSearchBook] = []
    @State private var loading = true
    @State private var error: String?
    @State private var previewBook: OfflineSearchBook?
    @State private var openingBook: OfflineSearchBook?

    private var exploreUrl: String {
        if source.isCaySource, let cay = source.rawJSON.data(using: .utf8)
            .flatMap({ try? CayJSON.parse($0) })
            .flatMap({ try? CayBookSource.decode($0) }) {
            return cay.explore.isEmpty ? "" : "cay-explore://0"
        }
        guard let data = source.rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return dict["exploreUrl"] as? String ?? ""
    }

    var body: some View {
        Group {
            if loading {
                ProgressView("正在加载分类…")
            } else if let error {
                ContentUnavailableView("加载失败", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if books.isEmpty {
                ContentUnavailableView("没有分类内容", systemImage: "square.grid.2x2")
            } else {
                List(books) { book in
                    Button {
                        previewBook = book
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.name).font(.subheadline)
                            Text(book.author.isEmpty ? book.sourceName : book.author)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("分类探索")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $previewBook) { book in
            LocalSearchBookDetailView(book: book) {
                previewBook = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    openingBook = book
                }
            }
        }
        .fullScreenCover(item: $openingBook) { book in
            AdaptiveLocalReader(localBook: book)
        }
        .task {
            guard !exploreUrl.isEmpty else {
                loading = false
                error = "这个书源没有配置 exploreUrl"
                return
            }
            if let list = await NativeRuleExplore.explore(source: source) {
                books = list
            } else {
                error = "原生规则暂时无法解析该分类页"
            }
            loading = false
        }
    }
}
