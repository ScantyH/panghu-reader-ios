import SwiftUI

@MainActor
enum NativeRuleExplore {
    /// 探索分类本地解析（与原后端 parseExploreKinds 同口径）：
    /// exploreUrl 两种写法 [{title,url}] 或「标题::地址」逐行。
    static func kinds(source: OfflineSource) -> [ExploreKind] {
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
        guard let data = source.rawJSON.data(using: .utf8),
              var dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        let rules = (dict["ruleExplore"] as? [String: Any])
            ?? (dict["ruleSearch"] as? [String: Any])
        guard let rules, rules["bookList"] != nil else { return nil }
        dict["searchUrl"] = categoryUrl
            .replacingOccurrences(of: "{{page}}", with: String(page))
        dict["ruleSearch"] = rules
        dict.removeValue(forKey: "html")
        guard let raw = try? JSONSerialization.data(withJSONObject: dict),
              let rawText = String(data: raw, encoding: .utf8) else { return nil }
        let temp = OfflineSource(
            bookSourceUrl: source.bookSourceUrl,
            name: source.name,
            group: source.group,
            html: "",
            searchUrl: dict["searchUrl"] as? String ?? categoryUrl,
            loginUrl: source.loginUrl,
            rawJSON: rawText,
            rewrites: source.rewrites,
            fileID: source.fileID,
            fileName: source.fileName
        )
        guard let list = await NativeHTMLSearch.search(
            source: temp, keyword: "") else { return nil }
        return await SourceModuleEngine.transformBookList(
            books: list, operation: .explore, sourceID: source.id)
    }

    static func explore(source: OfflineSource) async -> [OfflineSearchBook]? {
        guard let data = source.rawJSON.data(using: .utf8),
              var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exploreUrl = dict["exploreUrl"] as? String,
              !exploreUrl.isEmpty,
              let rules = dict["ruleExplore"] as? [String: Any] else { return nil }
        dict["searchUrl"] = exploreUrl
        dict["ruleSearch"] = rules
        dict.removeValue(forKey: "html")
        guard let raw = try? JSONSerialization.data(withJSONObject: dict),
              let rawText = String(data: raw, encoding: .utf8) else { return nil }
        let temp = OfflineSource(
            bookSourceUrl: source.bookSourceUrl,
            name: source.name,
            group: source.group,
            html: "",
            searchUrl: exploreUrl,
            loginUrl: source.loginUrl,
            rawJSON: rawText,
            rewrites: source.rewrites,
            fileID: source.fileID,
            fileName: source.fileName
        )
        guard let list = await NativeHTMLSearch.search(source: temp, keyword: "") else { return nil }
        return await SourceModuleEngine.transformBookList(books: list, operation: .explore, sourceID: source.id)
    }
}

struct LocalSourceExploreView: View {
    let source: OfflineSource
    @State private var books: [OfflineSearchBook] = []
    @State private var loading = true
    @State private var error: String?

    private var exploreUrl: String {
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
                        // 复用搜索结果的打开流程由父视图处理；这里仅展示。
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
