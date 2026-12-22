import SwiftUI
import UIKit

struct LocalAllBookmarksView: View {
    @ObservedObject private var store = LocalBookmarksStore.shared
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var shelf = LocalSourceShelf.shared
    @State private var opening: LocalBookmark?
    /// 1.9.92：书签行没有封面图，放大从点按的行起跳——行屏幕坐标（按书签 id 记）。
    @State private var rowFrames: [String: CGRect] = [:]

    private var sorted: [LocalBookmark] {
        store.bookmarks.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        List {
            if sorted.isEmpty {
                Text("还没有书签").foregroundStyle(.secondary)
            }
            ForEach(sorted) { bookmark in
                Button {
                    // 1.9.142：封面放大打开（起点取行左侧推算矩形）。
                    let url = bookmarkCoverURL(bookmark.bookID)
                    CoverZoomOverlay.shared.open(CoverZoomRequest(
                        key: bookmark.bookID, title: bookTitle(bookmark.bookID),
                        coverURL: url,
                        image: url.flatMap { CoverCache.shared.cached($0) },
                        sourceFrame: bookmarkSourceFrame(bookmark), cornerRadius: 8
                    )) { opening = bookmark }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(bookTitle(bookmark.bookID))
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text("第 \(bookmark.chapterIndex + 1) 章 · \(bookmark.chapterTitle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !bookmark.excerpt.isEmpty {
                            Text(bookmark.excerpt)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                        rowFrames[bookmark.id] = $0
                        if let frame = bookmarkSourceFrame(bookmark) {
                            CoverFrameRegistry.shared.register(
                                key: bookmark.bookID, frame: frame, cornerRadius: 8)
                        }
                    }
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button(role: .destructive) {
                        store.remove(bookmark)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("书签管理")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $opening) { bookmark in
            // 1.9.91：书签进阅读器也走 BookOpeningView + 关上滑，与其他入口同一套转场。
            // 1.9.92：行里没有封面图，放大从点按的行起跳（行左侧一个 120×160
            // 竖版矩形当封面起点，与书架封面同尺寸），封面图同步取内存缓存。
            BookOpeningView(
                coverURL: bookmarkCoverURL(bookmark.bookID),
                title: bookTitle(bookmark.bookID),
                key: bookmark.bookID,
                sourceFrame: bookmarkSourceFrame(bookmark),
                coverImage: bookmarkCoverURL(bookmark.bookID).flatMap { CoverCache.shared.cached($0) },
                cornerRadius: 8
            ) {
                if let book = library.book(byID: bookmark.bookID) {
                    // PF-10：目录里的章节只有标题，段落定位用的正文按书懒加载。
                    let chapters = library.fullChapters(for: book.id)
                    let chapter = chapters.indices.contains(bookmark.chapterIndex)
                        ? chapters[bookmark.chapterIndex]
                        : nil
                    ReaderView(
                        localFileBook: book,
                        startChapter: bookmark.chapterIndex,
                        startPosition: LocalFileReaderDataProvider.characterOffset(
                            forParagraph: bookmark.paragraph,
                            in: chapter?.content ?? ""
                        )
                    )
                } else if let sourceBook = shelf.books.first(where: { $0.bookUrl == bookmark.bookID }) {
                    AdaptiveLocalReader(localBook: sourceBook.searchBook, startChapter: bookmark.chapterIndex)
                } else {
                    Text("这本书已不在本地书架")
                }
            }
        }
        // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
        .transaction { $0.disablesAnimations = true }
    }

    private func bookmarkCoverURL(_ id: String) -> URL? {
        if let book = library.book(byID: id) { return library.coverURL(for: book) }
        if let sourceBook = shelf.book(byUrl: id) { return shelf.coverURL(for: sourceBook) }
        return nil
    }

    /// 书签行没有封面图：放大起点取点按行的左侧一个 120×160 竖版矩形
    /// （与书架封面同尺寸），上下钳在屏幕内。行本身没有封面可对准，
    /// 这是近似值——起点在点按的行上，比屏幕中心起跳准。
    private func bookmarkSourceFrame(_ bookmark: LocalBookmark) -> CGRect? {
        guard let row = rowFrames[bookmark.id] else { return nil }
        let screen = UIScreen.main.bounds
        let size = CGSize(width: 120, height: 160)
        let y = min(max(0, row.midY - size.height / 2), max(0, screen.height - size.height))
        return CGRect(x: row.minX, y: y, width: size.width, height: size.height)
    }

    private func bookTitle(_ id: String) -> String {
        if let book = library.book(byID: id) { return book.title }
        if let sourceBook = shelf.book(byUrl: id) { return sourceBook.name }
        return "已删除的书"
    }
}
