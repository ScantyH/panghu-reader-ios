import Foundation

/// 发现页内容流缓存（1.9.99，第 13 条）：模板 ExploreCache 的同款思路，
/// 按胖虎自己的结构写——后端与本地两种模式共用同一份快照格式。
/// - key：模式 + 书源 URL + 分类 URL；TTL 30 分钟；
/// - 磁盘一份 JSON（Caches/ExploreFeedCache/v1.json），不走 UserDefaults；
/// - 另记每种模式上次可用的书源和每个源上次看的分类，下次冷加载先试它们，少探几个源。
enum ExploreFeedCache {
    static let ttl: TimeInterval = 30 * 60

    /// 两种模式统一的一本书：后端 ExploreBook 与本地 OfflineSearchBook 都能映进来，
    /// 详情页要的字段都在这里，不用再为缓存各写一套模型。
    struct FeedBook: Codable, Hashable {
        var name: String = ""
        var author: String = ""
        var bookUrl: String = ""
        var tocUrl: String = ""
        var coverUrl: String = ""
        var intro: String = ""
        var kind: String = ""
        var lastChapter: String = ""
        var sourceID: String = ""
        var sourceName: String = ""
        var referer: String = ""
        var mediaType: Int = 0
        var origin: String = ""
    }

    struct Kind: Codable, Hashable {
        var title: String = ""
        var url: String = ""
    }

    struct Snapshot: Codable {
        var mode: String = ""           // "backend" / "local"
        var sourceName: String = ""
        var sourceUrl: String = ""
        var kindTitle: String = ""
        var kindUrl: String = ""
        var kinds: [Kind] = []
        var books: [FeedBook] = []
        var fetchedAt: Date = .distantPast

        var isFresh: Bool { Date().timeIntervalSince(fetchedAt) < ttl }
    }

    struct Store: Codable {
        var snapshots: [String: Snapshot] = [:]
        var lastSourceUrlByMode: [String: String] = [:]
        var lastKindUrlBySource: [String: String] = [:]
    }

    private static var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return dir.appendingPathComponent("ExploreFeedCache/v1.json")
    }

    static func key(mode: String, sourceUrl: String, kindUrl: String) -> String {
        [mode, sourceUrl, kindUrl].joined(separator: "|")
    }

    static func sourceKey(mode: String, sourceUrl: String) -> String {
        [mode, sourceUrl].joined(separator: "|")
    }

    static func loadStore() -> Store {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let store = try? JSONDecoder().decode(Store.self, from: data) else { return Store() }
        return store
    }

    static func saveStore(_ store: Store) {
        guard let url = fileURL else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// 取某源某分类的新鲜快照；本地模式 kindUrl 为空。
    static func snapshot(mode: String, sourceUrl: String, kindUrl: String) -> Snapshot? {
        let snap = loadStore().snapshots[key(mode: mode, sourceUrl: sourceUrl, kindUrl: kindUrl)]
        return snap?.isFresh == true ? snap : nil
    }

    static func saveSnapshot(_ snapshot: Snapshot) {
        var store = loadStore()
        store.snapshots[key(mode: snapshot.mode, sourceUrl: snapshot.sourceUrl, kindUrl: snapshot.kindUrl)] = snapshot
        store.lastSourceUrlByMode[snapshot.mode] = snapshot.sourceUrl
        store.lastKindUrlBySource[sourceKey(mode: snapshot.mode, sourceUrl: snapshot.sourceUrl)] = snapshot.kindUrl
        saveStore(store)
    }

    static func lastSourceUrl(mode: String) -> String? {
        loadStore().lastSourceUrlByMode[mode]
    }

    static func lastKindUrl(mode: String, sourceUrl: String) -> String? {
        loadStore().lastKindUrlBySource[sourceKey(mode: mode, sourceUrl: sourceUrl)]
    }
}
