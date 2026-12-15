import CryptoKit
import Foundation
import UIKit

/// 排版产物包落盘缓存（1.9.144 B，全缓存章预排版）。
/// 旧版只存页范围且只留 80 条，千章缓存时绝大多数章排版被删、翻回
/// 现算；现产物包 = 页范围 + 排版指纹（layoutKey 全量）+ paragraphMap
/// + 归属 bookUrl，与 ChapterPack 同生命周期；卡片合成位图（神评/
/// Top-3）另按 artKey 落盘 cards/ 子目录。容量按字节 LRU：排版产物
/// 子限 300MB，超限先逐产物（可重算）后逐数据（ReaderCache.evictOldest
/// 亦先逐本目录）。纳入 ReaderCache.files()/classifiedBytes() 统计，
/// 存储页可见、可清；clear(bookUrl:) 按快照 bookUrl 连带删该书产物。
/// 重启后按正文重建排版对象再套页边界，不重新跑分页。
enum CurlLayoutDiskCache {
    private struct PageRecord: Codable {
        let kind: String
        let glyphLocation: Int
        let glyphLength: Int
        let pageTop: Double
        let start: Int
        let paragraph: Int
        /// 页首段内偏移（旧快照无此字段，解码 nil 按 0，不升版）。
        var charOffset: Int?
    }

    private struct Snapshot: Codable {
        let version: Int
        let layoutKey: String
        let pages: [PageRecord]
        /// 1.9.144 B：归属书（清本书缓存连带删产物）；旧快照无此字段。
        var bookUrl: String?
        /// 1.9.144 B：paragraphMap 随产物包落盘。
        var paragraphMap: [Int]?
    }

    /// 排版产物子限 300MB（主人拍板）：页范围可忽略，卡位图是大头。
    static let byteLimit: Int64 = 300 * 1024 * 1024

    /// 当前阅读/预排的书：save 时写入快照归属。ReaderView 进章与
    /// 预排队列设置；单用户单阅读器，不串书（key 全量比对兜底）。
    private static let ownerLock = NSLock()
    private static var _ownerBookUrl: String?
    static var ownerBookUrl: String? {
        get { ownerLock.lock(); defer { ownerLock.unlock() }; return _ownerBookUrl }
        set { ownerLock.lock(); _ownerBookUrl = newValue; ownerLock.unlock() }
    }

