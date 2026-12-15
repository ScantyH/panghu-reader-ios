import Foundation
import SwiftUI
import UIKit

/// 本地模式下通过书源搜索到的网络书。
///
/// 以前这些书只能“搜完就读”，关掉就丢；现在点了结果就自动进书架，
/// 分组、阅读进度、封面都保存在本机，书架 / 书籍与分组 / 章节缓存都能看到。
struct LocalSourceBook: Codable, Identifiable, Hashable {
    var name: String
    var author: String
    var bookUrl: String
    var tocUrl: String
    var coverUrl: String
    var intro: String
    var kind: String
    var lastChapter: String
    var sourceID: String
    var sourceName: String
    var referer: String
    var mediaType: Int
    var group: String? = nil
    var progressIndex: Int = 0
    var progressTitle: String = ""
    var chapterCount: Int = 0
    var createdAt: Double = 0
    var lastReadAt: Double? = nil
    var progressParagraph: Int? = nil
    var coverFile: String? = nil

    var id: String { sourceID + "|" + bookUrl }

    var groupName: String { (group?.isEmpty == false) ? group! : "未分组" }

    var readingProgress: Double {
        guard chapterCount > 0 else { return 0 }
        return min(1, (Double(progressIndex) + 0.02) / Double(chapterCount))
    }

    /// 还原成书源阅读器认识的结构，可直接打开阅读。
    var searchBook: OfflineSearchBook {
        OfflineSearchBook(
            name: name,
            author: author,
            bookUrl: bookUrl,
            tocUrl: tocUrl,
            coverUrl: coverUrl,
            intro: intro,
            kind: kind,
            lastChapter: lastChapter,
            sourceID: sourceID,
            sourceName: sourceName,
            referer: referer,
            mediaType: mediaType
        )
    }
}

/// 书源书书架：独立的 library.json，不动本地导入书（LocalLibrary）的数据。
@MainActor
final class LocalSourceShelf: ObservableObject {
    static let shared = LocalSourceShelf()

    static let progressKeyPrefix = "offline.progress."

    @Published private(set) var books: [LocalSourceBook] = [] {
        didSet { byUrlCache = nil }
    }

    /// PF-41：bookUrl -> 书源书的懒建字典，随 books 变化失效。
    private var byUrlCache: [String: LocalSourceBook]?

    private let folderName = "LocalSourceShelf"

    private var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    private var libraryFile: URL { root.appendingPathComponent("library.json") }
    private var coversFolder: URL { root.appendingPathComponent("covers", isDirectory: true) }

    private init() {
        try? FileManager.default.createDirectory(at: coversFolder, withIntermediateDirectories: true)
        load()
        syncProgressFromReader()
    }

    // MARK: - 读写

    private func load() {
        guard let data = try? Data(contentsOf: libraryFile),
              let list = try? JSONDecoder().decode([LocalSourceBook].self, from: data) else { return }
        books = list
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(books) else { return }
        try? data.write(to: libraryFile, options: .atomic)
    }

