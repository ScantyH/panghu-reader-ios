import SwiftUI
import UIKit

struct BookmarksView: View {
    @EnvironmentObject private var session: Session
    @State private var bookmarks: [Bookmark] = []
    @State private var books: [String: Book] = [:]
    @State private var loading = true
    @State private var error: String?
    /// 1.9.135：书签入口改 fullScreenCover（与其他入口统一），不再经
    /// 我的页外层 NavigationStack 直推，堵外层栈旁路。
    @State private var opening: Bookmark?
    /// 1.9.142：书签行屏幕坐标（按书签 id 记），封面放大从点按行起跳。
    @State private var rowFrames: [String: CGRect] = [:]

    private struct BookmarkSection: Identifiable {
        let url: String
        let name: String
        let items: [Bookmark]
        var id: String { url }
    }

    /// PF-41：分组结果缓存，只在 bookmarks/books 变化时重算。
    @State private var cachedGrouped: [BookmarkSection] = []

    private var grouped: [BookmarkSection] { cachedGrouped }

    private func recomputeGrouped() {
        cachedGrouped = Dictionary(grouping: bookmarks, by: { $0.bookUrl })
            .map { url, items in
                BookmarkSection(
                    url: url,
                    name: books[url]?.name ?? url,
                    items: items.sorted { $0.chapterIndex < $1.chapterIndex }
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Group {
            if loading && bookmarks.isEmpty {
                ProgressView()
            } else if bookmarks.isEmpty {
                EmptyStateView(icon: "bookmark", title: "还没有书签", message: "阅读时点顶部的书签按钮即可收藏当前位置。")
            } else {
                List {
                    ForEach(grouped) { group in
                        Section(group.name) {
                            ForEach(group.items) { bookmark in
                                row(bookmark, section: group)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("书签管理")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $opening) { bookmark in
            if let book = books[bookmark.bookUrl] {
                // 1.9.129：书签入口也走 BookOpeningView——之前直推
                // ReaderView，左缘右滑会直接退出阅读。
                // 1.9.135：改 fullScreenCover，不再经我的页外层 NavigationStack
                // 直推——外层栈的 interactivePopGestureRecognizer 没人关，
                // 是 zoom 拖拽之外的第二条退出旁路。封面走服务端代理地址
                // （与书架同一口径），内存没图时 BookOpeningView 直接显示
                // 内容、不闪一下。
                // 1.9.136：自定义转场里没有任何手势，退出只走左上角箭头。
                BookOpeningView(
                    coverURL: session.client?.coverURL(for: book),
                    title: book.name,
                    key: book.bookUrl,
                    sourceFrame: bookmarkSourceFrame(bookmark),
                    coverImage: session.client?.coverURL(for: book).flatMap { CoverCache.shared.cached($0) },
                    cornerRadius: 8
                ) {
                    ReaderView(book: book, startChapter: bookmark.chapterIndex)
                }
            }
        }
        // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
        .transaction { $0.disablesAnimations = true }
        .task { await load() }
        .refreshable { await load() }
        .onChange(of: bookmarks) { _, _ in recomputeGrouped() }
        .onChange(of: books) { _, _ in recomputeGrouped() }
        .alert("提示", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } }
        )) {
            Button("好") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    @ViewBuilder
    private func row(_ bookmark: Bookmark, section: BookmarkSection) -> some View {
        let content = HStack(spacing: 12) {
            Image(systemName: "bookmark.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(bookmark.chapterTitle.isEmpty ? "第 \(bookmark.chapterIndex + 1) 章" : bookmark.chapterTitle)
                    .font(.subheadline)
                    .lineLimit(1)
                Text("第 \(bookmark.chapterIndex + 1) 章")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
            rowFrames[bookmark.id] = $0
            if let frame = derivedCoverFrame(from: $0) {
                CoverFrameRegistry.shared.register(key: bookmark.bookUrl, frame: frame, cornerRadius: 8)
            }
        }

        if let book = books[section.url] {
            Button {
                // 1.9.142：封面放大打开（行里无封面图，起点取行左侧推算矩形；
                // 内存没图时占位位图放大、异步换高清图）。
                let url = session.client?.coverURL(for: book)
                CoverZoomOverlay.shared.open(CoverZoomRequest(
                    key: book.bookUrl, title: book.name, coverURL: url,
                    image: url.flatMap { CoverCache.shared.cached($0) },
                    sourceFrame: bookmarkSourceFrame(bookmark), cornerRadius: 8
                )) { opening = bookmark }
            } label: {
                content
            }
            .buttonStyle(.plain)
            .swipeActions {
                Button(role: .destructive) {
                    Task { await remove(bookmark) }
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        } else {
            content
                .swipeActions {
                    Button(role: .destructive) {
                        Task { await remove(bookmark) }
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
        }
    }

    /// 书签行没有封面图：放大起点取点按行的左侧一个 120×160 竖版矩形
    /// （与本地书签同一口径），上下钳在屏幕内。
    private func derivedCoverFrame(from row: CGRect) -> CGRect? {
        let screen = UIScreen.main.bounds
        let size = CGSize(width: 120, height: 160)
        let y = min(max(0, row.midY - size.height / 2), max(0, screen.height - size.height))
        return CGRect(x: row.minX, y: y, width: size.width, height: size.height)
    }

    private func bookmarkSourceFrame(_ bookmark: Bookmark) -> CGRect? {
        rowFrames[bookmark.id].flatMap { derivedCoverFrame(from: $0) }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        async let bookmarkList = client.bookmarks()
        async let shelf = client.bookshelf()
        // 两路请求各自容错：任一失败只提示该路，另一路拿到的数据照常展示。
        var messages: [String] = []
        do {
            bookmarks = try await bookmarkList
            recomputeGrouped()
        } catch {
            messages.append("书签加载失败：\(error.localizedDescription)")
        }
        do {
            let shelfBooks = try await shelf
            books = Dictionary(uniqueKeysWithValues: shelfBooks.map { ($0.bookUrl, $0) })
            recomputeGrouped()
        } catch {
            messages.append("书架加载失败：\(error.localizedDescription)")
        }
        self.error = messages.isEmpty ? nil : messages.joined(separator: "\n")
        loading = false
    }

    private func remove(_ bookmark: Bookmark) async {
        guard let client = session.client else { return }
        do {
            if let id = bookmark.bookmarkId {
                try await client.deleteBookmark(id: id)
            } else {
                try await client.deleteBookmark(bookUrl: bookmark.bookUrl, chapterIndex: bookmark.chapterIndex)
            }
            bookmarks.removeAll { $0.id == bookmark.id }
            recomputeGrouped()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
