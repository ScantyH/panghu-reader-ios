import Foundation

/// 把本地书库适配成后端书架使用的 `Book` / `BookGroup`。
///
/// 目标只有一个：书架、书籍与分组、章节缓存、统计这些页面不再区分
/// “后端模式 / 本地模式”，同一份 SwiftUI 代码吃同一种数据。
struct LocalShelfSnapshot {
    var books: [Book] = []
    var groups: [BookGroup] = []
    /// bookUrl -> 本地导入书，读取正文、封面、进度时用。
    var lookup: [String: LocalBook] = [:]
    /// bookUrl -> 书源网络书（本地模式搜索后加入书架的书）。
    var sources: [String: LocalSourceBook] = [:]
}

@MainActor
enum ShelfBridge {
    /// 本地书在统一书架里的地址前缀。
    static let prefix = "local://"

    static func url(for book: LocalBook) -> String { prefix + book.id }

    static func snapshot() -> LocalShelfSnapshot {
        let library = LocalLibrary.shared
        var snapshot = LocalShelfSnapshot()
        var groupIdByName: [String: Int] = [:]
        for (offset, name) in library.groups.enumerated() {
            groupIdByName[name] = offset + 1
            snapshot.groups.append(BookGroup(groupId: offset + 1, groupName: name))
        }
        for local in library.books {
            let book = book(from: local, groupIdByName: groupIdByName)
            snapshot.books.append(book)
            snapshot.lookup[book.bookUrl] = local
        }
        for source in LocalSourceShelf.shared.books {
            let book = book(from: source, groupIdByName: groupIdByName)
            snapshot.books.append(book)
            snapshot.sources[book.bookUrl] = source
        }
        return snapshot
    }

    /// 书源网络书 -> 统一书架条目。bookUrl 保持书源原始地址，章节缓存直接复用同一把 key。
    static func book(from source: LocalSourceBook, groupIdByName: [String: Int]) -> Book {
        let total = source.chapterCount
        let index = total > 0 ? min(max(0, source.progressIndex), total - 1) : max(0, source.progressIndex)
        let readAt = source.lastReadAt ?? source.createdAt
        return Book(
            bookUrl: source.bookUrl,
            name: source.name,
            author: source.author.isEmpty ? source.sourceName : source.author,
            kind: source.kind,
            intro: source.intro,
            coverUrl: source.coverUrl,
            customCoverUrl: "",
            origin: source.sourceID,
            originName: source.sourceName,
            tocUrl: source.tocUrl,
            group: groupIdByName[source.group ?? ""] ?? 0,
            totalChapterNum: total,
            durChapterIndex: index,
            durChapterPos: source.progressParagraph ?? 0,
            durChapterTime: Int(readAt * 1000),
            durChapterTitle: source.progressTitle,
            latestChapterTitle: source.lastChapter,
            hasUpdate: false,
            newChapterCount: 0
        )
    }

    static func book(from local: LocalBook, groupIdByName: [String: Int]) -> Book {
        let total = local.chapters.count
        let index = min(max(0, local.progressIndex), max(0, total - 1))
        let title = local.chapters.indices.contains(index) ? local.chapters[index].title : ""
        let readAt = local.lastReadAt ?? local.createdAt
        return Book(
            bookUrl: url(for: local),
            name: local.title,
            author: local.author.isEmpty ? "本地书籍" : local.author,
            kind: "本地",
            intro: local.intro,
            coverUrl: "",
            customCoverUrl: "",
            origin: url(for: local),
            originName: "本地书库",
            tocUrl: "",
            group: groupIdByName[local.group ?? ""] ?? 0,
            totalChapterNum: total,
            durChapterIndex: index,
            durChapterPos: local.progressChars,
            durChapterTime: Int(readAt * 1000),
            durChapterTitle: title,
            latestChapterTitle: local.chapters.last?.title ?? "",
            hasUpdate: false,
            newChapterCount: 0
        )
    }

    static func localBook(for bookUrl: String) -> LocalBook? {
        guard bookUrl.hasPrefix(prefix) else { return nil }
        let id = String(bookUrl.dropFirst(prefix.count))
        // PF-41：LocalLibrary 的 book(byID:) 是懒建字典，不再线性扫全库。
        return LocalLibrary.shared.book(byID: id)
    }

    static func sourceBook(for bookUrl: String) -> LocalSourceBook? {
        LocalSourceShelf.shared.book(byUrl: bookUrl)
    }

    static func coverURL(for bookUrl: String) -> URL? {
        if let local = localBook(for: bookUrl) {
            return LocalLibrary.shared.coverURL(for: local)
        }
        if let source = sourceBook(for: bookUrl) {
            return LocalSourceShelf.shared.coverURL(for: source)
        }
        return nil
    }

    static func groupName(for id: Int) -> String {
        guard id > 0 else { return "未分组" }
        if let name = LocalLibrary.shared.groups[safe: id - 1] { return name }
        return "未分组"
    }

    /// 本地分组名 -> 统一分组 id（1 起）。
    static func groupId(for name: String?) -> Int {
        let value = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return 0 }
        guard let index = LocalLibrary.shared.groups.firstIndex(of: value) else { return 0 }
        return index + 1
    }

    // MARK: - 后端分组顺序（本地顺序直接存在 LocalLibrary 里）

    static func orderScope(session: Session) -> String {
        if session.localMode { return "local" }
        return (session.instance.isEmpty ? "server" : session.instance) + "|" + session.username
    }

    static func orderedGroups(_ groups: [BookGroup], scope: String, local: Bool) -> [BookGroup] {
        if local { return groups }
        let saved = GroupOrderStore.load(scope: scope)
        guard !saved.isEmpty else { return groups }
        var remaining = groups
        var result: [BookGroup] = []
        for id in saved {
            if let index = remaining.firstIndex(where: { $0.groupId == id }) {
                result.append(remaining.remove(at: index))
            }
        }
        result.append(contentsOf: remaining)
        return result
    }

    static func saveGroupOrder(_ groups: [BookGroup], scope: String, local: Bool) {
        if local {
            LocalLibrary.shared.setGroupOrder(groups.map(\.groupName))
        } else {
            GroupOrderStore.save(groups.map(\.groupId), scope: scope)
        }
    }
}

/// 后端模式下“调整分组顺序”需要本地持久化（服务端没有排序字段）。
enum GroupOrderStore {
    private static func key(_ scope: String) -> String { "shelf.groupOrder." + scope }

    static func load(scope: String) -> [Int] {
        let raw = UserDefaults.standard.string(forKey: key(scope)) ?? ""
        return raw.split(separator: ",").compactMap { Int($0) }
    }

    static func save(_ order: [Int], scope: String) {
        UserDefaults.standard.set(order.map(String.init).joined(separator: ","), forKey: key(scope))
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
