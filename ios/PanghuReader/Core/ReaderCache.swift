import Foundation
import CryptoKit

/// 本地章节缓存：服务端缓存负责“书源不必重抓”，这里负责“断网也能继续读”。
/// 只缓存已经读过的章节，避免无谓占空间。
///
/// PF-17：内存层 + 写盘异步化。章节正文 / TOC / DP / 讨论 / 面板先查
/// NSCache（共 40MB，按字节计 cost），命中约 0ms 主线程；写盘一律进
/// 后台串行队列异步写（单队列保证同一章读写顺序），写时先更新内存
/// （写穿），随后读到的就是最新值。读仍是同步 API（单文件小），
/// 但内存命中后回翻/重进章节零读盘；后台写失败静默（沿用 try? 语义）。
enum ReaderCache {
    // MARK: - PF-17 内存层（NSCache 线程安全；key 集合用锁保护）

    private final class ChapterBox {
        let title: String
        let text: String
        init(title: String, text: String) { self.title = title; self.text = text }
    }
    private final class StringBox {
        let value: String
        init(_ value: String) { self.value = value }
    }
    private final class TOCBox {
        let chapters: [Chapter]
        init(_ chapters: [Chapter]) { self.chapters = chapters }
    }
    private final class DPBox {
        let markers: [DpMarker]
        let cards: [DpCard]
        /// 写入时间（Unix 秒）：内存层与磁盘层的过期判断用同一值。
        let savedAt: TimeInterval
        init(markers: [DpMarker], cards: [DpCard], savedAt: TimeInterval) {
            self.markers = markers
            self.cards = cards
            self.savedAt = savedAt
        }
    }
    private final class DiscussionsBox {
        let discussions: [ParagraphDiscussion]
        /// 写入时间（Unix 秒）：内存层与磁盘层的过期判断用同一值。
        let savedAt: TimeInterval
        init(_ discussions: [ParagraphDiscussion], savedAt: TimeInterval) {
            self.discussions = discussions
            self.savedAt = savedAt
        }
    }
    private final class PanelBox {
        let panel: CachedDpPanel
        init(_ panel: CachedDpPanel) { self.panel = panel }
    }

    private static let memoryCache: NSCache<NSString, AnyObject> = {
        let cache = NSCache<NSString, AnyObject>()
        cache.totalCostLimit = 40 * 1024 * 1024
        return cache
    }()
    /// 写盘串行队列：同一章的多次写按调用顺序落盘，不互相覆盖。
    private static let ioQueue = DispatchQueue(label: "panghu.readerCache.io", qos: .utility)
    /// 内存 key 集合：锁保护的 holder，只以静态 let 持有，避免可变静态 var。
    private final class MemoryKeyStore: @unchecked Sendable {
        private let lock = NSLock()
        private var keys = Set<String>()
        func insert(_ key: String) {
            lock.lock(); defer { lock.unlock() }
            keys.insert(key)
        }
        func remove(_ key: String) {
            lock.lock(); defer { lock.unlock() }
            keys.remove(key)
        }
        func removeAll() {
            lock.lock(); defer { lock.unlock() }
            keys.removeAll()
        }
        func matching(_ predicate: (String) -> Bool) -> [String] {
            lock.lock(); defer { lock.unlock() }
            return keys.filter(predicate)
        }
    }
    private static let memoryKeyStore = MemoryKeyStore()

    private static func chapterKey(bookUrl: String, index: Int, convert: String = "") -> String {
        convert.isEmpty ? "chapter|\(bookUrl)|\(index)" : "chapter|\(bookUrl)|\(index)|\(convert)"
    }
    private static func rawKey(bookUrl: String, index: Int) -> String { "raw|\(bookUrl)|\(index)" }
    private static func dpKey(bookUrl: String, index: Int) -> String { "dp|\(bookUrl)|\(index)" }
    private static func discussionsKey(bookUrl: String, index: Int) -> String { "comments|\(bookUrl)|\(index)" }
    private static func panelKey(bookUrl: String, index: Int, paragraph: Int, tab: String, sort: String) -> String {
        "panel|\(bookUrl)|\(index)|\(paragraph)|\(tab)|\(sort)"
    }
    private static func tocKey(bookUrl: String) -> String { "toc|\(bookUrl)" }

