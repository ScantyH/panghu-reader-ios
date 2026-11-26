import SwiftUI

struct RssView: View {
    @EnvironmentObject private var session: Session
    @State private var sources: [RssSource] = []
    @State private var loading = true
    @State private var refreshing = false
    @State private var showAdd = false
    @State private var newURL = ""
    @State private var newName = ""
    @State private var message: String?

    var body: some View {
        Group {
            if loading && sources.isEmpty {
                ProgressView()
            } else if sources.isEmpty {
                EmptyStateView(icon: "dot.radiowaves.left.and.right", title: "还没有订阅源",
                               message: "右上角添加 RSS / Atom 订阅地址。")
            } else {
                List {
                    ForEach(sources) { source in
                        NavigationLink {
                            RssArticlesView(source: source)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.sourceName).font(.subheadline.weight(.medium))
                                Text(source.sourceUrl)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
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
        .navigationTitle("RSS 订阅")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        newURL = ""
                        newName = ""
                        showAdd = true
                    } label: {
                        Label("添加订阅源", systemImage: "plus")
                    }
                    Button {
                        Task { await refreshAll() }
                    } label: {
                        Label(refreshing ? "刷新中…" : "刷新全部", systemImage: "arrow.clockwise")
                    }
                    .disabled(refreshing)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showAdd) { addSheet }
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

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section("订阅地址") {
                    TextField("RSS 地址", text: $newURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("名称（可空）", text: $newName)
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
        loading = false
    }

    private func add() async {
        guard let client = session.client else { return }
        let url = newURL.trimmingCharacters(in: .whitespaces)
        do {
            try await client.saveRssSource(sourceUrl: url, name: newName.trimmingCharacters(in: .whitespaces), group: "")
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

    private func refreshAll() async {
        guard let client = session.client else { return }
        refreshing = true
        do {
            try await client.refreshRss()
            message = "已刷新全部订阅源"
        } catch {
            message = error.localizedDescription
        }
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
                                .fill(readStore.isRead(article.link) ? Color.clear : Color.accentColor)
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
        guard let client = session.client else { return }
        loading = true
        error = nil
        do {
            articles = try await client.rssArticles(sourceUrl: source.sourceUrl, refresh: refresh)
        } catch {
            self.error = error.localizedDescription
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
        guard let client = session.client, !article.link.isEmpty else {
            loading = false
            return
        }
        loading = true
        do {
            content = try await client.rssContent(link: article.link)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}