    private static let queue = DispatchQueue(label: "com.panghu.reader.layout-disk-cache", qos: .utility)
    static var directory: URL? = {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("PanghuReader/ReaderLayoutCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static var cardDirectory: URL? {
        guard let directory else { return nil }
        let dir = directory.appendingPathComponent("cards", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func stableHash(_ value: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    /// 分页键里的正文哈希改用 SHA-256（RC-L3）。磁盘文件名仍用
    /// FNV-1a，文件名碰撞时快照内的 layoutKey 全量比对可兜底。
    static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 同步读页范围快照（读盘 + JSON 解码在调用线程执行）。
    /// 阶段2：后台排版路径在 CurlLayoutExecutor 队列上调用，
    /// 不占主线程；仅同步兜底 layout() 仍在主线程调用。
    static func pages(for layoutKey: String) -> [CurlPage]? {
        guard let directory else { return nil }
        let file = directory.appendingPathComponent(stableHash(layoutKey) + ".json")
        guard let data = try? Data(contentsOf: file),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 2,
              snapshot.layoutKey == layoutKey else { return nil }
        queue.async {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: file.path
            )
        }
        return snapshot.pages.map {
            CurlPage(
                kind: .text,
                glyphRange: NSRange(location: $0.glyphLocation, length: $0.glyphLength),
                pageTop: CGFloat($0.pageTop),
                start: $0.start,
                paragraph: $0.paragraph,
                charOffset: $0.charOffset ?? 0
            )
        }
    }

    /// 落盘页范围快照：阶段2 起快照组装与 JSON 编码也移入
    /// 后台队列，调用线程（主线程兜底或排版执行器）只入队，
    /// 不做编码。ownerBookUrl 在入队时读（锁保护），归属
    /// 口径与旧版一致。
    static func save(pages: [CurlPage], layoutKey: String, paragraphMap: [Int] = []) {
        guard let directory else { return }
        let file = directory.appendingPathComponent(stableHash(layoutKey) + ".json")
        let bookUrl = ownerBookUrl
        queue.async {
            let snapshot = Snapshot(
                version: 2,
                layoutKey: layoutKey,
                pages: pages.map {
                    PageRecord(
                        kind: "text",
                        glyphLocation: $0.glyphRange.location,
                        glyphLength: $0.glyphRange.length,
                        pageTop: Double($0.pageTop),
                        start: $0.start,
                        paragraph: $0.paragraph,
                        charOffset: $0.charOffset
                    )
                },
                bookUrl: bookUrl,
                paragraphMap: paragraphMap.isEmpty ? nil : paragraphMap
            )
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: file, options: .atomic)
            pruneToByteLimit()
        }
    }

    /// 等待已入队的异步落盘全部完成（串行队列屏障）。
    /// 预排验收用：等完再核对快照在不在盘上，落盘失败
    /// 不再被 try? 吞掉冒充完成。
    static func waitForPendingSaves() {
        queue.sync {}
    }

    /// 盘上是否有该 layoutKey 的有效快照（全量 key 比对）。
    static func hasSnapshot(layoutKey: String) -> Bool {
        pages(for: layoutKey) != nil
    }

    /// 同步落盘并回传成败（内存命中但盘上无快照时补写，
    /// 或异步落盘失败后重试一次）。
    @discardableResult
    static func saveAndWait(pages: [CurlPage], layoutKey: String,
                            paragraphMap: [Int] = []) -> Bool {
        guard let directory else { return false }
        let file = directory.appendingPathComponent(stableHash(layoutKey) + ".json")
        let bookUrl = ownerBookUrl
        return queue.sync {
            let snapshot = Snapshot(
                version: 2,
                layoutKey: layoutKey,
                pages: pages.map {
                    PageRecord(
                        kind: "text",
                        glyphLocation: $0.glyphRange.location,
                        glyphLength: $0.glyphRange.length,
                        pageTop: Double($0.pageTop),
                        start: $0.start,
                        paragraph: $0.paragraph
                    )
                },
                bookUrl: bookUrl,
                paragraphMap: paragraphMap.isEmpty ? nil : paragraphMap
            )
            guard let data = try? JSONEncoder().encode(snapshot) else {
                return false
            }
            do {
                try data.write(to: file, options: .atomic)
            } catch {
                return false
            }
            pruneToByteLimit()
            return true
        }
    }

    // MARK: - 卡片合成位图落盘（神评/Top-3，artKey 寻址）

    /// 卡位图内存层（目标2）：后台预渲/落盘读出的卡图先入内存，
    /// ReaderView.renderArtImage 查盘前先经 cardImage 命中这里，
    /// 主线程零 PNG 解码、零 ImageRenderer。NSCache 线程安全，
    /// 后台渲卡线程与主线程可并发读写；上限 64MB/256 张，
    /// 系统内存压力时自动逐出（盘上还有一份，可再读回）。
    private static let cardMemoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 256
        return cache
    }()

    private static func cardMemoryKey(_ key: String, scale: CGFloat) -> NSString {
        // artKey 本身已含屏幕 scale，这里再拼一份防不同 scale
        // 调用方串图（后台预渲与主线程查图 scale 必须一致才命中）。
        "\(key)|\(scale)" as NSString
    }

    private static func cardCost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        return Int(image.size.width * image.scale
            * image.size.height * image.scale * 4)
    }

    private static func cardFile(forKey key: String) -> URL? {
        cardDirectory?.appendingPathComponent(sha256Hex(key) + ".png")
    }