    private static func rememberKey(_ key: String, cost: Int, object: AnyObject) {
        memoryKeyStore.insert(key)
        memoryCache.setObject(object, forKey: key as NSString, cost: cost)
    }

    private static func forgetKey(_ key: String) {
        memoryKeyStore.remove(key)
        memoryCache.removeObject(forKey: key as NSString)
    }

    private static func forgetKeys(withPrefix prefix: String) {
        let doomed = memoryKeyStore.matching { $0.hasPrefix(prefix) }
        for key in doomed { memoryKeyStore.remove(key) }
        for key in doomed { memoryCache.removeObject(forKey: key as NSString) }
    }

    private static func forgetKeys(forBook bookUrl: String) {
        let doomed = memoryKeyStore.matching { $0.contains("|\(bookUrl)|") || $0.hasSuffix("|\(bookUrl)") }
        for key in doomed { memoryKeyStore.remove(key) }
        for key in doomed { memoryCache.removeObject(forKey: key as NSString) }
    }

    private static func forgetAllMemory() {
        memoryKeyStore.removeAll()
        memoryCache.removeAllObjects()
    }

    /// 开章时异步预读下一章进内存（PF-17 的可选路径，供预加载调用，
    /// 读盘在 utility 队列，不阻塞主线程；已在内存时直接返回）。
    static func prefetchChapter(bookUrl: String, index: Int) {
        let key = chapterKey(bookUrl: bookUrl, index: index)
        guard memoryCache.object(forKey: key as NSString) == nil else { return }
        ioQueue.async { _ = loadChapter(bookUrl: bookUrl, index: index) }
    }

    static func prefetchTOC(bookUrl: String) {
        let key = tocKey(bookUrl: bookUrl)
        guard memoryCache.object(forKey: key as NSString) == nil else { return }
        ioQueue.async { _ = loadTOC(bookUrl: bookUrl) }
    }

    // MARK: - PF-26 写/删文件的字节增量（报给 AppCache 做总量增量维护）

