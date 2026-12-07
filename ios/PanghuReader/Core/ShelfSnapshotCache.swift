import Foundation

/// 书架快照 + 封面图片缓存：先出缓存，再后台刷新；图片用 URLCache/NSCache。
enum ShelfSnapshotCache {
    private static let folderName = "ShelfCache"

    private static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let url = base.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func fileURL(_ key: String) -> URL {
        let safe = Data(key.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return root.appendingPathComponent(safe + ".json")
    }

    static func load(key: String) -> (books: [Book], groups: [BookGroup])? {
        guard let data = try? Data(contentsOf: fileURL(key)) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data).value
    }

    /// 最近一次写快照用的 key：BookshelfView.init 在 session 尚未注入时
    /// 靠它找回快照做首帧初始值（PF-11）。
    private static let lastKeyDefaultsKey = "shelf.snapshot.lastKey"

    static func save(books: [Book], groups: [BookGroup], key: String) {
        let snapshot = Snapshot(books: books, groups: groups)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL(key), options: .atomic)
        UserDefaults.standard.set(key, forKey: lastKeyDefaultsKey)
    }

    /// PF-11：快照写盘移到后台串行队列（编码 + 写盘不再占主线程）。
    /// App 被杀时最多丢最后一次快照，下次启动多一次网络加载，无数据风险。
    static func saveInBackground(books: [Book], groups: [BookGroup], key: String) {
        Task.detached(priority: .utility) {
            save(books: books, groups: groups, key: key)
        }
    }

    /// 最近一次快照（不依赖 session，init 时就能读）。
    static func loadLatest() -> (books: [Book], groups: [BookGroup])? {
        guard let key = UserDefaults.standard.string(forKey: lastKeyDefaultsKey),
              !key.isEmpty else { return nil }
        return load(key: key)
    }

    private struct Snapshot: Codable {
        let books: [Book]
        let groups: [BookGroup]
        var value: (books: [Book], groups: [BookGroup]) { (books, groups) }
    }
}
