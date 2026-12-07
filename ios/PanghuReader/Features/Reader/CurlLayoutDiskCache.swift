import CryptoKit
import Foundation

/// 分页边界落盘缓存。只存页范围，不存 NSLayoutManager；
/// 重启后按正文重建排版对象，再套用这些页边界，不重新跑分页。
enum CurlLayoutDiskCache {
    private struct PageRecord: Codable {
        let kind: String
        let glyphLocation: Int
        let glyphLength: Int
        let pageTop: Double
        let start: Int
        let paragraph: Int
    }

    private struct Snapshot: Codable {
        let version: Int
        let layoutKey: String
        let pages: [PageRecord]
    }

    private static let queue = DispatchQueue(label: "com.panghu.reader.layout-disk-cache", qos: .utility)
    private static let lock = NSLock()
    private static var directory: URL? = {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("PanghuReader/ReaderLayoutCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func stableHash(_ value: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    /// 分页键里的正文哈希：64 位 FNV-1a 理论碰撞会取到另一章的分页，
    /// 改用 SHA-256（RC-L3）。磁盘文件名仍用 FNV-1a，文件名碰撞时
    /// 快照内的 layoutKey 全量比对可兜底。
    static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func pages(for layoutKey: String) -> [CurlPage]? {
        guard let directory else { return nil }
        let file = directory.appendingPathComponent(stableHash(layoutKey) + ".json")
        guard let data = try? Data(contentsOf: file),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1,
              snapshot.layoutKey == layoutKey else { return nil }
        return snapshot.pages.map {
            CurlPage(
                kind: $0.kind == "comments" ? .comments : .text,
                glyphRange: NSRange(location: $0.glyphLocation, length: $0.glyphLength),
                pageTop: CGFloat($0.pageTop),
                start: $0.start,
                paragraph: $0.paragraph
            )
        }
    }

    static func save(pages: [CurlPage], layoutKey: String) {
        guard let directory else { return }
        let snapshot = Snapshot(
            version: 1,
            layoutKey: layoutKey,
            pages: pages.map {
                PageRecord(
                    kind: $0.kind == .comments ? "comments" : "text",
                    glyphLocation: $0.glyphRange.location,
                    glyphLength: $0.glyphRange.length,
                    pageTop: Double($0.pageTop),
                    start: $0.start,
                    paragraph: $0.paragraph
                )
            }
        )
        let file = directory.appendingPathComponent(stableHash(layoutKey) + ".json")
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        queue.async {
            try? data.write(to: file, options: .atomic)
            prune(directory: directory)
        }
    }

    private static func prune(directory: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }
        let sorted = files.sorted {
            let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return l > r
        }
        for old in sorted.dropFirst(80) {
            try? FileManager.default.removeItem(at: old)
        }
    }
}