    private static func fileSize(at url: URL) -> Int64 {
        guard let number = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
            return 0
        }
        return number.int64Value
    }

    /// 写文件后报增量（新大小 - 旧大小）。
    private static func noteFileSizeChanged(at url: URL, oldSize: Int64) {
        AppCache.noteReaderBytesChanged(by: fileSize(at: url) - oldSize)
    }

    /// 正文/目录缓存的有效期：超过 7 天视为过期，下次打开重新拉网络。
    /// 书源修订章节内容、纠错、重排后标题不变也可能换正文，没有 TTL 会永久读旧文。
    static let staleAfter: TimeInterval = 7 * 24 * 3600

    /// PF-18/PF-19：段评缓存 TTL。空结果 1 小时——后端段评异步生成，
    /// TTL 太短会漏掉刚生成的段评，不短于 30 分钟；非空结果 24 小时，
    /// 过期后后台静默刷新、先显示旧缓存。
    static let dpEmptyTTL: TimeInterval = 3600
    static let dpTTL: TimeInterval = 24 * 3600
    /// PF-19：神评/讨论缓存 TTL 24 小时，过期后后台静默刷新、先显示旧缓存。
    static let discussionsTTL: TimeInterval = 24 * 3600

    /// PF-18/PF-19：段评缓存条目（含写入时间，供调用方判断新鲜度）。
    /// loadDP 不替调用方丢弃过期条目：过期后仍要“先显示旧缓存、再后台
    /// 静默刷新”，是否信任由调用方按 isFresh() 决定。
    struct DPCacheEntry {
        let markers: [DpMarker]
        let cards: [DpCard]
        let savedAt: TimeInterval
        var isEmpty: Bool { markers.isEmpty && cards.isEmpty }
        func isFresh(now: Date = Date()) -> Bool {
            now.timeIntervalSince1970 - savedAt < (isEmpty ? ReaderCache.dpEmptyTTL : ReaderCache.dpTTL)
        }
    }

    /// PF-19：神评/讨论缓存条目（含写入时间，供调用方判断新鲜度）。
    struct DiscussionsCacheEntry {
        let discussions: [ParagraphDiscussion]
        let savedAt: TimeInterval
        func isFresh(now: Date = Date()) -> Bool {
            now.timeIntervalSince1970 - savedAt < ReaderCache.discussionsTTL
        }
    }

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
        // 写穿内存：随后同章的读直接命中，不用等磁盘落盘。
        rememberKey(chapterKey(bookUrl: bookUrl, index: index, convert: convert), cost: text.utf8.count,
                    object: ChapterBox(title: title, text: text))
        ioQueue.async {
            ensureFolder()
            let target = file(chapterParts(bookUrl: bookUrl, index: index, convert: convert))
            let existed = FileManager.default.fileExists(atPath: target.path)
            let payload: [String: Any] = [
                "bookUrl": bookUrl,
                "title": title,
                "text": text,
                "savedAt": Date().timeIntervalSince1970,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            let oldSize = existed ? fileSize(at: target) : 0
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            // 只有正文主文件计入章节数；tw/cn 转换变体是同一章的另一份缓存，不重复计数。
            if !existed && convert.isEmpty { noteChapterCountChanged(bookUrl: bookUrl, by: 1) }
            AppCache.enforceLimitIfNeeded()
        }
    }

    /// 本地书源的原始正文（含段评 `<img>` 等标记）。统一阅读器展示的是清洗后的正文，
    /// 但段评定位、图片地址仍需要原始内容，单独存一份避免被清洗后的缓存覆盖。
    static func saveRawChapter(bookUrl: String, index: Int, raw: String) {
        rememberKey(rawKey(bookUrl: bookUrl, index: index), cost: raw.utf8.count, object: StringBox(raw))
        ioQueue.async {
            ensureFolder()
            let target = file([bookUrl, "raw", String(index)])
            let oldSize = fileSize(at: target)
            let payload: [String: String] = ["bookUrl": bookUrl, "raw": raw]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadRawChapter(bookUrl: String, index: Int) -> String? {
        let key = rawKey(bookUrl: bookUrl, index: index)
        if let box = memoryCache.object(forKey: key as NSString) as? StringBox { return box.value }
        let target = file([bookUrl, "raw", String(index)])
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return nil }
        if let raw = object["raw"] {
            rememberKey(key, cost: raw.utf8.count, object: StringBox(raw))
        }
        return object["raw"]
    }

    static func loadChapter(bookUrl: String, index: Int, convert: String = "") -> (title: String, text: String)? {
        let key = chapterKey(bookUrl: bookUrl, index: index, convert: convert)
        if let box = memoryCache.object(forKey: key as NSString) as? ChapterBox {
            return (box.title, box.text)
        }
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
            forgetKey(key)
            return nil
        }
        let title = object["title"] as? String ?? ""
        rememberKey(key, cost: text.utf8.count, object: ChapterBox(title: title, text: text))
        return (title, text)
    }

    /// PF-18：空结果也写缓存（带时间戳，见 dpEmptyTTL），下次进章命中
    /// 新鲜空缓存时直接跳过网络；TTL 到期后由调用方静默刷新。
    static func saveDP(bookUrl: String, index: Int, markers rawMarkers: [DpMarker], cards rawCards: [DpCard]) {
        let markers = DpMarker.normalized(rawMarkers)
        let cards = DpCard.normalized(rawCards)
        let savedAt = Date().timeIntervalSince1970
        rememberKey(dpKey(bookUrl: bookUrl, index: index), cost: markers.count * 64 + cards.count * 256,
                    object: DPBox(markers: markers, cards: cards, savedAt: savedAt))
        ioQueue.async {
            ensureFolder()
            let payload: [String: Any] = [
                "bookUrl": bookUrl,
                "savedAt": savedAt,
                "markers": markers.map { ["paragraph": $0.paragraph, "count": $0.count, "url": $0.url ?? ""] },
                "cards": cards.map { ["paragraph": $0.paragraph, "src": $0.src, "alt": $0.alt] },
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            let target = file([bookUrl, "dp", String(index)])
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadDP(bookUrl: String, index: Int) -> DPCacheEntry? {
        let key = dpKey(bookUrl: bookUrl, index: index)
        if let box = memoryCache.object(forKey: key as NSString) as? DPBox {
            return DPCacheEntry(markers: box.markers, cards: box.cards, savedAt: box.savedAt)
        }
        let target = file([bookUrl, "dp", String(index)])
        guard let data = try? Data(contentsOf: target) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let markerData = try? JSONSerialization.data(withJSONObject: object["markers"] ?? [])
        let cardData = try? JSONSerialization.data(withJSONObject: object["cards"] ?? [])
        let markers = markerData.flatMap { try? JSONDecoder().decode([DpMarker].self, from: $0) } ?? []
        let cards = cardData.flatMap { try? JSONDecoder().decode([DpCard].self, from: $0) } ?? []
        // 旧版本缓存没有 savedAt：退回文件修改时间；都拿不到视为已过期
        //（savedAt = 0，下次进章静默刷新），不直接丢弃旧内容。
        var savedAt = object["savedAt"] as? TimeInterval
        if savedAt == nil,
           let mtime = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date {
            savedAt = mtime.timeIntervalSince1970
        }
        let entry = DPCacheEntry(markers: DpMarker.normalized(markers), cards: DpCard.normalized(cards), savedAt: savedAt ?? 0)
        rememberKey(key, cost: markers.count * 64 + cards.count * 256,
                    object: DPBox(markers: entry.markers, cards: entry.cards, savedAt: entry.savedAt))
        return entry
    }

    static func clearDP(bookUrl: String, index: Int) {
        forgetKey(dpKey(bookUrl: bookUrl, index: index))
        let target = file([bookUrl, "dp", String(index)])
        let size = fileSize(at: target)
        try? FileManager.default.removeItem(at: target)
        if size > 0 { AppCache.noteReaderBytesChanged(by: -size) }
    }

    /// 清掉某一章的正文、原始正文、段评和讨论缓存，用于密钥占位/错误正文重试。
    /// 转换后文本存在独立 key 下，一并清除（已知转换模式只有 tw/cn）。
    static func clearChapter(bookUrl: String, index: Int) {
        forgetKey(chapterKey(bookUrl: bookUrl, index: index))
        forgetKey(chapterKey(bookUrl: bookUrl, index: index, convert: "tw"))
        forgetKey(chapterKey(bookUrl: bookUrl, index: index, convert: "cn"))
        forgetKey(rawKey(bookUrl: bookUrl, index: index))
        forgetKey(dpKey(bookUrl: bookUrl, index: index))
        forgetKey(discussionsKey(bookUrl: bookUrl, index: index))
        let suffix = String(index)
        let chapterTarget = file([bookUrl, "chapter", suffix])
        let chapterTwTarget = file([bookUrl, "chapter", suffix, "tw"])
        let chapterCnTarget = file([bookUrl, "chapter", suffix, "cn"])
        let hadChapter = FileManager.default.fileExists(atPath: chapterTarget.path)
        var removedBytes: Int64 = 0
        for target in [chapterTarget, chapterTwTarget, chapterCnTarget,
                       file([bookUrl, "raw", suffix]),
                       file([bookUrl, "dp", suffix]), file([bookUrl, "comments", suffix])] {
            removedBytes += fileSize(at: target)
        }
        try? FileManager.default.removeItem(at: chapterTarget)
        try? FileManager.default.removeItem(at: chapterTwTarget)
        try? FileManager.default.removeItem(at: chapterCnTarget)
        if hadChapter { noteChapterCountChanged(bookUrl: bookUrl, by: -1) }
        try? FileManager.default.removeItem(at: file([bookUrl, "raw", suffix]))
        try? FileManager.default.removeItem(at: file([bookUrl, "dp", suffix]))
        try? FileManager.default.removeItem(at: file([bookUrl, "comments", suffix]))
        if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -removedBytes) }
    }

    /// 本地书源切线路后，整本书的段评网页地址都可能失效，统一清掉。
    static func clearAllDP(bookUrl: String) {
        // 只逐出本段评内存；章节正文/目录不受影响。
        forgetKeys(withPrefix: "dp|\(bookUrl)|")

        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        var removedBytes = 0
        for url in names {
            // PF-19：卡片原图是 .png，不参与 JSON 缓存扫描。
            guard url.pathExtension == "json" else { continue }
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["bookUrl"] as? String == bookUrl,
                  object["markers"] != nil else { continue }
            removedBytes += data.count
            try? FileManager.default.removeItem(at: url)
        }
        if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -Int64(removedBytes)) }
    }

    private struct DiscussionsPayload: Codable {
        let bookUrl: String
        let discussions: [ParagraphDiscussion]
        /// 写入时间（Unix 秒）：旧缓存无此字段时为 nil，视为已过期。
        let savedAt: TimeInterval?
    }

    /// 段评/神评论/本章说内容也落本机缓存：读过一次后，回上一章本章说不用再等网络。
    /// PF-19：带 savedAt，24h TTL，过期后后台静默刷新、先显示旧缓存。
    static func saveDiscussions(bookUrl: String, index: Int, discussions rawDiscussions: [ParagraphDiscussion]) {
        let discussions = ParagraphDiscussion.normalized(rawDiscussions)
        let savedAt = Date().timeIntervalSince1970
        rememberKey(discussionsKey(bookUrl: bookUrl, index: index),
                    cost: discussions.count * 512, object: DiscussionsBox(discussions, savedAt: savedAt))
        ioQueue.async {
            ensureFolder()
            let payload = DiscussionsPayload(bookUrl: bookUrl, discussions: discussions, savedAt: savedAt)
            guard let data = try? JSONEncoder().encode(payload) else { return }
            let target = file([bookUrl, "comments", String(index)])
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadDiscussions(bookUrl: String, index: Int) -> DiscussionsCacheEntry? {
        let key = discussionsKey(bookUrl: bookUrl, index: index)
        if let box = memoryCache.object(forKey: key as NSString) as? DiscussionsBox {
            return DiscussionsCacheEntry(discussions: box.discussions, savedAt: box.savedAt)
        }
        let target = file([bookUrl, "comments", String(index)])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(DiscussionsPayload.self, from: data) else { return nil }
        // 旧版本缓存没有 savedAt：退回文件修改时间；都拿不到视为已过期
        //（savedAt = 0，下次进章静默刷新），不直接丢弃旧内容。
        var savedAt = payload.savedAt
        if savedAt == nil,
           let mtime = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date {
            savedAt = mtime.timeIntervalSince1970
        }
        let entry = DiscussionsCacheEntry(discussions: ParagraphDiscussion.normalized(payload.discussions), savedAt: savedAt ?? 0)
        rememberKey(key, cost: payload.discussions.count * 512,
                    object: DiscussionsBox(entry.discussions, savedAt: entry.savedAt))
        return entry
    }

    // MARK: - PF-19 卡片原图磁盘缓存
    //
    // 卡片原图按 store key 的 SHA-256 命名，与 JSON 缓存同目录，共用
    // AppCache.enforceLimitIfNeeded 的总量清理（evictOldest 按修改时间
    // 逐出，不区分文件类型）。清理某本书的缓存时不删：原图按内容寻址、
    // 跨书共享，删书缓存不应连带删图；clear() 清全部缓存时随目录一起删。

    private static func cardImageFile(for key: String) -> URL {
        root.appendingPathComponent("cardimg-" + hash([key]) + ".png")
    }

    /// 卡片原图落盘（调用方已在后台队列编码好 PNG 数据；写盘仍走 ioQueue，
    /// 与其他缓存写串行）。写后报字节增量，参与总量清理。
    static func saveCardImageData(key: String, data: Data) {
        ioQueue.async {
            ensureFolder()
            let target = cardImageFile(for: key)
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadCardImageData(key: String) -> Data? {
        try? Data(contentsOf: cardImageFile(for: key))
    }

    /// 需求 2：去白规则变了，旧的已洗卡片图（磁盘 cardimg-*.png）全部失效，
    /// 一次性删掉，之后按新规则重新下载/清洗；内存层随 key 的 v3 前缀一起失效。
    static func clearAllCardImages() {
        ioQueue.async {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil
            ) else { return }
            for url in files where url.lastPathComponent.hasPrefix("cardimg-") {
                try? FileManager.default.removeItem(at: url)
            }
        }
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
            comments: DpComment.normalized(comments),
            total: total,
            all: counts.all,
            img: counts.img,
            audio: counts.audio,
            hasMore: hasMore
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let key = panelKey(bookUrl: bookUrl, index: index, paragraph: paragraph, tab: tab, sort: sort)
        rememberKey(key, cost: data.count, object: PanelBox(payload))
        let target = file([bookUrl, "panel", String(index), String(paragraph), tab, sort])
        let oldSize = fileSize(at: target)
        ioQueue.async {
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadDpPanel(bookUrl: String, index: Int, paragraph: Int,
                            tab: String, sort: String) -> CachedDpPanel? {
        let key = panelKey(bookUrl: bookUrl, index: index, paragraph: paragraph, tab: tab, sort: sort)
        if let box = memoryCache.object(forKey: key as NSString) as? PanelBox {
            var panel = box.panel
            panel = CachedDpPanel(bookUrl: panel.bookUrl, comments: DpComment.normalized(panel.comments), total: panel.total, all: panel.all, img: panel.img, audio: panel.audio, hasMore: panel.hasMore)
            return panel
        }
        let target = file([bookUrl, "panel", String(index), String(paragraph), tab, sort])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(CachedDpPanel.self, from: data),
              payload.bookUrl == bookUrl,
              !payload.comments.isEmpty else { return nil }
        let normalized = CachedDpPanel(bookUrl: payload.bookUrl, comments: DpComment.normalized(payload.comments), total: payload.total, all: payload.all, img: payload.img, audio: payload.audio, hasMore: payload.hasMore)
        rememberKey(key, cost: data.count, object: PanelBox(normalized))
        return normalized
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
            // PF-19：卡片原图是 .png，不参与 JSON 缓存扫描。
            guard url.pathExtension == "json" else { continue }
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
        forgetKeys(forBook: bookUrl)
        noteBookCountsCleared(bookUrl: bookUrl)
        clearTOC(bookUrl: bookUrl)
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return false }
        // 旧版本缓存没有 bookUrl；用目录里的章节标题认领旧正文缓存。
        var removedBytes = 0
        for url in names {
            // PF-19：卡片原图是 .png，不参与 JSON 缓存扫描。
            guard url.pathExtension == "json" else { continue }
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let owner = object["bookUrl"] as? String
            let title = object["title"] as? String
            if owner == bookUrl || (owner == nil && title != nil && tocTitles.contains(title!)) {
                removedBytes += data.count
                try? FileManager.default.removeItem(at: url)
            }
        }
        if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -Int64(removedBytes)) }
        return !containsCache(bookUrl: bookUrl)
    }

    static func clearTOC(bookUrl: String) {
        forgetKey(tocKey(bookUrl: bookUrl))
        let target = file([bookUrl, "toc"])
        let size = fileSize(at: target)
        try? FileManager.default.removeItem(at: target)
        if size > 0 { AppCache.noteReaderBytesChanged(by: -size) }
    }

    /// 目录缓存文件的最后修改时间（用于目录 TTL：过期强制拉新）。
    static func tocModifiedAt(bookUrl: String) -> Date? {
        let target = file([bookUrl, "toc"])
        return (try? FileManager.default.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date
    }

    static func saveTOC(bookUrl: String, chapters: [Chapter]) {
        rememberKey(tocKey(bookUrl: bookUrl),
                    cost: chapters.count * 128, object: TOCBox(chapters))
        ioQueue.async {
            ensureFolder()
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
            let target = file([bookUrl, "toc"])
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
        }
    }

    static func loadTOC(bookUrl: String) -> [Chapter]? {
        let key = tocKey(bookUrl: bookUrl)
        if let box = memoryCache.object(forKey: key as NSString) as? TOCBox {
            return box.chapters
        }
        let target = file([bookUrl, "toc"])
        guard let data = try? Data(contentsOf: target) else { return nil }
        guard let list = try? JSONDecoder().decode([Chapter].self, from: data) else { return nil }
        rememberKey(key, cost: list.count * 128, object: TOCBox(list))
        return list
    }

    static func clear() {
        forgetAllMemory()
        invalidateCountsIndex()
        AppCache.resetReaderBytesCache()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - PF-15 chapterCounts 内存缓存 + 轻量索引
    //
    // 注意：缓存文件以 bookUrl 的 SHA-256 哈希命名（见 file()），文件名里
    // 没有任何类型/书名前缀，“按文件名前缀分组计数、零读盘”与源码实际
    // 不符，做不到。改用内存缓存 + 轻量索引文件：首次调用全量扫描一次
    // 建索引，之后写/删缓存时增量维护，调用方都是 O(1) 查缓存。
    // 索引文件用隐藏名（.chapter-counts.json），files()/classifiedBytes()
    // 的目录枚举（.skipsHiddenFiles）会跳过它，不影响用量统计。

    private final class CountsStore: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: [String: Int]?
        func get() -> [String: Int]? {
            lock.lock(); defer { lock.unlock() }
            return cached
        }
        func set(_ value: [String: Int]?) {
            lock.lock(); defer { lock.unlock() }
            cached = value
        }
        func adjust(bookUrl: String, by delta: Int) {
            lock.lock(); defer { lock.unlock() }
            guard var map = cached else { return }
            let next = (map[bookUrl] ?? 0) + delta
            if next <= 0 { map.removeValue(forKey: bookUrl) } else { map[bookUrl] = next }
            cached = map
        }
        func removeBook(_ bookUrl: String) {
            lock.lock(); defer { lock.unlock() }
            cached?.removeValue(forKey: bookUrl)
        }
    }
    private static let countsStore = CountsStore()
    private static var countsIndexURL: URL { root.appendingPathComponent(".chapter-counts.json") }

    private static func persistCountsIndex() {
        guard let counts = countsStore.get(),
              let data = try? JSONEncoder().encode(counts) else { return }
        try? data.write(to: countsIndexURL, options: .atomic)
    }

    private static func invalidateCountsIndex() {
        countsStore.set(nil)
        try? FileManager.default.removeItem(at: countsIndexURL)
    }

    /// 章节增删时增量维护计数：内存有缓存就地改，内存没有但索引文件在
    /// 就改索引文件；两者都没有时下次 chapterCounts() 全量扫描重建。
    private static func noteChapterCountChanged(bookUrl: String, by delta: Int) {
        if countsStore.get() != nil {
            countsStore.adjust(bookUrl: bookUrl, by: delta)
            persistCountsIndex()
            return
        }
        if let data = try? Data(contentsOf: countsIndexURL),
           var index = try? JSONDecoder().decode([String: Int].self, from: data) {
            let next = (index[bookUrl] ?? 0) + delta
            if next <= 0 { index.removeValue(forKey: bookUrl) } else { index[bookUrl] = next }
            countsStore.set(index)
            persistCountsIndex()
        }
    }

    private static func noteBookCountsCleared(bookUrl: String) {
        countsStore.removeBook(bookUrl)
        persistCountsIndex()
    }

    /// 本机已缓存正文的章节数，按 bookUrl 汇总。
    /// 只统计带正文的章节文件；段评、目录等附属文件不算。
    static func chapterCounts() -> [String: Int] {
        if let cached = countsStore.get() { return cached }
        if let data = try? Data(contentsOf: countsIndexURL),
           let index = try? JSONDecoder().decode([String: Int].self, from: data) {
            countsStore.set(index)
            return index
        }
        // 首次：全量扫描一次建索引，之后不再全量读盘。
        let counts = scanChapterCounts()
        countsStore.set(counts)
        persistCountsIndex()
        return counts
    }

    private static func scanChapterCounts() -> [String: Int] {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var counts: [String: Int] = [:]
        for url in names {
            // PF-19：卡片原图是 .png，不参与 JSON 缓存扫描。
            guard url.pathExtension == "json" else { continue }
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
        // 不知道哪些书被逐出章节：计数索引失效，下次调用重建。
        if freed > 0 {
            invalidateCountsIndex()
            AppCache.noteReaderBytesChanged(by: -freed)
        }
        return freed
    }
}
