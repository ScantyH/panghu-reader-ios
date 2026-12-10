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
        let entry: DPCacheEntry
        init(_ entry: DPCacheEntry) { self.entry = entry }
    }
    private final class DiscussionsBox {
        let entry: DiscussionsCacheEntry
        init(_ entry: DiscussionsCacheEntry) { self.entry = entry }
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

    /// 清理代次：异步写在入队时捕获代次，真正落盘前再核对。切源/切线路
    /// 清理后，清理前排队的旧写不会在删除之后复活；清理后的新写捕获新代次。
    private final class GenerationStore: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Int] = [:]
        func current(_ scope: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return values[scope] ?? 0
        }
        func bump(_ scope: String) {
            lock.lock(); defer { lock.unlock() }
            values[scope, default: 0] += 1
        }
        func bumpAll() {
            lock.lock(); defer { lock.unlock() }
            for key in Array(values.keys) { values[key, default: 0] += 1 }
            values["*"] = (values["*"] ?? 0) + 1
        }
        func isCurrent(_ generation: Int, scope: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return (values[scope] ?? 0) == generation
        }
    }
    private static let generationStore = GenerationStore()
    private static func generationScope(bookUrl: String, identity: String) -> String {
        "comments|\(identity)|\(bookUrl)"
    }

    private static func chapterKey(bookUrl: String, index: Int, convert: String = "") -> String {
        convert.isEmpty ? "chapter|\(bookUrl)|\(index)" : "chapter|\(bookUrl)|\(index)|\(convert)"
    }
    /// 评论缓存算法版本：形状/口径变化时 bump，旧缓存不再命中。
    /// v3：后端模式段评卡片改本地渲染——有热评的段不再显示图卡，旧 DP
    /// 缓存里的图卡不能再直接用，讨论/面板/raw 一并失效重拉。
    static let commentCacheVersion = "comments-v3"
    private static func rawKey(bookUrl: String, index: Int, identity: String) -> String {
        "raw|\(commentCacheVersion)|\(identity)|\(bookUrl)|\(index)"
    }
    private static func dpKey(bookUrl: String, index: Int, identity: String) -> String {
        "dp|\(commentCacheVersion)|\(identity)|\(bookUrl)|\(index)"
    }
    private static func discussionsKey(bookUrl: String, index: Int, identity: String) -> String {
        "comments|\(commentCacheVersion)|\(identity)|\(bookUrl)|\(index)"
    }
    private static func panelKey(bookUrl: String, index: Int, paragraph: Int, tab: String, sort: String,
                                 identity: String, panelURL: String?) -> String {
        "panel|\(commentCacheVersion)|\(identity)|\(bookUrl)|\(index)|\(paragraph)|\(tab)|\(sort)|\(hash([panelURL ?? ""]))"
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

    /// PF-18/PF-19：段评缓存 TTL。空结果 5 分钟——1.9.91 从 1 小时缩短：
    /// 拉取失败/超时后写下的空结果会毒化缓存，1 小时内重进本章都被新鲜
    /// 空缓存挡住、气泡一直不出；5 分钟后重进即重拉，找回段评。
    /// 后端段评异步生成也不怕漏：章内 30 秒延迟重试会再拉一次（见
    /// refreshParagraphComments 的 forceRefresh），重进本章最多 5 分钟
    /// 拉一次，不会高频打后端。非空结果 30 秒（1.9.135 孤岛口径，原 24 小时），
    /// 过期后后台静默刷新、先显示旧缓存。
    /// 1.9.135：评论缓存改孤岛口径——声明式默认 30 秒（cay.http 默认
    /// 0–300 秒，默认 300 秒见 panelTTL/rawPanelTTL）。过期即 SWR：
    /// 先显示旧缓存、再后台刷新（调用方按 isFresh() 判断，见
    /// fetchDPData/fetchHotData/localPanelComments），不靠长 TTL 认旧缓存。
    static let dpEmptyTTL: TimeInterval = 300
    /// 1.9.95：评论拉取失败后的延迟重试间隔（模板口径 30 秒）——
    /// 段评空结果重试与热评/本章说失败重试共用，每章 + 每份指纹最多一次。
    /// TTL 本身已改 30 秒：SWR 靠“过期先显示旧缓存、再后台刷新”实现。
    static let commentFailureRetryDelay: TimeInterval = 30
    static let dpTTL: TimeInterval = 30
    /// PF-19：神评/讨论缓存 TTL 30 秒（1.9.135 孤岛口径），过期后后台
    /// 静默刷新、先显示旧缓存。
    static let discussionsTTL: TimeInterval = 30
    /// 面板展示缓存与本地 raw 首屏缓存的 TTL；过期后刷新，失败时可用旧值兜底。
    /// 1.9.135：按 cay.http 口径 0–300 秒，默认 300 秒。
    static let panelTTL: TimeInterval = 300
    static let rawPanelTTL: TimeInterval = 300
    static let rawChapterTTL: TimeInterval = 7 * 24 * 3600

    /// PF-18/PF-19：段评缓存条目（含写入时间，供调用方判断新鲜度）。
    /// loadDP 不替调用方丢弃过期条目：过期后仍要“先显示旧缓存、再后台
    /// 静默刷新”，是否信任由调用方按 isFresh() 决定。
    struct DPCacheEntry {
        let markers: [DpMarker]
        let cards: [DpCard]
        let savedAt: TimeInterval
        let identity: String
        var isEmpty: Bool { markers.isEmpty && cards.isEmpty }
        func isFresh(now: Date = Date()) -> Bool {
            savedAt > 0 && now.timeIntervalSince1970 - savedAt < (isEmpty ? ReaderCache.dpEmptyTTL : ReaderCache.dpTTL)
        }
    }

    /// 热评/讨论缓存条目。complete=false 表示有段失败/html-only/不支持，
    /// 只能作部分结果展示，不能冒充新鲜精确 Top-3，也不能按 30 秒新鲜缓存。
    struct DiscussionsCacheEntry {
        let discussions: [ParagraphDiscussion]
        let savedAt: TimeInterval
        let identity: String
        let markerFingerprint: String
        let complete: Bool
        let failedParagraphs: [Int]
        func isFresh(now: Date = Date()) -> Bool {
            complete && savedAt > 0
                && now.timeIntervalSince1970 - savedAt < ReaderCache.discussionsTTL
        }
    }

    /// marker 集合指纹：段号、条数、面板 URL 任一变化，旧 Top-3 都不再精确。
    static func markerFingerprint(_ markers: [DpMarker]) -> String {
        hash(DpMarker.normalized(markers).map {
            "\($0.paragraph)|\($0.count)|\($0.url ?? "")"
        })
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

    /// 手机本地进度快照：每次保存进度时，服务端一份、手机本地一份（带设备
    /// 时间戳）。服务端保存失败、被拒、没发出去时，下次打开仍能回到这章；
    /// 服务端那份更新时再以服务端为准（打开时按 updatedAt 取较新的那个）。
    /// 与后端缓存完全分开：只读手机本地，不碰后端。
    struct LocalProgress: Codable {
        var index: Int
        var position: Int
        var chapterTitle: String
        var updatedAt: Int
    }

    private static let localProgressPrefix = "ReaderLocalProgress."

    static func saveLocalProgress(bookUrl: String, index: Int, position: Int, chapterTitle: String, updatedAt: Int) {
        let progress = LocalProgress(index: index, position: position, chapterTitle: chapterTitle, updatedAt: updatedAt)
        guard let data = try? JSONEncoder().encode(progress) else { return }
        UserDefaults.standard.set(data, forKey: localProgressPrefix + hash([bookUrl]))
    }

    static func loadLocalProgress(bookUrl: String) -> LocalProgress? {
        guard let data = UserDefaults.standard.data(forKey: localProgressPrefix + hash([bookUrl])),
              let progress = try? JSONDecoder().decode(LocalProgress.self, from: data) else { return nil }
        return progress
    }

    /// 本地书源的原始正文（含段评 `<img>` 等标记）。统一阅读器展示的是清洗后的正文，
    /// 但段评定位、图片地址仍需要原始内容，单独存一份避免被清洗后的缓存覆盖。
    /// key 与 payload 都带来源身份和版本，切源/切线路后旧 raw 不再命中。
    static func saveRawChapter(bookUrl: String, index: Int, raw: String, identity: String) {
        let savedAt = Date().timeIntervalSince1970
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        rememberKey(rawKey(bookUrl: bookUrl, index: index, identity: identity),
                    cost: raw.utf8.count, object: StringBox(raw))
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            let target = file([commentCacheVersion, identity, bookUrl, "raw", String(index)])
            let oldSize = fileSize(at: target)
            let payload: [String: Any] = [
                "bookUrl": bookUrl, "raw": raw, "identity": identity,
                "version": commentCacheVersion, "savedAt": savedAt,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadRawChapter(bookUrl: String, index: Int, identity: String) -> String? {
        let key = rawKey(bookUrl: bookUrl, index: index, identity: identity)
        if let box = memoryCache.object(forKey: key as NSString) as? StringBox { return box.value }
        let target = file([commentCacheVersion, identity, bookUrl, "raw", String(index)])
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["bookUrl"] as? String == bookUrl,
              object["identity"] as? String == identity,
              object["version"] as? String == commentCacheVersion,
              let raw = object["raw"] as? String else { return nil }
        let savedAt = object["savedAt"] as? TimeInterval ?? 0
        guard savedAt > 0, Date().timeIntervalSince1970 - savedAt < rawChapterTTL else {
            forgetKey(key)
            ioQueue.async { try? FileManager.default.removeItem(at: target) }
            return nil
        }
        rememberKey(key, cost: raw.utf8.count, object: StringBox(raw))
        return raw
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
        // 1.9.89 正文先上屏：盘上有就上屏，不再按 7 天过期删除；过期正文
        // 由开读后的后台静默刷新负责更新（见 refreshChapterTextSilentlyIfStale），
        // 绝不为等新文而挡住开读。
        let title = object["title"] as? String ?? ""
        rememberKey(key, cost: text.utf8.count, object: ChapterBox(title: title, text: text))
        return (title, text)
    }

    /// 章节缓存的写入时间（秒）：用于判断盘上正文是否过期、要不要后台静默刷新。
    /// 读不到时间戳时返回 nil（视为不旧，不触发刷新）。
    static func chapterCacheSavedAt(bookUrl: String, index: Int, convert: String = "") -> TimeInterval? {
        let target = file(chapterParts(bookUrl: bookUrl, index: index, convert: convert))
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let savedAt = object["savedAt"] as? TimeInterval { return savedAt }
        if let mtime = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date {
            return mtime.timeIntervalSince1970
        }
        return nil
    }

    /// PF-18：空结果也写缓存（带时间戳，见 dpEmptyTTL），下次进章命中
    /// 新鲜空缓存时直接跳过网络；TTL 到期后由调用方静默刷新。
    /// key/payload 带来源身份与算法版本，本地/后端/切源后互不串味。
    static func saveDP(bookUrl: String, index: Int, markers rawMarkers: [DpMarker],
                       cards rawCards: [DpCard], identity: String) {
        let markers = DpMarker.normalized(rawMarkers)
        let cards = DpCard.normalized(rawCards)
        let savedAt = Date().timeIntervalSince1970
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let entry = DPCacheEntry(markers: markers, cards: cards, savedAt: savedAt, identity: identity)
        rememberKey(dpKey(bookUrl: bookUrl, index: index, identity: identity),
                    cost: markers.count * 64 + cards.count * 256,
                    object: DPBox(entry))
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            let payload: [String: Any] = [
                "bookUrl": bookUrl,
                "identity": identity,
                "version": commentCacheVersion,
                "savedAt": savedAt,
                "markers": markers.map { ["paragraph": $0.paragraph, "count": $0.count, "url": $0.url ?? ""] },
                "cards": cards.map { ["paragraph": $0.paragraph, "src": $0.src, "alt": $0.alt] },
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            let target = file([commentCacheVersion, identity, bookUrl, "dp", String(index)])
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadDP(bookUrl: String, index: Int, identity: String) -> DPCacheEntry? {
        let key = dpKey(bookUrl: bookUrl, index: index, identity: identity)
        if let box = memoryCache.object(forKey: key as NSString) as? DPBox,
           box.entry.identity == identity {
            return box.entry
        }
        let target = file([commentCacheVersion, identity, bookUrl, "dp", String(index)])
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["bookUrl"] as? String == bookUrl,
              object["identity"] as? String == identity,
              object["version"] as? String == commentCacheVersion else { return nil }
        let markerData = try? JSONSerialization.data(withJSONObject: object["markers"] ?? [])
        let cardData = try? JSONSerialization.data(withJSONObject: object["cards"] ?? [])
        let markers = markerData.flatMap { try? JSONDecoder().decode([DpMarker].self, from: $0) } ?? []
        let cards = cardData.flatMap { try? JSONDecoder().decode([DpCard].self, from: $0) } ?? []
        let savedAt = object["savedAt"] as? TimeInterval ?? 0
        let entry = DPCacheEntry(
            markers: DpMarker.normalized(markers),
            cards: DpCard.normalized(cards),
            savedAt: savedAt,
            identity: identity
        )
        rememberKey(key, cost: entry.markers.count * 64 + entry.cards.count * 256,
                    object: DPBox(entry))
        return entry
    }

    static func clearDP(bookUrl: String, index: Int, identity: String) {
        generationStore.bump(generationScope(bookUrl: bookUrl, identity: identity))
        forgetKey(dpKey(bookUrl: bookUrl, index: index, identity: identity))
        let target = file([commentCacheVersion, identity, bookUrl, "dp", String(index)])
        ioQueue.async {
            let size = fileSize(at: target)
            try? FileManager.default.removeItem(at: target)
            if size > 0 { AppCache.noteReaderBytesChanged(by: -size) }
        }
    }

    /// 清掉某一章的正文、原始正文、段评和讨论缓存，用于密钥占位/错误正文重试。
    /// 转换后文本存在独立 key 下，一并清除（已知转换模式只有 tw/cn）。
    /// 评论部分按 identity 清；identity 为空时只清正文，不误删其它来源评论。
    static func clearChapter(bookUrl: String, index: Int, identity: String = "") {
        forgetKey(chapterKey(bookUrl: bookUrl, index: index))
        forgetKey(chapterKey(bookUrl: bookUrl, index: index, convert: "tw"))
        forgetKey(chapterKey(bookUrl: bookUrl, index: index, convert: "cn"))
        if !identity.isEmpty {
            generationStore.bump(generationScope(bookUrl: bookUrl, identity: identity))
            forgetKey(rawKey(bookUrl: bookUrl, index: index, identity: identity))
            forgetKey(dpKey(bookUrl: bookUrl, index: index, identity: identity))
            forgetKey(discussionsKey(bookUrl: bookUrl, index: index, identity: identity))
            forgetKeys(withPrefix: "panel|\(commentCacheVersion)|\(identity)|\(bookUrl)|\(index)|")
        }
        let suffix = String(index)
        let chapterTarget = file([bookUrl, "chapter", suffix])
        let chapterTwTarget = file([bookUrl, "chapter", suffix, "tw"])
        let chapterCnTarget = file([bookUrl, "chapter", suffix, "cn"])
        var targets = [chapterTarget, chapterTwTarget, chapterCnTarget]
        if !identity.isEmpty {
            targets.append(file([commentCacheVersion, identity, bookUrl, "raw", suffix]))
            targets.append(file([commentCacheVersion, identity, bookUrl, "dp", suffix]))
            targets.append(file([commentCacheVersion, identity, bookUrl, "comments", suffix]))
        }
        ioQueue.async {
            let hadChapter = FileManager.default.fileExists(atPath: chapterTarget.path)
            var removedBytes: Int64 = 0
            for target in targets {
                removedBytes += fileSize(at: target)
                try? FileManager.default.removeItem(at: target)
            }
            if hadChapter { noteChapterCountChanged(bookUrl: bookUrl, by: -1) }
            if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -removedBytes) }
            if !identity.isEmpty {
                removeCommentFiles(bookUrl: bookUrl, identity: identity, index: index)
            }
        }
    }

    /// 切源/切线路后清掉整本书的 DP、discussions、panel 与 raw 评论缓存。
    /// 先 bump 代次阻止旧异步写复活，再清内存；磁盘删除进同一串行队列，
    /// 排在清理前已开始的写之后，最终状态一定是已删除。
    static func clearAllCommentCaches(bookUrl: String, identity: String) {
        generationStore.bump(generationScope(bookUrl: bookUrl, identity: identity))
        forgetKeys(withPrefix: "dp|\(commentCacheVersion)|\(identity)|\(bookUrl)|")
        forgetKeys(withPrefix: "comments|\(commentCacheVersion)|\(identity)|\(bookUrl)|")
        forgetKeys(withPrefix: "panel|\(commentCacheVersion)|\(identity)|\(bookUrl)|")
        forgetKeys(withPrefix: "raw|\(commentCacheVersion)|\(identity)|\(bookUrl)|")
        ioQueue.async {
            removeCommentFiles(bookUrl: bookUrl, identity: identity, index: nil)
        }
    }

    /// 兼容旧调用名；语义已扩展为整套评论缓存，不再只清 DP。
    static func clearAllDP(bookUrl: String, identity: String) {
        clearAllCommentCaches(bookUrl: bookUrl, identity: identity)
    }

    private static func removeCommentFiles(bookUrl: String, identity: String, index: Int?) {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        var removedBytes = 0
        for url in names where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["bookUrl"] as? String == bookUrl,
                  object["identity"] as? String == identity,
                  object["version"] as? String == commentCacheVersion else { continue }
            // index 非 nil 时只删该章面板；DP/discussions/raw 已按确定文件名删，
            // 这里主要补面板这类文件名含 tab/sort/URL 的条目。
            if let index, object["index"] as? Int != index { continue }
            removedBytes += data.count
            try? FileManager.default.removeItem(at: url)
        }
        if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -Int64(removedBytes)) }
    }

    private struct DiscussionsPayload: Codable {
        let bookUrl: String
        let discussions: [ParagraphDiscussion]
        let savedAt: TimeInterval?
        let identity: String?
        let version: String?
        let markerFingerprint: String?
        let complete: Bool?
        let failedParagraphs: [Int]?
    }

    /// 热评/本章说内容落本机缓存。partial 结果也保存以便先展示，
    /// 但 complete=false 且 isFresh 恒为 false，下次进章必须重试补齐。
    static func saveDiscussions(bookUrl: String, index: Int,
                                discussions rawDiscussions: [ParagraphDiscussion],
                                identity: String, markerFingerprint: String,
                                complete: Bool, failedParagraphs: [Int] = []) {
        let discussions = ParagraphDiscussion.normalized(rawDiscussions)
        let savedAt = Date().timeIntervalSince1970
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let entry = DiscussionsCacheEntry(
            discussions: discussions, savedAt: savedAt, identity: identity,
            markerFingerprint: markerFingerprint, complete: complete,
            failedParagraphs: Array(Set(failedParagraphs)).sorted()
        )
        rememberKey(discussionsKey(bookUrl: bookUrl, index: index, identity: identity),
                    cost: discussions.count * 512, object: DiscussionsBox(entry))
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            let payload = DiscussionsPayload(
                bookUrl: bookUrl, discussions: discussions, savedAt: savedAt,
                identity: identity, version: commentCacheVersion,
                markerFingerprint: markerFingerprint, complete: complete,
                failedParagraphs: entry.failedParagraphs
            )
            guard let data = try? JSONEncoder().encode(payload) else { return }
            let target = file([commentCacheVersion, identity, bookUrl, "comments", String(index)])
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadDiscussions(bookUrl: String, index: Int, identity: String) -> DiscussionsCacheEntry? {
        let key = discussionsKey(bookUrl: bookUrl, index: index, identity: identity)
        if let box = memoryCache.object(forKey: key as NSString) as? DiscussionsBox,
           box.entry.identity == identity {
            return box.entry
        }
        let target = file([commentCacheVersion, identity, bookUrl, "comments", String(index)])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(DiscussionsPayload.self, from: data),
              payload.bookUrl == bookUrl,
              payload.identity == identity,
              payload.version == commentCacheVersion,
              let fingerprint = payload.markerFingerprint else { return nil }
        let entry = DiscussionsCacheEntry(
            discussions: ParagraphDiscussion.normalized(payload.discussions),
            savedAt: payload.savedAt ?? 0,
            identity: identity,
            markerFingerprint: fingerprint,
            complete: payload.complete ?? false,
            failedParagraphs: payload.failedParagraphs ?? []
        )
        rememberKey(key, cost: entry.discussions.count * 512,
                    object: DiscussionsBox(entry))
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

    /// 清洗规则/缓存版本变化时删掉旧卡片图。同步完成并返回是否成功，
    /// 调用方只在成功后置版本标志；字节记账随删除一并扣减。
    @discardableResult
    static func clearAllCardImages() -> Bool {
        var success = true
        ioQueue.sync {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil
            ) else {
                success = false
                return
            }
            var removed: Int64 = 0
            for url in files where url.lastPathComponent.hasPrefix("cardimg-") {
                removed += fileSize(at: url)
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    success = false
                }
            }
            if removed > 0 { AppCache.noteReaderBytesChanged(by: -removed) }
        }
        return success
    }

    struct CachedDpPanel: Codable {
        let bookUrl: String
        let comments: [DpComment]
        let total: Int
        let all: Int
        let img: Int
        let audio: Int
        let hasMore: Bool
        let savedAt: TimeInterval?
        let identity: String?
        let version: String?
        let index: Int?
        let paragraph: Int?
        let panelURLHash: String?

        init(bookUrl: String, comments: [DpComment], total: Int, all: Int, img: Int,
             audio: Int, hasMore: Bool, savedAt: TimeInterval? = nil,
             identity: String? = nil, version: String? = nil, index: Int? = nil,
             paragraph: Int? = nil, panelURLHash: String? = nil) {
            self.bookUrl = bookUrl
            self.comments = comments
            self.total = total
            self.all = all
            self.img = img
            self.audio = audio
            self.hasMore = hasMore
            self.savedAt = savedAt
            self.identity = identity
            self.version = version
            self.index = index
            self.paragraph = paragraph
            self.panelURLHash = panelURLHash
        }

        func isFresh(tab: String, now: Date = Date()) -> Bool {
            guard let savedAt, savedAt > 0 else { return false }
            let ttl = tab == "raw" ? ReaderCache.rawPanelTTL : ReaderCache.panelTTL
            return now.timeIntervalSince1970 - savedAt < ttl
        }
    }

    static func saveDpPanel(bookUrl: String, index: Int, paragraph: Int,
                            tab: String, sort: String, comments: [DpComment],
                            total: Int, counts: DpCounts, hasMore: Bool,
                            identity: String, panelURL: String? = nil) {
        let normalizedComments = DpComment.normalized(comments)
        let normalizedCounts = counts.normalized
        let savedAt = Date().timeIntervalSince1970
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let payload = CachedDpPanel(
            bookUrl: bookUrl,
            comments: normalizedComments,
            total: max(0, total),
            all: normalizedCounts.all,
            img: normalizedCounts.img,
            audio: normalizedCounts.audio,
            hasMore: hasMore,
            savedAt: savedAt,
            identity: identity,
            version: commentCacheVersion,
            index: index,
            paragraph: paragraph,
            panelURLHash: hash([panelURL ?? ""])
        )
        let key = panelKey(bookUrl: bookUrl, index: index, paragraph: paragraph, tab: tab, sort: sort,
                           identity: identity, panelURL: panelURL)
        rememberKey(key, cost: normalizedComments.count * 512, object: PanelBox(payload))
        let target = file([commentCacheVersion, identity, bookUrl, "panel", String(index),
                           String(paragraph), tab, sort, hash([panelURL ?? ""])])
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            guard let data = try? JSONEncoder().encode(payload) else { return }
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func loadDpPanel(bookUrl: String, index: Int, paragraph: Int,
                            tab: String, sort: String, identity: String,
                            panelURL: String? = nil) -> CachedDpPanel? {
        let key = panelKey(bookUrl: bookUrl, index: index, paragraph: paragraph, tab: tab, sort: sort,
                           identity: identity, panelURL: panelURL)
        if let box = memoryCache.object(forKey: key as NSString) as? PanelBox,
           box.panel.identity == identity,
           box.panel.version == commentCacheVersion {
            return normalizedPanel(box.panel)
        }
        let target = file([commentCacheVersion, identity, bookUrl, "panel", String(index),
                           String(paragraph), tab, sort, hash([panelURL ?? ""])])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(CachedDpPanel.self, from: data),
              payload.bookUrl == bookUrl,
              payload.identity == identity,
              payload.version == commentCacheVersion,
              payload.index == index,
              payload.paragraph == paragraph,
              payload.panelURLHash == hash([panelURL ?? ""]) else { return nil }
        let normalized = normalizedPanel(payload)
        rememberKey(key, cost: data.count, object: PanelBox(normalized))
        return normalized
    }

    private static func normalizedPanel(_ panel: CachedDpPanel) -> CachedDpPanel {
        CachedDpPanel(
            bookUrl: panel.bookUrl,
            comments: DpComment.normalized(panel.comments),
            total: max(0, panel.total),
            all: max(0, panel.all),
            img: max(0, panel.img),
            audio: max(0, panel.audio),
            hasMore: panel.hasMore,
            savedAt: panel.savedAt,
            identity: panel.identity,
            version: panel.version,
            index: panel.index,
            paragraph: panel.paragraph,
            panelURLHash: panel.panelURLHash
        )
    }

    // MARK: - 异步读缓存（避免 MainActor 同步读盘/解码）

    static func loadDPAsync(bookUrl: String, index: Int, identity: String) async -> DPCacheEntry? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: loadDP(bookUrl: bookUrl, index: index, identity: identity))
            }
        }
    }

    static func loadDiscussionsAsync(bookUrl: String, index: Int, identity: String) async -> DiscussionsCacheEntry? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: loadDiscussions(bookUrl: bookUrl, index: index, identity: identity))
            }
        }
    }

    static func loadDpPanelAsync(bookUrl: String, index: Int, paragraph: Int,
                                 tab: String, sort: String, identity: String,
                                 panelURL: String? = nil) async -> CachedDpPanel? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: loadDpPanel(
                    bookUrl: bookUrl, index: index, paragraph: paragraph,
                    tab: tab, sort: sort, identity: identity, panelURL: panelURL
                ))
            }
        }
    }

    static func loadRawChapterAsync(bookUrl: String, index: Int, identity: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: loadRawChapter(bookUrl: bookUrl, index: index, identity: identity))
            }
        }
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
        generationStore.bumpAll()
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
        generationStore.bumpAll()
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
