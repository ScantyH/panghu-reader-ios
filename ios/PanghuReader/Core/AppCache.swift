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

        var totalBytes: Int64 {
            chapterBytes + commentBytes + imageBytes + otherBytes
        }
    }

    static let limitOptions = [100, 300, 500, 1024, 0]
    static let defaultLimitMB = 500
    private static var lastEnforced = Date.distantPast

    /// 缓存大小限制，单位 MB；0 表示无限制。
    static var limitMB: Int {
        get {
            if let value = UserDefaults.standard.object(forKey: "cache.limitMB") as? Int {
                return value
            }
            return defaultLimitMB
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "cache.limitMB")
            enforceLimit()
        }
    }

    static func usage() -> Usage {
        let classified = ReaderCache.classifiedBytes()
        return Usage(
            chapterBytes: classified.chapter,
            commentBytes: classified.dp + classified.comments,
            imageBytes: max(0, Int64(URLCache.shared.currentDiskUsage)),
            otherBytes: classified.toc + classified.other
        )
    }

    /// 清除本 App 的全部可清理缓存，返回清除前的大小。
    @discardableResult
    static func clearAll() -> Int64 {
        let before = usage().totalBytes
        ReaderCache.clear()
        URLCache.shared.removeAllCachedResponses()
        WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast
        ) {}
        return before
    }

    /// 保存缓存后调用（带节流，避免每写一个文件都全量扫描）。
    static func enforceLimitIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastEnforced) > 3 else { return }
        lastEnforced = now
        enforceLimit()
    }

    /// 超过上限时：先按修改时间删最旧的阅读缓存，再清图片/网络缓存，最后继续删阅读缓存。
    static func enforceLimit() {
        let limit = Int64(limitMB) * 1024 * 1024
        guard limit > 0 else { return }
        var total = ReaderCache.readerBytes() + Int64(URLCache.shared.currentDiskUsage)
        guard total > limit else { return }

        total -= ReaderCache.evictOldest(bytes: total - limit)

        if total > limit {
            URLCache.shared.removeAllCachedResponses()
            total = ReaderCache.readerBytes()
        }

        if total > limit {
            ReaderCache.evictOldest(bytes: total - limit)
        }
    }
}
