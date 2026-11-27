import SwiftUI
import UniformTypeIdentifiers

struct LocalRssArticle: Identifiable, Hashable {
    let title: String
    let link: String
    let summary: String
    let pubDate: String

    var id: String { link.isEmpty ? title + pubDate : link }
}

struct LocalRssFeed: Identifiable {
    let url: String
    let title: String
    let articles: [LocalRssArticle]
    let error: String?

    var id: String { url }
}

@MainActor
final class LocalRssStore: ObservableObject {
    static let shared = LocalRssStore()

    @Published private(set) var feeds: [LocalRssFeed] = []
    @Published private(set) var loading = false

    private let key = "local.rss.feeds"
    private let groupsKey = "local.rss.groups"

    var feedURLs: [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    func add(_ urlString: String, group: String = "") async {
        await addMany([urlString], group: group)
    }

    func addMany(_ list: [String], group: String = "") async {
        var urls = feedURLs
        var groups = groupMap
        for raw in list {
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.contains("://") { value = "https://" + value }
            guard let url = URL(string: value), url.scheme?.hasPrefix("http") == true else { continue }
            if !urls.contains(value) { urls.append(value) }
            if !group.isEmpty { groups[value] = group }
        }
        UserDefaults.standard.set(urls, forKey: key)
        UserDefaults.standard.set(groups, forKey: groupsKey)
        await refresh()
    }

    func remove(_ url: String) {
        var urls = feedURLs
        urls.removeAll { $0 == url }
        UserDefaults.standard.set(urls, forKey: key)
        var groups = groupMap
        groups.removeValue(forKey: url)
        UserDefaults.standard.set(groups, forKey: groupsKey)
        feeds.removeAll { $0.url == url }
    }

    private var groupMap: [String: String] {
        UserDefaults.standard.dictionary(forKey: groupsKey) as? [String: String] ?? [:]
    }

    func group(for url: String) -> String {
        groupMap[url] ?? ""
    }

    var groups: [String] {
        Array(Set(groupMap.values.filter { !$0.isEmpty })).sorted()
    }

    func setGroup(_ group: String, for url: String) {
        var map = groupMap
        if group.isEmpty { map.removeValue(forKey: url) } else { map[url] = group }
        UserDefaults.standard.set(map, forKey: groupsKey)
    }

    func replaceFeedURLs(_ urls: [String]) {
        UserDefaults.standard.set(urls, forKey: key)
        Task { await refresh() }
    }

    func refresh() async {
        let urls = feedURLs
        guard !urls.isEmpty else {
            feeds = []
            return
        }
        loading = true
        let loaded = await withTaskGroup(of: LocalRssFeed.self) { group in
            for url in urls {
                group.addTask {
                    await LocalRssStore.loadFeed(url)
                }
            }
            var result: [LocalRssFeed] = []
            for await feed in group {
                result.append(feed)
            }
            return result
        }
        feeds = loaded.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        loading = false
    }

    private static func loadFeed(_ urlString: String) async -> LocalRssFeed {
        guard let url = URL(string: urlString) else {
            return LocalRssFeed(url: urlString, title: urlString, articles: [], error: "地址不合法")
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 25
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return LocalRssFeed(url: urlString, title: url.host ?? urlString, articles: [], error: "HTTP \(http.statusCode)")
            }
            let parser = RSSParser(baseURL: url)
            let xml = XMLParser(data: data)
            xml.delegate = parser
            guard xml.parse() else {
                return LocalRssFeed(url: urlString, title: url.host ?? urlString, articles: [], error: "RSS 解析失败")
            }
            let title = parser.feedTitle.isEmpty ? (url.host ?? urlString) : parser.feedTitle
            return LocalRssFeed(url: urlString, title: title, articles: Array(parser.articles.prefix(40)), error: nil)
        } catch {
            return LocalRssFeed(url: urlString, title: url.host ?? urlString, articles: [], error: error.localizedDescription)
        }
    }
}

private final class RSSParser: NSObject, XMLParserDelegate {
    var feedTitle = ""
    var articles: [LocalRssArticle] = []

    private let baseURL: URL
    private var inItem = false
    private var currentElement = ""
    private var buffer = ""
    private var itemTitle = ""
    private var itemLink = ""
    private var itemSummary = ""
    private var itemDate = ""

