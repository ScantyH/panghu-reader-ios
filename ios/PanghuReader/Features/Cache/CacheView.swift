import SwiftUI

/// 本机章节缓存管理：后端模式与本地模式共用。
/// 只按分组展示“有缓存的书”，分组左侧箭头展开，书后的三点菜单是
/// 「缓存后 20/50 章」与「清除本书缓存」。
struct CacheView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject private var library = LocalLibrary.shared
    @State private var books: [Book] = []
    @State private var groups: [BookGroup] = []
    @State private var counts: [String: Int] = [:]
    @State private var expanded: Set<Int> = []
    @State private var loading = true
    @State private var busy: String?
    @State private var message: String?

    private struct CacheSection: Identifiable {
        let id: Int
        let name: String
        let books: [Book]
    }

    private var cachedBooks: [Book] {
        books.filter { (counts[$0.bookUrl] ?? 0) > 0 }
    }

    /// 已缓存章节总数：只计 count > 0 的书，与服务端缓存统计口径一致。
    private var totalCached: Int {
        (cachedBooks + sourceBooks).reduce(0) { $0 + (counts[$1.bookUrl] ?? 0) }
    }

    /// 有缓存的书数：按 bookUrl 去重后计数。
    private var bookCount: Int {
        Set((cachedBooks + sourceBooks).map(\.bookUrl)).count
    }

    /// 本地模式下有些缓存来自书源搜索，书不在本地书库里，也照样列出来。
    private var sourceBooks: [Book] {
        guard session.localMode else { return [] }
        let known = Set(books.map(\.bookUrl))
        return counts.keys
            .filter { !known.contains($0) && (counts[$0] ?? 0) > 0 }
            .sorted()
            .map { key in
                let count = counts[key] ?? 0
                return Book(
                    bookUrl: key,
                    name: cacheTitle(key) ?? key,
                    author: "",
                    kind: "网络",
                    totalChapterNum: count,
                    durChapterIndex: min(count, 1)
                )
            }
    }

    private var sections: [CacheSection] {
        var buckets: [Int: [Book]] = [:]
        for book in cachedBooks {
            buckets[book.group, default: []].append(book)
        }
        for book in sourceBooks {
            buckets[0, default: []].append(book)
        }
        let names = Dictionary(uniqueKeysWithValues: groups.map { ($0.groupId, $0.groupName) })
        var ordered: [CacheSection] = []
        if let items = buckets[0], !items.isEmpty {
            ordered.append(CacheSection(id: 0, name: "未分组", books: sorted(items)))
        }
        for group in groups {
            if let items = buckets[group.groupId], !items.isEmpty {
                ordered.append(CacheSection(id: group.groupId, name: group.groupName, books: sorted(items)))
            }
        }
        for (id, items) in buckets where id != 0 && names[id] == nil && !items.isEmpty {
            ordered.append(CacheSection(id: id, name: "未分组", books: sorted(items)))
        }
        return ordered
    }

    private func sorted(_ items: [Book]) -> [Book] {
        items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Group {
            if loading && books.isEmpty && counts.isEmpty {
                ProgressView()
            } else if sections.isEmpty {
                EmptyStateView(
                    icon: "internaldrive",
                    title: "还没有章节缓存",
                    message: "打开一本书，在阅读界面的三点菜单里缓存章节后，这里会按分组显示。"
                )
            } else {
                List {
                    Section {
                        LabeledContent("已缓存章节", value: "\(totalCached) 章")
                        LabeledContent("书籍", value: "\(bookCount) 本")
                    } footer: {
                        Text("这是本机缓存：点开看才缓存到手机，与后端缓存互不影响。")
                    }

                    ForEach(sections) { section in
                        Section {
                            Button {
                                toggle(section.id)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: expanded.contains(section.id) ? "chevron.down" : "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 14)
                                    Image(systemName: section.id == 0 ? "tray" : "folder")
                                        .foregroundStyle(.secondary)
                                    Text(section.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(section.books.count) 本")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if expanded.contains(section.id) {
                                ForEach(section.books) { book in
                                    row(book)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("章节缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .onAppear {
            if !books.isEmpty { Task { await load() } }
        }
        .overlay {
            if let busy {
                VStack(spacing: 8) {
                    ProgressView()
                    Text(busy).font(.caption).foregroundStyle(.secondary)
                }
                .padding(18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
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

    private func row(_ book: Book) -> some View {
        let cached = counts[book.bookUrl] ?? 0
        return HStack(spacing: 12) {
            CoverImage(url: coverURL(for: book), name: book.name)
                .frame(width: 42, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(book.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Text("本机已缓存 \(cached) / \(max(book.totalChapterNum, cached)) 章")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                if session.localMode {
                    Button("清除本书缓存", role: .destructive) { clear(book) }
                } else {
                    Button("缓存后 20 章") { Task { await cache(book, count: 20) } }
                    Button("缓存后 50 章") { Task { await cache(book, count: 50) } }
                    Divider()
                    Button("清除本书缓存", role: .destructive) { Task { await clearRemote(book) } }
                        .disabled(cached == 0)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.vertical, 2)
        .swipeActions {
            Button(role: .destructive) {
                clear(book)
            } label: {
                Label("清除", systemImage: "trash")
            }
        }
    }

    private func toggle(_ id: Int) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    private func coverURL(for book: Book) -> URL? {
        if session.localMode { return ShelfBridge.coverURL(for: book.bookUrl) }
        return session.client?.coverURL(for: book)
    }

    private func cacheTitle(_ key: String) -> String? {
        guard let count = counts[key], count > 0 else { return nil }
        for index in 0..<count {
            if let title = ReaderCache.loadChapter(bookUrl: key, index: index)?.title, !title.isEmpty {
                return title
            }
        }
        return nil
    }

    private func load() async {
        if session.localMode {
            let snapshot = ShelfBridge.snapshot()
            books = snapshot.books
            groups = snapshot.groups
            counts = await Task.detached(priority: .userInitiated) { ReaderCache.chapterCounts() }.value
            loading = false
            return
        }
        guard let client = session.client else {
            loading = false
            return
        }
        loading = true
        books = (try? await client.bookshelf()) ?? []
        let fetched = (try? await client.groups()) ?? []
        groups = ShelfBridge.orderedGroups(
            fetched.filter { $0.groupId != 0 },
            scope: ShelfBridge.orderScope(session: session),
            local: false
        )
        counts = await Task.detached(priority: .userInitiated) { ReaderCache.chapterCounts() }.value
        loading = false
    }

    /// 后端模式：章节本地直连书源下载到本机（导入 TXT 书走后端
    /// 书籍内容），不拉后端缓存、不用后端缓存接口。
    private func cache(_ book: Book, count: Int) async {
        guard let client = session.client else { return }
        let provider = BackendReaderDataProvider(book: book, client: client)
        busy = "缓存《\(book.name)》后 \(count) 章…"
        do {
            let chapters = try await provider.chapters()
            let total = chapters.count
            guard total > 0 else {
                busy = nil
                message = "没有拉到目录，缓存未开始"
                return
            }
            let start = min(max(0, book.durChapterIndex), total - 1)
            let end = min(total, start + count)
            var done = 0
            for index in start..<end {
                if ReaderCache.loadChapter(
                    bookUrl: book.bookUrl, index: index) != nil {
                    done += 1
                    continue
                }
                do {
                    let text = try await provider.content(
                        index: index, convert: nil)
                    ReaderCache.saveChapter(
                        bookUrl: book.bookUrl, index: index,
                        title: chapters[index].title, text: text)
                    done += 1
                } catch {
                    busy = nil
                    counts = await Task.detached(priority: .userInitiated) {
                        ReaderCache.chapterCounts()
                    }.value
                    message = "缓存中断：\(error.localizedDescription)（已完成 \(done) 章）"
                    return
                }
            }
            counts = await Task.detached(priority: .userInitiated) {
                ReaderCache.chapterCounts()
            }.value
            busy = nil
            message = "已缓存 \(done) 章到本机"
        } catch {
            busy = nil
            message = "缓存中断：\(error.localizedDescription)"
        }
    }

    private func clear(_ book: Book) {
        ReaderCache.clear(bookUrl: book.bookUrl)
        // 同步函数：chapterCounts() 已是 O(1) 内存命中，不包 detached。
        counts = ReaderCache.chapterCounts()
        message = "已清除《\(book.name)》的本机缓存"
    }

    private func clearRemote(_ book: Book) async {
        clear(book)
    }
}
