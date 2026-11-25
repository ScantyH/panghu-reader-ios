import Foundation

struct LocalBookmark: Codable, Identifiable, Hashable {
    let id: String
    let bookID: String
    let chapterIndex: Int
    let chapterTitle: String
    let paragraph: Int
    let excerpt: String
    let createdAt: Double
}

@MainActor
final class LocalBookmarksStore: ObservableObject {
    static let shared = LocalBookmarksStore()

    @Published private(set) var bookmarks: [LocalBookmark] = []

    private let key = "local.bookmarks"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([LocalBookmark].self, from: data) {
            bookmarks = list
        }
    }

    func forBook(_ bookID: String) -> [LocalBookmark] {
        bookmarks.filter { $0.bookID == bookID }.sorted { $0.createdAt > $1.createdAt }
    }

    func isBookmarked(bookID: String, chapterIndex: Int, paragraph: Int) -> Bool {
        bookmarks.contains {
            $0.bookID == bookID && $0.chapterIndex == chapterIndex && $0.paragraph == paragraph
        }
    }

    func add(_ bookmark: LocalBookmark) {
        bookmarks.removeAll {
            $0.bookID == bookmark.bookID
                && $0.chapterIndex == bookmark.chapterIndex
                && $0.paragraph == bookmark.paragraph
        }
        bookmarks.insert(bookmark, at: 0)
        save()
    }

    func remove(_ bookmark: LocalBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        save()
    }

    func replaceAll(_ list: [LocalBookmark]) {
        bookmarks = list
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(bookmarks) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
