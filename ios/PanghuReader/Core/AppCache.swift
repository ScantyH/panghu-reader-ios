import Foundation
import WebKit

/// 全 App 可清理缓存的总量与上限管理。
///
/// 统计范围：阅读正文 / 段评标记 / 本章说评论 / 目录缓存 + URL 图片缓存。
/// 自定义阅读背景、本地头像等用户数据在 Application Support，不计入也不会被清除。
enum AppCache {
    struct Usage {
        var chapterBytes: Int64 = 0
        var commentBytes: Int64 = 0
        var imageBytes: Int64 = 0
        var otherBytes: Int64 = 0
        /// 1.9.144 B：排版产物（页范围+卡位图，子限 300MB）。
        var layoutBytes: Int64 = 0

        var totalBytes: Int64 {
            chapterBytes + commentBytes + imageBytes + otherBytes + layoutBytes
        }
    }

    static let limitOptions = [500, 1024, 5120, 10240, 0]
    static let defaultLimitMB = 1024
    /// 默认每 24 小时自动扫描一次缓存。
    static let scanInterval: TimeInterval = 24 * 60 * 60
    private static let scanTimestampKey = "cache.lastScanAt"

    /// 缓存大小限制，单位 MB；0 表示无限制。
    static var limitMB: Int {
        get {
            if let value = UserDefaults.standard.object(forKey: "cache.limitMB") as? Int,
               limitOptions.contains(value) {
                return value
            }
            return defaultLimitMB
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "cache.limitMB")
            enforceLimit()
            markScanned(Date())
        }
    }

    // MARK: - PF-26/42 总量增量维护
    //
    // 以前 enforceLimitIfNeeded 每次都要列目录算总量。改为：首次扫描一次
    // 缓存总量，之后 ReaderCache 每次写/删文件后报字节增量（见
    // noteReaderBytesChanged），enforceLimit 只读缓存值，不再列目录。

    private final class BytesStore: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: Int64?
        func get() -> Int64? {
            lock.lock(); defer { lock.unlock() }
            return cached
        }
        func set(_ value: Int64?) {
            lock.lock(); defer { lock.unlock() }
            cached = value
        }
        func add(_ delta: Int64) {
            lock.lock(); defer { lock.unlock() }
            guard let current = cached else { return }
            cached = max(0, current + delta)
        }
    }
    private static let readerBytesStore = BytesStore()

    /// ReaderCache 的缓存总量（缓存值）：首次扫描一次，之后增量维护。
    static func readerBytesCached() -> Int64 {
        if let value = readerBytesStore.get() { return value }
        let value = ReaderCache.readerBytes()
        readerBytesStore.set(value)
        return value
    }

    /// ReaderCache 写/删文件后调用（delta 可正可负）；缓存不存在时不记，
    /// 下次读取时全量扫描一次重建。
    static func noteReaderBytesChanged(by delta: Int64) {
        readerBytesStore.add(delta)
    }

    static func resetReaderBytesCache() {
        readerBytesStore.set(nil)
    }

    static var lastScanAt: Date? {
        let timestamp = UserDefaults.standard.double(forKey: scanTimestampKey)
        guard timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    private static func markScanned(_ date: Date) {
        UserDefaults.standard.set(date.timeIntervalSince1970, forKey: scanTimestampKey)
    }

    static func usage() -> Usage {
        let classified = ReaderCache.classifiedBytes()
        return Usage(
            chapterBytes: classified.chapter,
            commentBytes: classified.dp + classified.comments,
            imageBytes: max(0, Int64(URLCache.shared.currentDiskUsage)),
            otherBytes: classified.toc + classified.other,
            layoutBytes: classified.layout
        )
    }

    /// 清除本 App 的全部可清理缓存，返回清除前的大小。
    @discardableResult
    static func clearAll() -> Int64 {
        let before = usage().totalBytes
        ReaderCache.clear()
        readerBytesStore.set(0)
        URLCache.shared.removeAllCachedResponses()
        WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        ) {}
        markScanned(Date())
        return before
    }

    /// 启动、回前台、以及读写缓存后都可以调用；默认 24 小时内只真正扫描一次。
    static func enforceLimitIfNeeded(force: Bool = false) {
        let now = Date()
        if !force, let last = lastScanAt, now.timeIntervalSince(last) < scanInterval {
            return
        }
        enforceLimit()
        markScanned(now)
    }

    /// 超过上限时：先按修改时间删最旧的阅读缓存，再清图片/网络缓存，最后继续删阅读缓存。
    /// 总量用增量维护的缓存值，不再每次列目录（PF-26）；逐出量由 evictOldest
    /// 内部报回增量，缓存值始终与磁盘一致。
    static func enforceLimit() {
        let limit = Int64(limitMB) * 1024 * 1024
        guard limit > 0 else { return }
        var total = readerBytesCached() + Int64(URLCache.shared.currentDiskUsage)
        guard total > limit else { return }

        total -= ReaderCache.evictOldest(bytes: total - limit)

        if total > limit {
            URLCache.shared.removeAllCachedResponses()
            total = readerBytesCached()
        }

        if total > limit {
            ReaderCache.evictOldest(bytes: total - limit)
        }
    }
}
