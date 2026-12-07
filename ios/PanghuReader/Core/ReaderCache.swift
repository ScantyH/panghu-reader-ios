import Foundation
import CryptoKit

/// 本地章节缓存：服务端缓存负责“书源不必重抓”，这里负责“断网也能继续读”。
/// 只缓存已经读过的章节，避免无谓占空间。
enum ReaderCache {
    /// 正文/目录缓存的有效期：超过 7 天视为过期，下次打开重新拉网络。
    /// 书源修订章节内容、纠错、重排后标题不变也可能换正文，没有 TTL 会永久读旧文。
    static let staleAfter: TimeInterval = 7 * 24 * 3600

    private static let folderName = "ReaderCache"

    private static var root: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    private static func hash(_ parts: [String]) -> String {
        let joined = parts.joined(separator: "|")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func file(_ parts: [String]) -> URL {
        root.appendingPathComponent(hash(parts) + ".json")
    }

    private static func ensureFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// PF-01：繁体等转换后文本单独的缓存 key，与简体原文严格隔离。
    /// convert 为空时 key 与原来完全一致，老缓存继续有效。
    private static func chapterParts(bookUrl: String, index: Int, convert: String) -> [String] {
        convert.isEmpty
            ? [bookUrl, "chapter", String(index)]
            : [bookUrl, "chapter", String(index), convert]
    }

    static func saveChapter(bookUrl: String, index: Int, title: String, text: String, convert: String = "") {
        ensureFolder()
        let payload: [String: Any] = [
            "bookUrl": bookUrl,
            "title": title,
            "text": text,
            "savedAt": Date().timeIntervalSince1970,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: file(chapterParts(bookUrl: bookUrl, index: index, convert: convert)), options: .atomic)
        AppCache.enforceLimitIfNeeded()
    }

    /// 本地书源的原始正文（含段评 `<img>` 等标记）。统一阅读器展示的是清洗后的正文，
    /// 但段评定位、图片地址仍需要原始内容，单独存一份避免被清洗后的缓存覆盖。
    static func saveRawChapter(bookUrl: String, index: Int, raw: String) {
        ensureFolder()
        let payload: [String: String] = ["bookUrl": bookUrl, "raw": raw]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: file([bookUrl, "raw", String(index)]), options: .atomic)
        AppCache.enforceLimitIfNeeded()
    }

