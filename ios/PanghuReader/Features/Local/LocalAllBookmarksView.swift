import SwiftUI

struct LocalAllBookmarksView: View {
    @ObservedObject private var store = LocalBookmarksStore.shared
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var shelf = LocalSourceShelf.shared
    @State private var opening: LocalBookmark?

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
                    opening = bookmark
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
        .navigationTitle("书签")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $opening) { bookmark in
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
                ReaderView(localBook: sourceBook.searchBook, startChapter: bookmark.chapterIndex)
            } else {
                Text("这本书已不在本地书架")
            }
        }
    }

    private func bookTitle(_ id: String) -> String {
        if let book = library.book(byID: id) { return book.title }
        if let sourceBook = shelf.book(byUrl: id) { return sourceBook.name }
        return "已删除的书"
    }
}