    /// 老版本在阅读器里只写了 UserDefaults，这里把进度接管过来。
    private func syncProgressFromReader() {
        guard !books.isEmpty else { return }
        var changed = false
        for index in books.indices {
            let saved = UserDefaults.standard.integer(forKey: Self.progressKeyPrefix + books[index].bookUrl)
            if saved > books[index].progressIndex,
               books[index].chapterCount == 0 || saved < books[index].chapterCount {
                books[index].progressIndex = saved
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: - 查询

    func book(byUrl bookUrl: String) -> LocalSourceBook? {
        if byUrlCache == nil {
            byUrlCache = Dictionary(uniqueKeysWithValues: books.map { ($0.bookUrl, $0) })
        }
        return byUrlCache?[bookUrl]
    }

    func contains(_ bookUrl: String) -> Bool {
        book(byUrl: bookUrl) != nil
    }

    // MARK: - 加入 / 更新

    /// 加入书架；已存在则只刷新阅读时间。返回书架里的记录。
    @discardableResult
    func add(_ search: OfflineSearchBook) -> LocalSourceBook {
        if var existing = book(byUrl: search.bookUrl) {
            existing.lastReadAt = Date().timeIntervalSince1970
            if let position = books.firstIndex(where: { $0.bookUrl == search.bookUrl }) {
                books[position] = existing
            }
            save()
            return existing
        }
        let savedIndex = UserDefaults.standard.integer(forKey: Self.progressKeyPrefix + search.bookUrl)
        // 自动分组：新书按规则归组（只对新书；手动移组不受影响）。
        var group: String? = nil
        do {
            let subject = GroupRuleSubject(
                bookUrl: search.bookUrl,
                originName: search.sourceName,
                durChapterIndex: max(0, savedIndex),
                durChapterPos: 0,
                totalChapterNum: 0
            )
            group = ShelfGroupRuleStore.shared.targetGroupName(
                for: subject, groups: LocalLibrary.shared.groups, scope: "local")
        }
        let book = LocalSourceBook(
            name: search.name,
            author: search.author,
            bookUrl: search.bookUrl,
            tocUrl: search.tocUrl,
            coverUrl: search.coverUrl,
            intro: search.intro,
            kind: search.kind,
            lastChapter: search.lastChapter,
            sourceID: search.sourceID,
            sourceName: search.sourceName,
            referer: search.referer,
            mediaType: search.mediaType,
            group: group,
            progressIndex: max(0, savedIndex),
            progressTitle: "",
            chapterCount: 0,
            createdAt: Date().timeIntervalSince1970,
            lastReadAt: Date().timeIntervalSince1970,
            coverFile: nil
        )
        books.insert(book, at: 0)
        save()
        Task { await ensureCover(for: book) }
        return book
    }

    /// 换源替换：删旧 url 与新 url 两条记录（清历史重复），新记录
    /// 继承旧书分组/创建时间，进度用传入值，插回旧书位置。
    /// 返回书架里的新记录。
    @discardableResult
    func replace(oldBookUrl: String, with search: OfflineSearchBook,
                 progressIndex: Int, progressTitle: String,
                 progressParagraph: Int, chapterCount: Int) -> LocalSourceBook {
        let old = book(byUrl: oldBookUrl)
        let position = books.firstIndex { $0.bookUrl == oldBookUrl }
        books.removeAll { $0.bookUrl == oldBookUrl || $0.bookUrl == search.bookUrl }
        let book = LocalSourceBook(
            name: search.name,
            author: search.author,
            bookUrl: search.bookUrl,
            tocUrl: search.tocUrl,
            coverUrl: search.coverUrl,
            intro: search.intro,
            kind: search.kind,
            lastChapter: search.lastChapter,
            sourceID: search.sourceID,
            sourceName: search.sourceName,
            referer: search.referer,
            mediaType: search.mediaType,
            group: old?.group,
            progressIndex: max(0, progressIndex),
            progressTitle: progressTitle,
            chapterCount: chapterCount,
            createdAt: old?.createdAt ?? Date().timeIntervalSince1970,
            lastReadAt: Date().timeIntervalSince1970,
            progressParagraph: max(0, progressParagraph),
            coverFile: nil
        )
        books.insert(book, at: min(position ?? 0, books.count))
        save()
        Task { await ensureCover(for: book) }
        return book
    }

    func touch(_ bookUrl: String) {
        guard let position = books.firstIndex(where: { $0.bookUrl == bookUrl }) else { return }
        books[position].lastReadAt = Date().timeIntervalSince1970
        save()
    }

    func updateProgress(bookUrl: String, index: Int, title: String, chapterCount: Int, paragraph: Int = 0) {
        guard let position = books.firstIndex(where: { $0.bookUrl == bookUrl }) else { return }
        books[position].progressIndex = max(0, index)
        books[position].progressTitle = title
        books[position].progressParagraph = max(0, paragraph)
        if chapterCount > 0 { books[position].chapterCount = chapterCount }
        books[position].lastReadAt = Date().timeIntervalSince1970
        save()
    }

    /// 从书源 info 规则刷新书名/作者/简介/分类/封面/最新章。
    func updateInfo(bookUrl: String, name: String, author: String, intro: String, kind: String, coverUrl: String, lastChapter: String) {
        guard let index = books.firstIndex(where: { $0.bookUrl == bookUrl }) else { return }
        if !name.isEmpty { books[index].name = name }
        if !author.isEmpty { books[index].author = author }
        if !intro.isEmpty { books[index].intro = intro }
        if !kind.isEmpty { books[index].kind = kind }
        if !coverUrl.isEmpty {
            books[index].coverUrl = coverUrl
            books[index].coverFile = nil
        }
        if !lastChapter.isEmpty { books[index].lastChapter = lastChapter }
        save()
    }

    func setGroup(_ group: String?, for book: LocalSourceBook) {
        guard let position = books.firstIndex(where: { $0.bookUrl == book.bookUrl }) else { return }
        books[position].group = group
        save()
    }

    /// 删除分组时，把书源书也放回未分组。
    func clearGroup(_ name: String) {
        var changed = false
        for index in books.indices where books[index].group == name {
            books[index].group = nil
            changed = true
        }
        if changed { save() }
    }

    /// 重命名分组时同步书源书。
    func renameGroup(_ old: String, to new: String) {
        var changed = false
        for index in books.indices where books[index].group == old {
            books[index].group = new
            changed = true
        }
        if changed { save() }
    }

    func remove(_ book: LocalSourceBook) {
        if let cover = book.coverFile {
            try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent(cover))
        }
        books.removeAll { $0.bookUrl == book.bookUrl }
        save()
    }

    /// 书源被删除时，对应书也不再能读，直接从书架清掉。
    func removeBooks(ofSource sourceID: String) {
        let doomed = books.filter { $0.sourceID == sourceID }
        guard !doomed.isEmpty else { return }
        for book in doomed {
            if let cover = book.coverFile {
                try? FileManager.default.removeItem(at: coversFolder.appendingPathComponent(cover))
            }
        }
        books.removeAll { $0.sourceID == sourceID }
        save()
    }

    /// 从备份恢复：封面文件丢了就回落到网络封面。
    func restore(_ list: [LocalSourceBook]) {
        books = list.map { book in
            var copy = book
            if let name = copy.coverFile,
               !FileManager.default.fileExists(atPath: coversFolder.appendingPathComponent(name).path) {
                copy.coverFile = nil
            }
            return copy
        }
        save()
    }

    // MARK: - 封面

    func coverURL(for book: LocalSourceBook) -> URL? {
        if let name = book.coverFile {
            let url = coversFolder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        guard !book.coverUrl.isEmpty else { return nil }
        return URL(string: book.coverUrl)
    }

    func ensureCover(for book: LocalSourceBook) async {
        guard book.coverFile == nil, !book.coverUrl.isEmpty,
              let position = books.firstIndex(where: { $0.bookUrl == book.bookUrl }) else { return }
        guard let url = URL(string: book.coverUrl) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if !book.referer.isEmpty {
            request.setValue(book.referer, forHTTPHeaderField: "Referer")
        }
        guard let (data, _) = try? await SourceHTTP.fetch(request),
              UIImage(data: data) != nil else { return }
        let name = Self.safeFileName(book.bookUrl) + ".img"
        let target = coversFolder.appendingPathComponent(name)
        guard (try? data.write(to: target, options: .atomic)) != nil else { return }
        guard books.indices.contains(position), books[position].bookUrl == book.bookUrl else { return }
        books[position].coverFile = name
        save()
    }

    private static func safeFileName(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
    }
}
