import SwiftUI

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

    var feedURLs: [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    func add(_ urlString: String) async {
        var value = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.contains("://") { value = "https://" + value }
        guard let url = URL(string: value), url.scheme?.hasPrefix("http") == true else { return }
        var urls = feedURLs
        guard !urls.contains(value) else { return }
        urls.append(value)
        UserDefaults.standard.set(urls, forKey: key)
        await refresh()
    }

    func remove(_ url: String) {
        var urls = feedURLs
        urls.removeAll { $0 == url }
        UserDefaults.standard.set(urls, forKey: key)
        feeds.removeAll { $0.url == url }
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

    var body: some View {
        List {
            if store.feeds.isEmpty && !store.loading {
                Text(store.feedURLs.isEmpty ? "还没有 RSS 订阅，点右上角添加。" : "还没有加载到文章，下拉刷新试试。")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.feeds) { feed in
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
        .toolbar {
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
                Task { await store.add(newURL) }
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
