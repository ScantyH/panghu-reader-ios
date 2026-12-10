import SwiftUI

/// 服务端正文缓存：和本机章节缓存分开管理。
struct ServerCacheView: View {
    @EnvironmentObject private var session: Session
    @State private var books: [ServerCacheBook] = []
    @State private var groups: [BookGroup] = []
    @State private var loading = true
    @State private var error: String?
    @State private var busy = false
    @State private var message: String?

    private var cachedBooks: [ServerCacheBook] { books.filter { $0.cachedChapterCount > 0 } }
    private var total: Int { cachedBooks.reduce(0) { $0 + $1.cachedChapterCount } }
    private var groupNames: [Int: String] {
        Dictionary(uniqueKeysWithValues: groups.map { ($0.groupId, $0.groupName) })
    }
    private var grouped: [(String, [ServerCacheBook])] {
        let sorted = Dictionary(grouping: cachedBooks) { groupNames[$0.group] ?? "未分组" }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
        // 「未分组」显式固定放最后，不按组名字符串混排。
        return sorted.sorted { ($0.0 == "未分组" ? 1 : 0) < ($1.0 == "未分组" ? 1 : 0) }
    }

    private func groupTotal(_ items: [ServerCacheBook]) -> Int {
        items.reduce(0) { $0 + $1.cachedChapterCount }
    }

    var body: some View {
        Group {
            if loading && books.isEmpty {
                ProgressView()
            } else if let error, books.isEmpty {
                ErrorState(message: error) { Task { await load() } }
            } else if cachedBooks.isEmpty {
                EmptyStateView(icon: "externaldrive", title: "书架还是空的", message: "加入书籍并缓存章节后，这里会显示服务端缓存。")
            } else {
                List {
                    Section {
                        LabeledContent("已缓存章节", value: "\(total) 章")
                        LabeledContent("书籍", value: "\(cachedBooks.count) 本")
                    } footer: {
                        Text("这是后端保存的正文缓存；本机缓存请在「章节缓存」里管理。")
                    }

                    ForEach(grouped, id: \.0) { group, items in
                        NavigationLink {
                            ServerCacheGroupView(
                                title: group,
                                items: items,
                                busy: $busy,
                                onClear: { book in await clear(book) }
                            )
                        } label: {
                            HStack {
                                Text(group).font(.subheadline.weight(.medium))
                                Spacer()
                                Text("\(items.count) 本 · \(groupTotal(items)) 章")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("服务端缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .overlay {
            if busy { ProgressView().padding(18).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14)) }
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        do {
            async let cacheList = client.shelfCacheInfo()
            async let groupList = client.groups()
            books = try await cacheList
            groups = (try? await groupList) ?? []
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func clear(_ book: ServerCacheBook) async {
        guard let client = session.client else { return }
        busy = true
        do {
            try await client.deleteBookCache(bookUrl: book.bookUrl)
            await load()
            message = "已清除《\(book.name)》的服务端缓存"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }
}

/// 服务端缓存分组详情页：列该组各书，行 UI 与清除逻辑与列表旧版一致。
/// 清除后由父页 load() 重拉，回列表时统计刷新。
private struct ServerCacheGroupView: View {
    let title: String
    let items: [ServerCacheBook]
    @Binding var busy: Bool
    let onClear: (ServerCacheBook) async -> Void

    var body: some View {
        List {
            ForEach(items) { book in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(book.name).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text("已缓存 \(book.cachedChapterCount) / \(book.totalChapterNum) 章")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("清除", role: .destructive) {
                        Task { await onClear(book) }
                    }
                    .font(.caption)
                    .disabled(busy)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if busy { ProgressView().padding(18).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14)) }
        }
    }
}