    static func loadRawChapter(bookUrl: String, index: Int) -> String? {
        let target = file([bookUrl, "raw", String(index)])
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return nil }
        return object["raw"]
    }

    static func loadChapter(bookUrl: String, index: Int, convert: String = "") -> (title: String, text: String)? {
        let target = file(chapterParts(bookUrl: bookUrl, index: index, convert: convert))
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String, !text.isEmpty else { return nil }
        // 写入时间超过 7 天即过期：书源可能已修订正文（标题不变），不能永久读旧文。
        // 旧版本缓存没有 savedAt，退回文件修改时间判断；都拿不到才视为有效。
        var savedAt = object["savedAt"] as? TimeInterval
        if savedAt == nil,
           let mtime = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date {
            savedAt = mtime.timeIntervalSince1970
        }
        if let savedAt, Date().timeIntervalSince1970 - savedAt > staleAfter {
            try? FileManager.default.removeItem(at: target)
            return nil
        }
        return (object["title"] as? String ?? "", text)
    }

    static func saveDP(bookUrl: String, index: Int, markers: [DpMarker], cards: [DpCard]) {
        ensureFolder()
        let payload: [String: Any] = [
            "bookUrl": bookUrl,
            "markers": markers.map { ["paragraph": $0.paragraph, "count": $0.count, "url": $0.url ?? ""] },
            "cards": cards.map { ["paragraph": $0.paragraph, "src": $0.src, "alt": $0.alt] },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: file([bookUrl, "dp", String(index)]), options: .atomic)
        AppCache.enforceLimitIfNeeded()
    }

    static func loadDP(bookUrl: String, index: Int) -> (markers: [DpMarker], cards: [DpCard])? {
        let target = file([bookUrl, "dp", String(index)])
        guard let data = try? Data(contentsOf: target) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let markerData = try? JSONSerialization.data(withJSONObject: object["markers"] ?? [])
        let cardData = try? JSONSerialization.data(withJSONObject: object["cards"] ?? [])
        let markers = markerData.flatMap { try? JSONDecoder().decode([DpMarker].self, from: $0) } ?? []
        let cards = cardData.flatMap { try? JSONDecoder().decode([DpCard].self, from: $0) } ?? []
        return (markers, cards)
    }

    static func clearDP(bookUrl: String, index: Int) {
        try? FileManager.default.removeItem(at: file([bookUrl, "dp", String(index)]))
    }

    /// 清掉某一章的正文、原始正文、段评和讨论缓存，用于密钥占位/错误正文重试。
    /// 转换后文本存在独立 key 下，一并清除（已知转换模式只有 tw/cn）。
    static func clearChapter(bookUrl: String, index: Int) {
        let suffix = String(index)
        try? FileManager.default.removeItem(at: file([bookUrl, "chapter", suffix]))
        try? FileManager.default.removeItem(at: file([bookUrl, "chapter", suffix, "tw"]))
        try? FileManager.default.removeItem(at: file([bookUrl, "chapter", suffix, "cn"]))
        try? FileManager.default.removeItem(at: file([bookUrl, "raw", suffix]))
        try? FileManager.default.removeItem(at: file([bookUrl, "dp", suffix]))
        try? FileManager.default.removeItem(at: file([bookUrl, "comments", suffix]))
    }

    /// 本地书源切线路后，整本书的段评网页地址都可能失效，统一清掉。
    static func clearAllDP(bookUrl: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in names {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["bookUrl"] as? String == bookUrl,
                  object["markers"] != nil else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private struct DiscussionsPayload: Codable {
        let bookUrl: String
        let discussions: [ParagraphDiscussion]
    }

    /// 段评/神评论/本章说内容也落本机缓存：读过一次后，回上一章本章说不用再等网络。
    static func saveDiscussions(bookUrl: String, index: Int, discussions: [ParagraphDiscussion]) {
        ensureFolder()
        let payload = DiscussionsPayload(bookUrl: bookUrl, discussions: discussions)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: file([bookUrl, "comments", String(index)]), options: .atomic)
        AppCache.enforceLimitIfNeeded()
    }

    static func loadDiscussions(bookUrl: String, index: Int) -> [ParagraphDiscussion]? {
        let target = file([bookUrl, "comments", String(index)])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(DiscussionsPayload.self, from: data) else { return nil }
        return payload.discussions
    }

    struct CachedDpPanel: Codable {
        let bookUrl: String
        let comments: [DpComment]
        let total: Int
        let all: Int
        let img: Int
        let audio: Int
        let hasMore: Bool
    }

    static func saveDpPanel(bookUrl: String, index: Int, paragraph: Int,
                            tab: String, sort: String, comments: [DpComment],
                            total: Int, counts: DpCounts, hasMore: Bool) {
        guard !comments.isEmpty else { return }
        ensureFolder()
        let payload = CachedDpPanel(
            bookUrl: bookUrl,
            comments: comments,
            total: total,
            all: counts.all,
            img: counts.img,
            audio: counts.audio,
            hasMore: hasMore
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let target = file([bookUrl, "panel", String(index), String(paragraph), tab, sort])
        try? data.write(to: target, options: .atomic)
        AppCache.enforceLimitIfNeeded()
    }

    static func loadDpPanel(bookUrl: String, index: Int, paragraph: Int,
                            tab: String, sort: String) -> CachedDpPanel? {
        let target = file([bookUrl, "panel", String(index), String(paragraph), tab, sort])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(CachedDpPanel.self, from: data),
              payload.bookUrl == bookUrl,
              !payload.comments.isEmpty else { return nil }
        return payload
    }

    /// 这本书是否还有本机缓存（用于清理后校验）。
    static func containsCache(bookUrl: String) -> Bool {
        if FileManager.default.fileExists(atPath: file([bookUrl, "toc"]).path) {
            return true
        }
        let tocTitles: Set<String> = {
            guard let data = try? Data(contentsOf: file([bookUrl, "toc"])),
                  let list = try? JSONDecoder().decode([Chapter].self, from: data) else { return [] }
            return Set(list.map { $0.title })
        }()
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return false }
        for url in names {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let owner = object["bookUrl"] as? String, owner == bookUrl {
                return true
            }
            if object["bookUrl"] == nil,
               let title = object["title"] as? String,
               tocTitles.contains(title) {
                return true
            }
        }
        return false
    }

    /// 只清除这本书的本机缓存；返回删除后是否已不存在该书缓存。
    @discardableResult
    static func clear(bookUrl: String) -> Bool {
        // 先读出目录标题，再删 TOC；否则下面认领旧缓存的标题集合永远是空的。
        let tocTitles: Set<String> = {
            guard let data = try? Data(contentsOf: file([bookUrl, "toc"])),
                  let list = try? JSONDecoder().decode([Chapter].self, from: data) else { return [] }
            return Set(list.map { $0.title })
        }()
        clearTOC(bookUrl: bookUrl)
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return false }
        // 旧版本缓存没有 bookUrl；用目录里的章节标题认领旧正文缓存。
        for url in names {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let owner = object["bookUrl"] as? String
            let title = object["title"] as? String
            if owner == bookUrl || (owner == nil && title != nil && tocTitles.contains(title!)) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return !containsCache(bookUrl: bookUrl)
    }

    static func clearTOC(bookUrl: String) {
        try? FileManager.default.removeItem(at: file([bookUrl, "toc"]))
    }

    /// 目录缓存文件的最后修改时间（用于目录 TTL：过期强制拉新）。
    static func tocModifiedAt(bookUrl: String) -> Date? {
        let target = file([bookUrl, "toc"])
        return (try? FileManager.default.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date
    }

    static func saveTOC(bookUrl: String, chapters: [Chapter]) {        ensureFolder()
        let list = chapters.map { chapter -> [String: Any] in
            [
                "index": chapter.index,
                "title": chapter.title,
                "url": chapter.url,
                "isVolume": chapter.isVolume,
                "tag": chapter.tag,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: list) else { return }
        try? data.write(to: file([bookUrl, "toc"]), options: .atomic)
    }

    static func loadTOC(bookUrl: String) -> [Chapter]? {
        let target = file([bookUrl, "toc"])
        guard let data = try? Data(contentsOf: target) else { return nil }
        return try? JSONDecoder().decode([Chapter].self, from: data)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: root)
    }

    /// 本机已缓存正文的章节数，按 bookUrl 汇总。
    /// 只统计带正文的章节文件；段评、目录等附属文件不算。
    static func chapterCounts() -> [String: Int] {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var counts: [String: Int] = [:]
        for url in names {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let owner = object["bookUrl"] as? String,
                  object["text"] is String else { continue }
            counts[owner, default: 0] += 1
        }
        return counts
    }

    struct FileInfo {
        let url: URL
        let size: Int64
        let modified: Date
    }

    static func files() -> [FileInfo] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize else { return nil }
            return FileInfo(
                url: url,
                size: Int64(size),
                modified: values.contentModificationDate ?? .distantPast
            )
        }
    }

    static func readerBytes() -> Int64 {
        files().reduce(0) { $0 + $1.size }
    }

    struct ClassifiedBytes {
        var chapter: Int64 = 0
        var dp: Int64 = 0
        var comments: Int64 = 0
        var toc: Int64 = 0
        var other: Int64 = 0
    }

    /// 按文件内容给缓存分类，存储用量页用来展示明细。
    static func classifiedBytes() -> ClassifiedBytes {
        var result = ClassifiedBytes()
        for info in files() {
            guard let data = try? Data(contentsOf: info.url),
                  let object = try? JSONSerialization.jsonObject(with: data) else {
                result.other += info.size
                continue
            }
            if let dict = object as? [String: Any] {
                if dict["text"] is String || dict["raw"] is String {
                    result.chapter += info.size
                } else if dict["markers"] != nil {
                    result.dp += info.size
                } else if dict["discussions"] != nil {
                    result.comments += info.size
                } else {
                    result.other += info.size
                }
            } else if object is [Any] {
                result.toc += info.size
            } else {
                result.other += info.size
            }
        }
        return result
    }

    /// 按修改时间从旧到新删除，直到释放够指定字节数；返回实际释放的字节。
    @discardableResult
    static func evictOldest(bytes target: Int64) -> Int64 {
        guard target > 0 else { return 0 }
        let sorted = files().sorted { $0.modified < $1.modified }
        var freed: Int64 = 0
        for info in sorted {
            guard freed < target else { break }
            do {
                try FileManager.default.removeItem(at: info.url)
                freed += info.size
            } catch {
                /* 单个文件失败不影响后续 */
            }
        }
        return freed
    }
}