    /// 只查内存层（主线程贴图前 peek 用）：命中零解码，
    /// 未命中返回 nil 也不读盘——盘上 PNG 解码留给后台
    /// 预渲队列，主线程绝不为一张卡同步解码。
    static func memoryCardImage(forKey key: String, scale: CGFloat) -> UIImage? {
        cardMemoryCache.object(forKey: cardMemoryKey(key, scale: scale))
    }

    /// 同步读卡位图（翻章/预排命中即用，不现渲 ImageRenderer）。
    /// 先查内存层（后台预渲已填好时主线程零解码），未命中再读盘
    /// 解码并回填内存。scale：后台调用传主线程快照的屏幕 scale，
    /// 不读 UIScreen.main；nil 时读当前屏幕（主线程调用方旧口径）。
    static func cardImage(forKey key: String, scale: CGFloat? = nil) -> UIImage? {
        let resolvedScale = scale ?? UIScreen.main.scale
        if let cached = cardMemoryCache.object(
            forKey: cardMemoryKey(key, scale: resolvedScale)
        ) {
            return cached
        }
        guard let file = cardFile(forKey: key),
              let data = try? Data(contentsOf: file),
              let image = UIImage(data: data, scale: resolvedScale) else { return nil }
        cardMemoryCache.setObject(
            image, forKey: cardMemoryKey(key, scale: resolvedScale),
            cost: cardCost(of: image)
        )
        queue.async {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: file.path
            )
        }
        return image
    }

    /// 落盘卡位图：先同步入内存层（setObject 便宜，后台渲完立刻
    /// 可被主线程命中），PNG 编码仍移入后台队列，调用线程只入队
    /// （旧版 pngData 在调用线程同步编码，占主线程）。
    static func saveCardImage(_ image: UIImage, forKey key: String) {
        cardMemoryCache.setObject(
            image, forKey: cardMemoryKey(key, scale: image.scale),
            cost: cardCost(of: image)
        )
        guard let file = cardFile(forKey: key) else { return }
        queue.async {
            guard let data = image.pngData() else { return }
            try? data.write(to: file, options: .atomic)
            pruneToByteLimit()
        }
    }

    // MARK: - 容量 / 统计 / 清理

    /// 产物目录全部文件（页范围快照 + 卡位图），供 ReaderCache 统计。
    static func allFiles() -> [(url: URL, size: Int64, modified: Date)] {
        guard let directory else { return [] }
        var result: [(URL, Int64, Date)] = []
        for dir in [directory, cardDirectory].compactMap({ $0 }) {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in urls {
                guard let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey]
                ), let size = values.fileSize else { continue }
                result.append((url, Int64(size), values.contentModificationDate ?? .distantPast))
            }
        }
        return result
    }

    static func totalBytes() -> Int64 {
        allFiles().reduce(0) { $0 + $1.size }
    }

    /// 按字节 LRU 逐出到子限内（废弃旧 80 条 prune）。
    private static func pruneToByteLimit() {
        var files = allFiles().sorted { $0.modified < $1.modified }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        while total > byteLimit, let oldest = files.first {
            files.removeFirst()
            if (try? FileManager.default.removeItem(at: oldest.url)) != nil {
                total -= oldest.size
            }
        }
    }

    /// 超限逐出指定字节（ReaderCache.evictOldest 先逐产物后逐数据）。
    @discardableResult
    static func evictOldest(bytes target: Int64) -> Int64 {
        guard target > 0 else { return 0 }
        var freed: Int64 = 0
        for info in allFiles().sorted(by: { $0.modified < $1.modified }) {
            guard freed < target else { break }
            if (try? FileManager.default.removeItem(at: info.url)) != nil {
                freed += info.size
            }
        }
        return freed
    }

    /// 清某本书的排版产物（按快照 bookUrl 认领；卡位图按 artKey
    /// 内容寻址跨章共享，不连带删，靠 LRU/全清回收）。
    static func clear(bookUrl: String) {
        guard let directory else { return }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
                  snapshot.bookUrl == bookUrl else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func clearAll() {
        cardMemoryCache.removeAllObjects()
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}
