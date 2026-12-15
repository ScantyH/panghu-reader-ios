import SwiftUI

struct RssView: View {
    @EnvironmentObject private var session: Session
    @State private var sources: [RssSource] = []
    @State private var loading = true
    @State private var refreshing = false
    @State private var showAdd = false
    @State private var newURL = ""
    @State private var newName = ""
    @State private var newGroup = ""
    @AppStorage("rss.activeGroup") private var activeGroup = ""
    @State private var message: String?
    @State private var showImportList = false
    @State private var importListURL = ""
    @State private var showDeleteAll = false

    private var groups: [String] {
        Array(Set(sources.map(\.sourceGroup).filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var visibleSources: [RssSource] {
        guard !activeGroup.isEmpty else { return sources }
        if activeGroup == "__none__" { return sources.filter { $0.sourceGroup.isEmpty } }
        return sources.filter { $0.sourceGroup == activeGroup }
    }

    var body: some View {
        Group {
            if loading && sources.isEmpty {
                ProgressView()
            } else if sources.isEmpty {
                EmptyStateView(icon: "dot.radiowaves.left.and.right", title: "还没有订阅源",
                               message: "右上角添加 RSS / Atom 订阅地址。")
            } else {
                VStack(spacing: 0) {
                    if !groups.isEmpty || sources.contains(where: { $0.sourceGroup.isEmpty }) {
                        groupChips
                    }
                    if visibleSources.isEmpty {
                        EmptyStateView(icon: "folder", title: "该分组暂无订阅", message: "切换到其他分组或全部。")
                    } else {
                        List {
                            ForEach(visibleSources) { source in
                                NavigationLink {
                                    RssArticlesView(source: source)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(source.sourceName).font(.subheadline.weight(.medium))
                                        Text(source.sourceUrl)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        if !source.sourceGroup.isEmpty {
                                            Text(source.sourceGroup)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                                .swipeActions {
                                    Button(role: .destructive) {
                                        Task { await remove(source) }
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                }
            }
        }
        .navigationTitle("RSS 订阅")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        newURL = ""
                        newName = ""
                        newGroup = ""
                        showAdd = true
                    } label: {
                        Label("添加订阅源", systemImage: "plus")
                    }
                    Button {
                        importListURL = ""
                        showImportList = true
                    } label: {
                        Label("从链接导入订阅清单", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        Label(refreshing ? "刷新中…" : "刷新全部", systemImage: "arrow.clockwise")
                    }
                    .disabled(refreshing)
                    Button(role: .destructive) {
                        showDeleteAll = true
                    } label: {
                        Label("删除全部订阅", systemImage: "trash")
                    }
                    .disabled(sources.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showAdd) { addSheet }
        .sheet(isPresented: $showImportList) {
            NavigationStack {
                Form {
                    Section("清单地址") {
                        TextField("JSON 清单地址", text: $importListURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    Section {
                        Text("支持包含多个 sourceUrl 的 JSON 数组。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("导入订阅清单")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showImportList = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入") {
                            Task { await importList() }
                        }
                        .disabled(importListURL.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
        .confirmationDialog("删除全部订阅？", isPresented: $showDeleteAll, titleVisibility: .visible) {
            Button("删除全部", role: .destructive) { Task { await deleteAll() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除订阅源，不会删除已缓存的文章。")
        }
        .task { await load() }
        .refreshable { await load() }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                groupChip("全部", value: "")
                if sources.contains(where: { $0.sourceGroup.isEmpty }) {
                    groupChip("未分组", value: "__none__")
                }
                ForEach(groups, id: \.self) { group in
                    groupChip(group, value: group)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func groupChip(_ title: String, value: String) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.15)) { activeGroup = value }
        } label: {
            Text(title)
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(activeGroup == value ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .foregroundStyle(activeGroup == value ? Color.white : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section("订阅地址") {
                    TextField("RSS 地址", text: $newURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("名称（可空）", text: $newName)
                    TextField("分组（可空）", text: $newGroup)
                }
                Section {
                    Text("支持 RSS 2.0 与 Atom。添加后可以在列表里下拉刷新文章。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("添加订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAdd = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") { Task { await add() } }
                        .disabled(newURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        sources = (try? await client.rssSources()) ?? []
        if !activeGroup.isEmpty,
           activeGroup != "__none__",
           !sources.contains(where: { $0.sourceGroup == activeGroup }) {
            activeGroup = ""
        }
        loading = false
    }

    private func add() async {
        guard let client = session.client else { return }
        let url = newURL.trimmingCharacters(in: .whitespaces)
        do {
            try await client.saveRssSource(
                sourceUrl: url,
                name: newName.trimmingCharacters(in: .whitespaces),
                group: newGroup.trimmingCharacters(in: .whitespaces)
            )
            showAdd = false
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func remove(_ source: RssSource) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteRssSource(sourceUrl: source.sourceUrl)
            sources.removeAll { $0.sourceUrl == source.sourceUrl }
        } catch {
            message = error.localizedDescription
        }
    }

    private func importList() async {
        guard let client = session.client else { return }
        let url = importListURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        refreshing = true
        do {
            // 清单文件本地直抓解析，订阅源列表仍存后端同步。
            let items = try await RemoteSourceFetch.fetchItems(url: url)
            let list: [RssSource] = items.compactMap { item in
                guard let dict = item as? [String: Any] else { return nil }
                let sourceUrl = dict["sourceUrl"] as? String ?? ""
                guard !sourceUrl.isEmpty else { return nil }
                return RssSource(
                    sourceUrl: sourceUrl,
                    sourceName: dict["sourceName"] as? String ?? "未命名订阅",
                    sourceGroup: dict["sourceGroup"] as? String ?? "")
            }
            guard !list.isEmpty else { throw LocalLibraryError.message("清单里没有订阅源") }
            try await client.saveRssSources(list)
            message = "已导入 \(list.count) 个订阅源"
            await load()
        } catch {
            message = error.localizedDescription
        }
        refreshing = false
    }

    private func deleteAll() async {
        guard let client = session.client else { return }
        refreshing = true
        do {
            try await client.deleteRssSources(sources.map(\.sourceUrl))
            await load()
            message = "已删除全部订阅源"
        } catch {
            message = error.localizedDescription
        }
        refreshing = false
    }

    private func refreshAll() async {
        refreshing = true
        // 文章本地直抓刷新，不经后端代抓。
        var failed = 0
        for source in sources {
            let feed = await LocalRssStore.loadFeed(source.sourceUrl)
            if feed.error != nil { failed += 1 }
        }
        message = failed == 0
            ? "已刷新全部订阅源"
            : "已刷新，\(failed) 个订阅源抓取失败"
        refreshing = false
    }
}

struct RssArticlesView: View {
    @EnvironmentObject private var session: Session
    let source: RssSource
    @ObservedObject private var readStore = RssReadStore.shared

    @State private var articles: [RssArticle] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        Group {
            if loading && articles.isEmpty {
                ProgressView()
            } else if let error, articles.isEmpty {
                ErrorState(message: error) { Task { await load(refresh: true) } }
            } else if articles.isEmpty {
                EmptyStateView(icon: "doc.text", title: "没有文章", message: "下拉刷新试试。")
            } else {
                List(articles) { article in
                    NavigationLink {
                        RssArticleView(article: article)
                            .onAppear { readStore.markRead(article.link) }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Circle()
                                .fill(readStore.isRead(article.link) ? Color.clear : Color.primary)
                                .frame(width: 6, height: 6)
                                .padding(.top, 7)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(article.title)
                                    .font(.subheadline.weight(readStore.isRead(article.link) ? .regular : .semibold))
                                    .lineLimit(2)
                                if !article.pubDate.isEmpty {
                                    Text(article.pubDate)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if !article.description.isEmpty {
                                    Text(article.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.plain)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("全部已读") {
                            readStore.markAll(articles.map(\.link))
                        }
                        .font(.caption)
                    }
                }
            }
        }
        .navigationTitle(source.sourceName)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load(refresh: true) }
    }

    private func load(refresh: Bool = false) async {
        _ = refresh
        loading = true
        error = nil
        // 文章列表本地直抓订阅源解析，不经后端代抓。
        let feed = await LocalRssStore.loadFeed(source.sourceUrl)
        if let feedError = feed.error, feed.articles.isEmpty {
            error = feedError
        } else {
            articles = feed.articles.map {
                RssArticle(title: $0.title, link: $0.link,
                           description: $0.summary, pubDate: $0.pubDate,
                           sourceName: source.sourceName)
            }
        }
        loading = false
    }
}

struct RssArticleView: View {
    @EnvironmentObject private var session: Session
    let article: RssArticle

    @State private var content = ""
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(article.title)
                    .font(.title3.weight(.semibold))
                HStack(spacing: 8) {
                    if !article.sourceName.isEmpty {
                        Text(article.sourceName).font(.caption).foregroundStyle(.secondary)
                    }
                    if !article.pubDate.isEmpty {
                        Text(article.pubDate).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let url = URL(string: article.link), !article.link.isEmpty {
                        Link("原文", destination: url).font(.caption)
                    }
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 20)
                } else if let error {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text(content)
                        .font(.callout)
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)
        }
        .navigationTitle("文章")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        guard !article.link.isEmpty,
              let url = URL(string: article.link) else {
            loading = false
            return
        }
        loading = true
        do {
            // 文章正文本地直抓原文页提取文本，不经后端代抓。
            var request = URLRequest(url: url)
            request.timeoutInterval = 25
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
                    + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                    + "Version/18.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: request)
            let gb18030 = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(0x0632)))
            let html = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: gb18030) ?? ""
            content = Self.extractText(html)
            if content.isEmpty {
                content = article.description
            }
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private static func extractText(_ html: String) -> String {
        var text = html
        for tag in ["script", "style", "nav", "header", "footer"] {
            text = text.replacingOccurrences(
                of: "(?is)<\(tag)\\b[^>]*>.*?</\(tag)>",
                with: "\n", options: .regularExpression)
        }
        text = text.replacingOccurrences(
            of: "(?i)<br\\s*/?>|</p>|</div>|</li>|</h[1-6]>",
            with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, value) in [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
            ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
        ] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        return text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }
}