    init(baseURL: URL) {
        self.baseURL = baseURL
        super.init()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
        currentElement = name
        buffer = ""
        if name == "item" || name == "entry" {
            inItem = true
            itemTitle = ""
            itemLink = ""
            itemSummary = ""
            itemDate = ""
        }
        if name == "link", inItem, let href = attributeDict["href"], !href.isEmpty {
            itemLink = resolve(href)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if inItem {
            switch name {
            case "title": itemTitle = value
            case "link":
                if itemLink.isEmpty { itemLink = resolve(value) }
            case "description", "summary", "content":
                if itemSummary.isEmpty { itemSummary = clean(value) }
            case "pubdate", "published", "updated":
                if itemDate.isEmpty { itemDate = value }
            case "item", "entry":
                if !itemTitle.isEmpty || !itemLink.isEmpty {
                    articles.append(LocalRssArticle(
                        title: itemTitle.isEmpty ? (itemLink.isEmpty ? "无标题" : itemLink) : itemTitle,
                        link: itemLink,
                        summary: itemSummary,
                        pubDate: itemDate
                    ))
                }
                inItem = false
            default:
                break
            }
        } else if name == "title", feedTitle.isEmpty {
            feedTitle = value
        }
        currentElement = ""
        buffer = ""
    }

    private func resolve(_ value: String) -> String {
        guard !value.isEmpty,
              let url = URL(string: value, relativeTo: baseURL) else { return value }
        return url.absoluteURL.absoluteString
    }

    private func clean(_ html: String) -> String {
        let stripped = html.replacingOccurrences(
            of: "<[^>]+>",
            with: " ",
            options: .regularExpression
        )
        return stripped
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct LocalRssView: View {
    @ObservedObject private var store = LocalRssStore.shared
    @ObservedObject private var readStore = RssReadStore.shared
    @State private var showAdd = false
    @State private var newURL = ""
    @State private var articleURL: URL?
    @State private var selectedGroup = ""
    @State private var showFilePicker = false

    private func groupChip(_ title: String, value: String) -> some View {
        Button {
            selectedGroup = value
        } label: {
            Text(title)
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selectedGroup == value ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .foregroundStyle(selectedGroup == value ? Color.white : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    private static func parseRssList(_ data: Data) -> [String] {
        if let object = try? JSONSerialization.jsonObject(with: data) {
            var result: [String] = []
            func collect(_ value: Any) {
                if let text = value as? String, text.contains("://") { result.append(text) }
                else if let dict = value as? [String: Any] {
                    for key in ["sourceUrl", "url", "xmlUrl"] {
                        if let text = dict[key] as? String, text.contains("://") { result.append(text) }
                    }
                }
            }
            if let array = object as? [Any] { array.forEach(collect) }
            else if let dict = object as? [String: Any] {
                if let array = (dict["sources"] ?? dict["feeds"] ?? dict["subscriptions"]) as? [Any] {
                    array.forEach(collect)
                } else { collect(dict) }
            }
            if !result.isEmpty { return result }
        }
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        let regex = try? NSRegularExpression(pattern: "xmlUrl=\"([^\"]+)\"", options: [.caseInsensitive])
        let ns = text as NSString
        return regex?.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            let range = $0.range(at: 1)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        } ?? []
    }

    private var visibleFeeds: [LocalRssFeed] {
        selectedGroup.isEmpty ? store.feeds : store.feeds.filter { store.group(for: $0.url) == selectedGroup }
    }

    var body: some View {
        List {
            if !store.groups.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            groupChip("全部", value: "")
                            ForEach(store.groups, id: \.self) { group in
                                groupChip(group, value: group)
                            }
                        }
                    }
                }
            }
            if store.feeds.isEmpty && !store.loading {
                Text(store.feedURLs.isEmpty ? "还没有 RSS 订阅，点右上角添加。" : "还没有加载到文章，下拉刷新试试。")
                    .foregroundStyle(.secondary)
            }
            ForEach(visibleFeeds) { feed in
                Section {
                    if let error = feed.error {
                        Text(error).font(.caption2).foregroundStyle(.red)
                    }
                    ForEach(feed.articles) { article in
                        Button {
                            readStore.markRead(article.link)
                            if let url = URL(string: article.link) {
                                articleURL = url
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Circle()
                                    .fill(readStore.isRead(article.link) ? Color.clear : Color.accentColor)
                                    .frame(width: 6, height: 6)
                                    .padding(.top, 7)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(article.title)
                                        .font(.subheadline.weight(readStore.isRead(article.link) ? .regular : .semibold))
                                        .lineLimit(2)
                                    if !article.summary.isEmpty {
                                        Text(article.summary)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    if !article.pubDate.isEmpty {
                                        Text(article.pubDate)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text(feed.title)
                        Spacer()
                        Button {
                            store.remove(feed.url)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .navigationTitle("RSS 订阅")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .task {
            if store.feeds.isEmpty { await store.refresh() }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.json, .xml, .data, .item], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                let list = Self.parseRssList(data)
                Task { await store.addMany(list, group: selectedGroup) }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        showFilePicker = true
                    } label: {
                        Label("从文件导入 OPML/JSON", systemImage: "square.and.arrow.down")
                    }
                    Button(role: .destructive) {
                        store.replaceFeedURLs([])
                        store.refresh()
                    } label: {
                        Label("删除全部订阅", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("全部已读") {
                    readStore.markAll(store.feeds.flatMap { $0.articles.map(\.link) })
                }
                .font(.caption)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    newURL = ""
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .alert("添加 RSS 订阅", isPresented: $showAdd) {
            TextField("RSS / Atom 地址", text: $newURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("添加") {
                Task { await store.add(newURL, group: selectedGroup) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本地模式直接抓取订阅源，不经过后端。")
        }
        .sheet(item: Binding(
            get: { articleURL.map(RssURLBox.init) },
            set: { if $0 == nil { articleURL = nil } }
        )) { box in
            NavigationStack {
                LocalRssArticleView(url: box.url)
            }
        }
    }
}

private struct RssURLBox: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
    init(_ url: URL) { self.url = url }
}

private struct LocalRssArticleView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        WebView(url: url, loading: $loading, error: $error)
            .overlay {
                if loading { ProgressView() }
            }
            .navigationTitle("文章")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("加载失败", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("好") { error = nil }
            } message: {
                Text(error ?? "")
            }
    }
}
