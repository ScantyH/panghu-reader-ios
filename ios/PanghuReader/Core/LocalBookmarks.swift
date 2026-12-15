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

    @Published private(set) var bookmarks: [LocalBookmark] = [] {
        didSet { byBookCache = nil }
    }

    /// PF-41：bookID -> 书签的懒建字典，forBook/isBookmarked 不再每次全量 filter。
    private var byBookCache: [String: [LocalBookmark]]?

    private let key = "local.bookmarks"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([LocalBookmark].self, from: data) {
            bookmarks = list
        }
    }

    private func groupedByBook() -> [String: [LocalBookmark]] {
        if let cached = byBookCache { return cached }
        var map: [String: [LocalBookmark]] = [:]
        for mark in bookmarks {
            map[mark.bookID, default: []].append(mark)
        }
        for key in map.keys {
            map[key]?.sort { $0.createdAt > $1.createdAt }
        }
        byBookCache = map
        return map
    }

    func forBook(_ bookID: String) -> [LocalBookmark] {
        groupedByBook()[bookID] ?? []
    }

    func isBookmarked(bookID: String, chapterIndex: Int, paragraph: Int) -> Bool {
        (groupedByBook()[bookID] ?? []).contains {
            $0.chapterIndex == chapterIndex && $0.paragraph == paragraph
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

    /// 换源：书签 bookID 从旧 bookUrl 改键到新 bookUrl，不成孤儿。
    func rekey(from oldBookID: String, to newBookID: String) {
        guard oldBookID != newBookID else { return }
        var changed = false
        bookmarks = bookmarks.map { mark in
            guard mark.bookID == oldBookID else { return mark }
            changed = true
            return LocalBookmark(
                id: mark.id, bookID: newBookID,
                chapterIndex: mark.chapterIndex, chapterTitle: mark.chapterTitle,
                paragraph: mark.paragraph, excerpt: mark.excerpt,
                createdAt: mark.createdAt)
        }
        if changed { save() }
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
