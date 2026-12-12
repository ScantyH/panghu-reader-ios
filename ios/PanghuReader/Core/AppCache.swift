import Foundation
import WebKit

/// 全 App 可清理缓存的总量与上限管理。
///
/// 三分类（孤岛口径，组内保留胖虎细分）：
/// - 图片与请求：URLCache + 封面磁盘缓存 + 神评卡原图 + 请求层短缓存；
/// - 正文与互动：正文 / 段评·本章说 / 排版产物 / 目录·其它；
/// - 音频：已下载有声书集（可重新下载）；本地导入集是用户数据不计。
/// 自定义阅读背景、本地头像、本地书等用户数据不计入也不会被清除。
enum AppCache {
    struct Usage {
        var chapterBytes: Int64 = 0
        var commentBytes: Int64 = 0
        /// 图片与请求组总量（URLCache+封面+卡图+短缓存）。
        var imageBytes: Int64 = 0
        var otherBytes: Int64 = 0
        /// 1.9.144 B：排版产物（页范围+卡位图，子限 300MB）。
        var layoutBytes: Int64 = 0
        /// 已下载音频（本地导入不计）。
        var audioBytes: Int64 = 0
        // 图片与请求组细分（展示用，已含在 imageBytes 里）。
        var coverBytes: Int64 = 0
        var cardImageBytes: Int64 = 0
        var httpCacheBytes: Int64 = 0
        var urlCacheBytes: Int64 = 0

        var imageAndRequestBytes: Int64 { imageBytes }
        var textAndInteractionBytes: Int64 {
            chapterBytes + commentBytes + layoutBytes + otherBytes
        }
        var totalBytes: Int64 {
            textAndInteractionBytes + imageBytes + audioBytes
        }
    }

    enum Category: String, CaseIterable, Identifiable {
        case imageAndRequest
        case textAndInteraction
        case audio
        var id: String { rawValue }
        var title: String {
            switch self {
            case .imageAndRequest: return "图片与请求"
            case .textAndInteraction: return "正文与互动"
            case .audio: return "音频"
            }
        }
        func bytes(in usage: Usage) -> Int64 {
            switch self {
            case .imageAndRequest: return usage.imageAndRequestBytes
            case .textAndInteraction: return usage.textAndInteractionBytes
            case .audio: return usage.audioBytes
            }
        }
    }

    static let limitOptions = [500, 1024, 5120, 10240, 0]
    static let defaultLimitMB = 0 // 1.9.155：默认不限额，缓存永久有效，只由主人手动清除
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

    static func usage() async -> Usage {
        let classified = ReaderCache.classifiedBytes()
        let urlCache = max(0, Int64(URLCache.shared.currentDiskUsage))
        let cover = CoverCache.diskBytes()
        let http = await SourceHTTPCache.shared.currentBytes()
        let audio = await MainActor.run { AudiobookStore.shared.downloadedAudioBytes }
        return Usage(
            chapterBytes: classified.chapter,
            commentBytes: classified.dp + classified.comments,
            imageBytes: urlCache + cover + classified.cardImages + http,
            otherBytes: classified.toc + classified.other,
            layoutBytes: classified.layout,
            audioBytes: audio,
            coverBytes: cover,
            cardImageBytes: classified.cardImages,
            httpCacheBytes: http,
            urlCacheBytes: urlCache
        )
    }

    /// 按三分类单独清理，互不误伤；返回清除前该组大小。
    @discardableResult
    static func clearCategory(_ category: Category) async -> Int64 {
        let before = category.bytes(in: await usage())
        switch category {
        case .imageAndRequest:
            URLCache.shared.removeAllCachedResponses()
            _ = ReaderCache.clearAllCardImages()
            await SourceHTTPCache.shared.clear()
            await MainActor.run { CoverCache.shared.clearAll() }
            // 只清网页磁盘/内存缓存，不动 Cookie/登录态（旧 clearAll
            // 全清会把本地书源登录一起清掉，这里收窄）。
            await WKWebsiteDataStore.default().removeData(
                ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache],
                modifiedSince: .distantPast
            )
            resetReaderBytesCache()
        case .textAndInteraction:
            ReaderCache.clearTextAndInteraction()
            readerBytesStore.set(nil)
        case .audio:
            await MainActor.run { _ = AudiobookStore.shared.clearDownloadedAudio() }
        }
        markScanned(Date())
        return before
    }

    /// 只清排版产物（正文与互动组内的单独入口，可重算）。
    static func clearLayoutOnly() {
        ReaderCache.clearLayoutOnly()
        readerBytesStore.set(nil)
        markScanned(Date())
    }

    /// 清除本 App 的全部可清理缓存（三组全清），返回清除前的大小。
    /// 本地导入音频、本地书、自定义背景/头像等用户数据不删。
    @discardableResult
    static func clearAll() async -> Int64 {
        let before = await usage().totalBytes
        for category in Category.allCases {
            _ = await clearCategory(category)
        }
        readerBytesStore.set(nil)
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
    /// 上限只约束阅读缓存+URLCache：已下载音频是用户主动下载、封面有
    /// 自己的 LRU 上限，都不参与自动逐出（存储页手动清）。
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
