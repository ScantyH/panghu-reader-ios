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

    static func save(books: [Book], groups: [BookGroup], key: String) {
        let snapshot = Snapshot(books: books, groups: groups)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL(key), options: .atomic)
    }

    private struct Snapshot: Codable {
        let books: [Book]
        let groups: [BookGroup]
        var value: (books: [Book], groups: [BookGroup]) { (books, groups) }
    }
}
