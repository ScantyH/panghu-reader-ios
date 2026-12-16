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
        /// 写入时刻（秒）：内存命中也能判新鲜度，不必为查 TTL 读盘。
        /// 0 = 未知（旧路径迁移），一律按过期种子处理、后台刷新。
        let savedAt: TimeInterval
        init(title: String, text: String, savedAt: TimeInterval = 0) {
            self.title = title; self.text = text; self.savedAt = savedAt
        }
    }
    private final class StringBox {
        let value: String
        let savedAt: TimeInterval
        init(_ value: String, savedAt: TimeInterval = 0) {
            self.value = value; self.savedAt = savedAt
        }
    }
    private final class TOCBox {
        let chapters: [Chapter]
        let savedAt: TimeInterval
        init(_ chapters: [Chapter], savedAt: TimeInterval = 0) {
            self.chapters = chapters; self.savedAt = savedAt
        }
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
        "panel|\(commentCacheVersion)|\(identity)|\(bookUrl)|\(index)|\(paragraph)|\(tab)|\(sort)" // 1.9.153：不绑面板地址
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

    // MARK: - 缓存新鲜度（统一口径：过期只判「要不要后台刷新」，永不删种子）
    //
    // 孤岛手感口径：有缓存先同帧上屏（零等待），新鲜与否只决定后台
    // 要不要刷新、刷新结果怎么并。load* 一律返回过期种子，不因过期
    // 丢弃/删除（删种子 = 空白等待，是旧毛病）；isFresh/needsRefresh
    // 是唯一过期判定入口，调用方不要再各自拿 savedAt 手算。
    // TTL 取舍：评论变化快给小时级，正文/目录变化慢给天级；
    // 空条目/不完整条目永不新鲜（没拉到不许挡重拉，防气泡整章消失），
    // 但非空不完整条目仍可作种子上屏。

    /// 缓存种类：TTL 的唯一登记处，新增缓存先在这里登记再用。
    enum CacheKind: String, CaseIterable {
        case chapter      // 清洗后正文
        case toc          // 目录
        case rawChapter   // 原始正文（含段评标记）
        case dp           // 段评 markers/cards
        case discussions  // 热评/本章说
        case panel        // 段评面板首屏

        var ttl: TimeInterval {
            switch self {
            case .chapter, .rawChapter: return ReaderCache.chapterTTL
            case .toc: return ReaderCache.tocTTL
            case .dp: return ReaderCache.dpTTL
            case .discussions: return ReaderCache.discussionsTTL
            case .panel: return ReaderCache.panelTTL
            }
        }
    }

    /// 正文 TTL 7 天：书源修订/纠错后最迟一周内后台刷新换新文；
    /// 过期正文照常上屏，只触发后台静默刷新，不挡开读。
    static let chapterTTL: TimeInterval = 7 * 24 * 60 * 60
    /// 目录 TTL 1 天：新章发布后最迟一天内后台对新目录；
    /// 过期目录照常上屏定位，后台刷新采纳规则不变。
    static let tocTTL: TimeInterval = 24 * 60 * 60
    /// 原始正文与正文同寿（同一章的两种形态，刷新节奏一致）。
    static let rawChapterTTL: TimeInterval = chapterTTL
    /// 段评 markers TTL 6 小时：新段评/条数变化半天内后台复核反映。
    static let dpTTL: TimeInterval = 6 * 60 * 60
    /// 热评/本章说 TTL 6 小时：与段评同节奏，删除/新热评靠权威刷新反映。
    static let discussionsTTL: TimeInterval = 6 * 60 * 60
    /// 面板首屏 TTL 3 小时：打开面板的评论比气泡更讲究新，短一档。
    static let panelTTL: TimeInterval = 3 * 60 * 60
    /// 兼容旧调用点的正文过期阈值（ReaderView 静默刷新/目录采纳在用）：
    /// 等于 chapterTTL，不再是永久有效；目录判定请迁 tocTTL/tocFreshness。
    static let staleAfter: TimeInterval = chapterTTL

    /// 一份缓存的新鲜度结论。state 四态：
    /// missing 无缓存 / fresh 新鲜可跳过刷新 / stale 过期种子 /
    /// incomplete 空或不完整（没拉齐，必须继续补拉）。
    /// stale/incomplete 的非空条目 isUsableAsSeed=true：先上屏、后台刷新。
    struct CacheFreshness: Equatable {
        enum State: Equatable {
            case missing, fresh, stale, incomplete
        }
        let state: State
        /// 缓存年龄（秒）；savedAt 未知（旧缓存无时间戳）时为 nil，
        /// 按过期处理但不编造年龄。
        let age: TimeInterval?
        let ttl: TimeInterval
        let hasContent: Bool

        var isFresh: Bool { state == .fresh }
        /// 要不要发后台刷新：除 fresh 外都要（missing 是前台拉取）。
        var needsRefresh: Bool { state != .fresh }
        /// 能否先上屏：只要有非空内容，过期/不完整都可作种子。
        var isUsableAsSeed: Bool { hasContent && state != .missing }
    }

    /// 统一新鲜度判定（唯一入口）。hasContent/isComplete 由条目自身
    /// 口径给出（空、不完整永不新鲜）；savedAt 为 nil/0/非有限值
    /// 视为未知年龄：有内容按 stale 种子、无内容按 missing。
    /// savedAt 在未来（时钟回拨）年龄钳到 0，不误判过期。
    static func freshness(kind: CacheKind, savedAt: TimeInterval?,
                          hasContent: Bool = true, isComplete: Bool = true,
                          now: Date = Date()) -> CacheFreshness {
        let ttl = kind.ttl
        guard let savedAt, savedAt > 0, savedAt.isFinite else {
            return CacheFreshness(
                state: hasContent ? .stale : .missing,
                age: nil, ttl: ttl, hasContent: hasContent)
        }
        let age = max(0, now.timeIntervalSince1970 - savedAt)
        if !hasContent || !isComplete {
            return CacheFreshness(state: .incomplete, age: age,
                                  ttl: ttl, hasContent: hasContent)
        }
        return CacheFreshness(state: age <= ttl ? .fresh : .stale,
                              age: age, ttl: ttl, hasContent: true)
    }

    /// freshness 的布尔便捷版（与条目 isFresh 同口径）。
    static func isFresh(kind: CacheKind, savedAt: TimeInterval?,
                        hasContent: Bool = true, isComplete: Bool = true,
                        now: Date = Date()) -> Bool {
        freshness(kind: kind, savedAt: savedAt, hasContent: hasContent,
                  isComplete: isComplete, now: now).isFresh
    }

    /// 写入模式：种子合并 vs 权威刷新，删除能否反映全看这里。
    /// - mergeSeed（现有 save* 默认）：只增不减，空/变少不冲掉种子，
    ///   防批量失败/部分结果把已上屏的卡弄消失；代价是真删除不反映。
    /// - authoritative（save*Authoritative）：调用方已确认整份拉取成功
    ///   （整章/整段完整结果）时整份替换，变少/变空/评论删除如实反映；
    ///   完整性不达标时各入口自动降级 mergeSeed，部分结果永不删种子。
    enum CacheWriteMode {
        case mergeSeed, authoritative
    }

    /// 段评/热评缓存口径：非空只作种子上屏，不再「非空即永久新鲜」。
    /// DP 条目带 complete 标记（整章 markers 一次拉齐才 true，见
    /// DPCacheEntry.isFresh）；旧缓存无标记一律种子、后台重拉 markers
    /// 补齐后段。热评条目 complete 只认实际覆盖（见
    /// validatedDiscussionsEntry / saveDiscussions），部分结果
    /// isFresh=false 促使调用方继续补拉，不停在缓存子集上。
    /// 1.9.95：评论拉取失败后的延迟重试间隔（模板口径 30 秒）——
    /// 段评空结果重试与热评/本章说失败重试共用，每章 + 每份指纹最多一次。
    static let commentFailureRetryDelay: TimeInterval = 30

    /// 段评缓存条目。loadDP 不替调用方丢弃种子条目（过期也返回）：
    /// 先上屏展示，是否可跳过后台刷新由 isFresh()/freshness() 决定
    /// （complete + 非空 + 未超 dpTTL）。
    struct DPCacheEntry {
        let markers: [DpMarker]
        let cards: [DpCard]
        let savedAt: TimeInterval
        let identity: String
        /// 整章 markers 是否一次拉齐。旧缓存/别名认领无此标记时
        /// 为 false：非空子集只作种子，绝不当齐全挡住重拉补后段。
        let complete: Bool
        init(markers: [DpMarker], cards: [DpCard], savedAt: TimeInterval,
             identity: String, complete: Bool = false) {
            self.markers = markers
            self.cards = cards
            self.savedAt = savedAt
            self.identity = identity
            self.complete = complete
        }
        var isEmpty: Bool { markers.isEmpty && cards.isEmpty }
        /// 统一新鲜度：complete + markers 非空 + 未超 dpTTL 才新鲜。
        /// 空条目永不新鲜（上次没拉到不许挡重拉，气泡/热评会整章
        /// 消失）；非空子集/过期条目同样不新鲜，但种子照常上屏、
        /// 后台重拉整章 markers 补齐（权威结果走 saveDPAuthoritative）。
        func freshness(now: Date = Date()) -> CacheFreshness {
            // 问题7：空条目永不新鲜——complete 的空包可能是
            // 正文到达前假空落盘的毒包，算 fresh 会挡住复核、
            // 整章评论消失。与上方注释口径一致。
            ReaderCache.freshness(kind: .dp, savedAt: savedAt,
                                  hasContent: !markers.isEmpty,
                                  isComplete: complete, now: now)
        }
        func isFresh(now: Date = Date()) -> Bool { freshness(now: now).isFresh }
        /// 过期/不完整但非空：可同帧上屏且必须后台刷新。
        var isUsableAsSeed: Bool { !markers.isEmpty || !cards.isEmpty }
        func needsRefresh(now: Date = Date()) -> Bool {
            freshness(now: now).needsRefresh
        }
    }

    /// 热评/讨论缓存条目。complete=false 表示有段失败/html-only/不支持，
    /// 只能作部分结果展示，不能冒充精确 Top-3；完整非空条目超
    /// discussionsTTL 后 isFresh=false（种子照常上屏、后台权威刷新，
    /// 评论删除靠替换反映），部分结果同样 isFresh=false 后台补齐。
    struct DiscussionsCacheEntry {
        let discussions: [ParagraphDiscussion]
        let savedAt: TimeInterval
        let identity: String
        let markerFingerprint: String
        let complete: Bool
        let failedParagraphs: [Int]
        /// 统一新鲜度：complete（实际覆盖判定见
        /// validatedDiscussionsEntry）+ 无失败段 + 非空 + 未超
        /// discussionsTTL 才新鲜；空/部分/过期均为 false 只作种子，
        /// 调用方后台补拉，补拉失败/返回空不覆盖本条目。
        func freshness(now: Date = Date()) -> CacheFreshness {
            ReaderCache.freshness(
                kind: .discussions, savedAt: savedAt,
                hasContent: !discussions.isEmpty,
                isComplete: complete, now: now)
        }
        func isFresh(now: Date = Date()) -> Bool { freshness(now: now).isFresh }
        var isUsableAsSeed: Bool { !discussions.isEmpty }
        func needsRefresh(now: Date = Date()) -> Bool {
            freshness(now: now).needsRefresh
        }
    }

    /// marker 集合指纹：段号、条数、面板 URL 任一变化，旧 Top-3 都不再精确。
    static func markerFingerprint(_ markers: [DpMarker]) -> String {
        hash(DpMarker.normalized(markers).map {
            "\($0.paragraph)|\($0.count)|\($0.url ?? "")|\($0.hot ? 1 : 0)|\($0.key ?? "")"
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

    // MARK: - 阶段 C：章级数据包 ChapterPack
    //
    // 一章一份包：正文 + markers + cards + discussions 同包落盘
    // Application Support/PanghuReader/ChapterPacks（系统不自动清，
    // 不像 Library/Caches 存储紧张时整目录被删），内存 LRU 保最近
    // 12 章。读路径：内存盒 → 包（LRU/磁盘）→ 旧 Caches 文件；
    // 旧文件命中时顺手写包迁移，读不到回退 nil 由调用方重拉，不崩。
    // 写路径双写：旧 Caches 文件照旧写（chapterCounts/AppCache 记账/
    // evictOldest 口径不变），包同步更新并报字节增量给 AppCache；
    // 代价是正文/评论在盘上存两份，换旧路径零破坏。包文件计入
    // files()/readerBytes()，超限时 evictOldest 可逐出最旧包文件
    // （LRU 里还有副本，下次写该章时重新落盘）。
    // 包按 (bookUrl, index) 一份：正文带 convert、评论带 identity，
    // 读时校验变体匹配，不匹配回退旧文件（旧文件按变体分文件存）；
    // 切源清评论只剥包内评论字段，正文保留。

    /// DpCard 只有 Decodable，包内用这份 Codable 镜像存卡片引用
    /// （卡片原图仍走 cardimg- 磁盘缓存，不进包）。
    struct ChapterPackCard: Codable {
        var paragraph: Int
        var src: String
        var alt: String
    }

    /// AuthorNote 只有 Decodable，包内用 Codable 镜像存作者说。
    struct ChapterPackAuthorNote: Codable {
        var text: String
        var time: Int
        var timeText: String
        var images: [String]
        var user: String
        var avatar: String

        init(_ note: AuthorNote) {
            text = note.text; time = note.time; timeText = note.timeText
            images = note.images; user = note.user; avatar = note.avatar
        }
        var authorNote: AuthorNote {
            AuthorNote(text: text, time: time, timeText: timeText,
                       images: images, user: user, avatar: avatar)
        }
    }

    /// 章级数据包（internal，供调用方整包读上屏；字段可选 = 该部分
    /// 还没拉到/已被清，与「拉到了但是空」靠 *SavedAt 是否为 nil 区分）。
    struct ChapterPack: Codable {
        var version: Int = 1
        var bookUrl: String
        var index: Int
        /// 正文部分（convert 为简繁变体，空 = 原文）。
        var title: String?
        var text: String?
        var convert: String = ""
        var chapterSavedAt: TimeInterval?
        /// 评论部分（identity 为来源身份，切源后旧评论不命中）。
        var identity: String?
        var markers: [DpMarker]?
        var cards: [ChapterPackCard]?
        var dpSavedAt: TimeInterval?
        /// DP markers 是否整章拉齐（旧包无此字段 = 未知，只作种子）。
        var dpComplete: Bool?
        var discussions: [ParagraphDiscussion]?
        var discussionsSavedAt: TimeInterval?
        var markerFingerprint: String?
        /// discussions 本身是否完整（无失败段）。
        var discussionsComplete: Bool = false
        var failedParagraphs: [Int] = []
        /// 作者说组（整章交付工单）：材料 + 结算时刻进包，
        /// 冷启动整包首帧含作者说；authorSavedAt 非 nil =
        /// 已结算（有内容或真空），旧包无字段 = 未结算。
        var authorNote: ChapterPackAuthorNote?
        var authorNoteComments: [DpComment]?
        var authorSavedAt: TimeInterval?
        /// 整包完整度：正文 + 段评 + 完整热评都齐。
        var complete: Bool = false
        /// 包最后一次更新时间。
        var savedAt: TimeInterval = 0

        var dpCards: [DpCard] {
            (cards ?? []).map { DpCard(paragraph: $0.paragraph, src: $0.src, alt: $0.alt) }
        }
        var hasContent: Bool {
            (text?.isEmpty == false) || dpSavedAt != nil
                || discussionsSavedAt != nil || authorSavedAt != nil
        }
        mutating func refreshComplete() {
            // 章包认领一致性校验：complete/discussionsComplete 只认
            // 「非空 + 无失败段 + 已知 markers 全覆盖」。旧包里
            // complete=true 但 failed 非空、讨论为空、或后段没覆盖
            // 的，一律降为不完整，调用方据此继续补拉，不再停在
            // 前面几页。markers 未知（nil/空）时无法核覆盖，只查
            // 非空与 failed，不凭空降级。
            // 只认实际覆盖升降：覆盖全段+无失败升完整（后台批量补齐
            // 落盘后旧标记不挡定稿），覆盖不全/有失败降不完整。
            // markers 未知时不凭空升降，只查非空与 failed。
            // 孤岛结算口径：单段失败记 failedParagraphs 即算
            // 该段结算，complete 不要求全覆盖、不要求无失败段；
            // 每段或覆盖或失败登记即齐。markers 真空已结算
            // （dpComplete 且空）同样算齐，不永久未齐。
            let covered = ParagraphDiscussion.hotCoveredParagraphs(discussions ?? [])
            let settled = covered.union(failedParagraphs)
            let expected = Set((markers ?? []).map(\.paragraph))
            if discussionsSavedAt == nil {
                discussionsComplete = false
            } else if expected.isEmpty {
                discussionsComplete = dpComplete == true
            } else {
                discussionsComplete = expected.isSubset(of: settled)
            }
            complete = (text?.isEmpty == false) && dpComplete == true
                && discussionsSavedAt != nil && discussionsComplete
        }

        // 章包各部分新鲜度（集成者同帧上屏后据此排后台刷新）：
        // complete 只管「齐不齐」，freshness 管「旧不旧」，两者分开判。
        // 真无评论的章 complete 永假、needsRefresh 永真，属既有口径：
        // 调用方靠三态 settled 停拉，不要只看这里无限重试。
        func chapterFreshness(now: Date = Date()) -> CacheFreshness {
            ReaderCache.freshness(kind: .chapter, savedAt: chapterSavedAt,
                                  hasContent: text?.isEmpty == false, now: now)
        }
        func dpFreshness(now: Date = Date()) -> CacheFreshness {
            ReaderCache.freshness(kind: .dp, savedAt: dpSavedAt,
                                  hasContent: !(markers ?? []).isEmpty
                                      || dpComplete == true,
                                  isComplete: dpComplete == true, now: now)
        }
        func discussionsFreshness(now: Date = Date()) -> CacheFreshness {
            ReaderCache.freshness(
                kind: .discussions, savedAt: discussionsSavedAt,
                hasContent: !(discussions ?? []).isEmpty
                    || discussionsComplete,
                isComplete: discussionsComplete,
                now: now)
        }
        /// 整包新鲜：齐全且正文/段评/热评都未过期，才可跳过后台刷新。
        func isFresh(now: Date = Date()) -> Bool {
            complete && chapterFreshness(now: now).isFresh
                && dpFreshness(now: now).isFresh
                && discussionsFreshness(now: now).isFresh
        }
        func needsRefresh(now: Date = Date()) -> Bool { !isFresh(now: now) }
    }

    private static var packRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("PanghuReader/ChapterPacks", isDirectory: true)
    }

    private static func packKey(bookUrl: String, index: Int) -> String {
        "pack|\(bookUrl)|\(index)"
    }

    private static func packFile(bookUrl: String, index: Int) -> URL {
        packRoot.appendingPathComponent(hash(["chapterPack-v1", bookUrl, String(index)]) + ".json")
    }

    /// 包内存 LRU（约 12 章）：锁保护，存值类型副本，调用方拿到的是
    /// 快照，改包必须经 update 在锁内完成，避免并发读改写互相覆盖。
    private final class PackStore: @unchecked Sendable {
        private let lock = NSLock()
        private var packs: [String: ChapterPack] = [:]
        private var order: [String] = []
        private let capacity = 12

        func get(_ key: String) -> ChapterPack? {
            lock.lock(); defer { lock.unlock() }
            guard let pack = packs[key] else { return nil }
            order.removeAll { $0 == key }
            order.append(key)
            return pack
        }

        func set(_ key: String, _ pack: ChapterPack) {
            lock.lock(); defer { lock.unlock() }
            packs[key] = pack
            order.removeAll { $0 == key }
            order.append(key)
            while order.count > capacity {
                packs.removeValue(forKey: order.removeFirst())
            }
        }

        /// 锁内读-改-写：transform 必须是纯字段修改，不得回调
        /// ReaderCache（会重入锁/触发 IO）。返回改后的包快照；
        /// transform 后包无内容时自动移出 LRU 并返回 nil（调用方删盘）。
        func update(_ key: String, bookUrl: String, index: Int,
                    _ transform: (inout ChapterPack) -> Void) -> ChapterPack? {
            lock.lock()
            var pack = packs[key] ?? ChapterPack(bookUrl: bookUrl, index: index)
            transform(&pack)
            pack.savedAt = Date().timeIntervalSince1970
            pack.refreshComplete()
            let result: ChapterPack?
            if pack.hasContent {
                packs[key] = pack
                order.removeAll { $0 == key }
                order.append(key)
                while order.count > capacity {
                    packs.removeValue(forKey: order.removeFirst())
                }
                result = pack
            } else {
                packs.removeValue(forKey: key)
                order.removeAll { $0 == key }
                result = nil
            }
            lock.unlock()
            return result
        }

        func removeAll() {
            lock.lock(); defer { lock.unlock() }
            packs.removeAll()
            order.removeAll()
        }

        /// 对满足条件的包逐个 transform（清评论等批量剥离）；
        /// 返回每包改后快照（nil = 已空、需删盘）供调用方落盘。
        func updateMatching(_ predicate: (ChapterPack) -> Bool,
                            _ transform: (inout ChapterPack) -> Void) -> [(key: String, pack: ChapterPack?)] {
            lock.lock()
            var results: [(key: String, pack: ChapterPack?)] = []
            for key in Array(packs.keys) {
                guard var pack = packs[key], predicate(pack) else { continue }
                transform(&pack)
                pack.savedAt = Date().timeIntervalSince1970
                pack.refreshComplete()
                if pack.hasContent {
                    packs[key] = pack
                    results.append((key, pack))
                } else {
                    packs.removeValue(forKey: key)
                    order.removeAll { $0 == key }
                    results.append((key, nil))
                }
            }
            lock.unlock()
            return results
        }
    }
    private static let packStore = PackStore()

    /// 包快照异步落盘（ioQueue 串行，与旧文件写同队列保序）。
    /// 捕获 "*" 代次：clear()/clear(bookUrl:) 的 bumpAll 使清理前
    /// 排队的包写失效，不在删除后复活（代价是同批其它书的排队包写
    /// 一并丢弃，旧文件仍在、下次读迁移补包）。
    private static func persistPack(_ pack: ChapterPack) {
        let generation = generationStore.current("*")
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: "*") else { return }
            // 执行时 LRU 里已有更新版（如排队期间又 save/剥离过）就写
            // 最新版，旧快照不盖新状态；LRU 已淘汰则写捕获的快照。
            let latest = packStore.get(packKey(bookUrl: pack.bookUrl, index: pack.index))
            let toWrite = latest.flatMap { $0.savedAt >= pack.savedAt ? $0 : nil } ?? pack
            try? FileManager.default.createDirectory(at: packRoot, withIntermediateDirectories: true)
            let target = packFile(bookUrl: toWrite.bookUrl, index: toWrite.index)
            guard let data = try? JSONEncoder().encode(toWrite) else { return }
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    /// 包文件异步删除（ioQueue 保序：排在先前包写之后、后续包写之前）。
    private static func deletePackFile(bookUrl: String, index: Int) {
        ioQueue.async {
            let target = packFile(bookUrl: bookUrl, index: index)
            let size = fileSize(at: target)
            try? FileManager.default.removeItem(at: target)
            if size > 0 { AppCache.noteReaderBytesChanged(by: -size) }
        }
    }

    /// 改包并落盘：transform 纯字段修改；包变空则删盘。
    /// 改前先 loadChapterPack 把盘上包种进 LRU——否则重启后首写
    /// （如只写段评）会用半包覆盖盘上整包、丢正文。迁移路径刚查过
    /// 包未命中时传 seedFromDisk=false 省一次读盘。
    private static func updatePack(bookUrl: String, index: Int, seedFromDisk: Bool = true,
                                   _ transform: (inout ChapterPack) -> Void) {
        if seedFromDisk { _ = loadChapterPack(bookUrl: bookUrl, index: index) }
        if let pack = packStore.update(packKey(bookUrl: bookUrl, index: index),
                                       bookUrl: bookUrl, index: index, transform) {
            persistPack(pack)
        } else {
            deletePackFile(bookUrl: bookUrl, index: index)
        }
    }

    /// 读包：LRU → 磁盘（解码失败/书章不符返回 nil，调用方回退旧文件）。
    /// 磁盘命中回填 LRU。同步读盘与旧 load* 同口径（单文件小）。
    /// 1.9.144 B：本书全部有数据缓存的章号（扫章包目录）——
    /// 全缓存章预排版队列的枚举入口（已读/预加载/手动缓存/离线
    /// 下载落包的章都在内；旧 Caches 章读时迁移入包后补排）。
    static func cachedChapterIndexes(bookUrl: String) -> [Int] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: packRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        var indexes: [Int] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let pack = try? JSONDecoder().decode(ChapterPack.self, from: data),
                  pack.bookUrl == bookUrl, pack.text?.isEmpty == false else { continue }
            indexes.append(pack.index)
        }
        return indexes.sorted()
    }

    static func loadChapterPack(bookUrl: String, index: Int) -> ChapterPack? {
        let key = packKey(bookUrl: bookUrl, index: index)
        if let pack = packStore.get(key) {
            // 认领前先过一致性校验（见 refreshComplete）：返回副本
            // 已降级，LRU 原包在下次 update 时一并清洗落盘；
            // 不回写 LRU，避免与并发 update 互相覆盖。
            var validated = pack
            validated.refreshComplete()
            return validated
        }
        let target = packFile(bookUrl: bookUrl, index: index)
        guard let data = try? Data(contentsOf: target),
              var pack = try? JSONDecoder().decode(ChapterPack.self, from: data),
              pack.version == 1, pack.bookUrl == bookUrl, pack.index == index else { return nil }
        pack.refreshComplete()
        packStore.set(key, pack)
        return pack
    }

    /// 剥掉包内段评字段（clearDP / identity 变更时用）。
    private static func stripPackDP(_ pack: inout ChapterPack) {
        pack.markers = nil
        pack.cards = nil
        pack.dpSavedAt = nil
        pack.dpComplete = nil
        if pack.discussionsSavedAt == nil, pack.authorSavedAt == nil {
            pack.identity = nil
        }
    }

    /// 剥掉包内热评字段（identity 变更时用）。
    private static func stripPackDiscussions(_ pack: inout ChapterPack) {
        pack.discussions = nil
        pack.discussionsSavedAt = nil
        pack.markerFingerprint = nil
        pack.discussionsComplete = false
        pack.failedParagraphs = []
        if pack.dpSavedAt == nil, pack.authorSavedAt == nil {
            pack.identity = nil
        }
    }

    /// 剥掉包内作者说字段（切源/清评论用）。
    private static func stripPackAuthor(_ pack: inout ChapterPack) {
        pack.authorNote = nil
        pack.authorNoteComments = nil
        pack.authorSavedAt = nil
        if pack.dpSavedAt == nil, pack.discussionsSavedAt == nil {
            pack.identity = nil
        }
    }

    /// 剥掉包内全部评论字段（切源/清评论用）；正文保留。
    private static func stripPackComments(_ pack: inout ChapterPack) {
        stripPackDP(&pack)
        stripPackDiscussions(&pack)
        stripPackAuthor(&pack)
        pack.identity = nil
    }

    /// 作者说组结算落章包（整章交付）：成功含真空都记
    /// authorSavedAt，冷启动整包首帧含作者说。包里已有
    /// 异源段评/热评时不串写、不抢 identity（等同源组
    /// 结算后下一次作者说拉取再落包）。
    static func saveAuthorNote(bookUrl: String, index: Int,
                               identity: String, note: AuthorNote?,
                               comments: [DpComment]) {
        registerIdentityAlias(identity)
        updatePack(bookUrl: bookUrl, index: index) { pack in
            let hasOtherSourceComments =
                (pack.dpSavedAt != nil || pack.discussionsSavedAt != nil)
                && !sameCommentSource(pack.identity, identity)
            guard !hasOtherSourceComments else { return }
            pack.identity = identity
            pack.authorNote = note.map(ChapterPackAuthorNote.init)
            pack.authorNoteComments = comments
            pack.authorSavedAt = Date().timeIntervalSince1970
        }
    }

    // MARK: - 阶段 A 合并规则（种子合并只增不减 / 权威刷新整份替换）
    //
    // 种子合并（mergeSeed）：网络/后台刷新返回空或明显变少时不许把
    // 已有非空缓存冲掉：markers 按段取并集、条数取大（同段取 count
    // 大的一份，url 随之）；cards 按 (段,图) 并集；discussions 按段
    // 并集、评论按 ID 去重合并。这是「卡不消失」优先于「条数实时」。
    // 权威刷新（authoritative，save*Authoritative）：调用方确认整份
    // 拉取成功后整份替换，评论真被删/条数真变少/书源改文如实反映；
    // 部分结果/失败绝不走权威（各入口完整性不达标自动降级种子合并）。

    private static func mergedMarkers(old: [DpMarker], new: [DpMarker]) -> [DpMarker] {
        var byParagraph: [Int: DpMarker] = [:]
        for marker in DpMarker.normalized(old) + DpMarker.normalized(new) {
            if let existing = byParagraph[marker.paragraph] {
                // 条数取大；并列时优先带 url 的（面板可打开）。
                if marker.count > existing.count
                    || (marker.count == existing.count && existing.url == nil && marker.url != nil) {
                    byParagraph[marker.paragraph] = marker
                }
            } else {
                byParagraph[marker.paragraph] = marker
            }
        }
        return byParagraph.keys.sorted().compactMap { byParagraph[$0] }
    }

    private static func mergedDiscussions(old: [ParagraphDiscussion],
                                          new: [ParagraphDiscussion]) -> [ParagraphDiscussion] {
        let markers = mergedMarkers(old: old.map(\.marker), new: new.map(\.marker))
        let markerByParagraph = Dictionary(uniqueKeysWithValues: markers.map { ($0.paragraph, $0) })
        let relabeled = (old + new).map { discussion in
            ParagraphDiscussion(
                marker: markerByParagraph[max(-1, discussion.marker.paragraph)] ?? discussion.marker,
                comments: discussion.comments
            )
        }
        return ParagraphDiscussion.normalized(relabeled)
    }

    /// 种子并集（供后台刷新先并后上屏）：旧种子与新结果只增不减，
    /// 新结果变少/为空也不丢已展示的气泡。真删除不要用并集，
    /// 整份成功后走 saveDPAuthoritative 整份替换。
    static func mergedMarkersForSeed(old: [DpMarker],
                                     new: [DpMarker]) -> [DpMarker] {
        mergedMarkers(old: old, new: new)
    }

    /// 种子并集：cards 按 (段,图) 去重合并，旧卡不因新结果缺失而消失。
    static func mergedCardsForSeed(old: [DpCard], new: [DpCard]) -> [DpCard] {
        DpCard.normalized(old + new)
    }

    /// 种子并集：discussions 按段并集、评论按 ID 去重合并。
    /// 真删除不要用并集，整章成功后走 saveDiscussionsAuthoritative。
    static func mergedDiscussionsForSeed(
        old: [ParagraphDiscussion],
        new: [ParagraphDiscussion]) -> [ParagraphDiscussion] {
        mergedDiscussions(old: old, new: new)
    }

    /// PF-01：繁体等转换后文本单独的缓存 key，与简体原文严格隔离。
    /// convert 为空时 key 与原来完全一致，老缓存继续有效。
    private static func chapterParts(bookUrl: String, index: Int, convert: String) -> [String] {
        convert.isEmpty
            ? [bookUrl, "chapter", String(index)]
            : [bookUrl, "chapter", String(index), convert]
    }

    /// 正文种子写：非空整份替换（书源改文靠下一次成功拉取覆盖旧文），
    /// 空写永不冲掉已有非空种子（失败/占位返回空时旧文照常上屏）。
    /// 确认整章真被删空时走 saveChapterAuthoritative。
    static func saveChapter(bookUrl: String, index: Int, title: String, text: String, convert: String = "") {
        if text.isEmpty,
           let existing = loadChapter(bookUrl: bookUrl, index: index, convert: convert),
           !existing.text.isEmpty {
            return
        }
        let savedAt = Date().timeIntervalSince1970
        // 写穿内存：随后同章的读直接命中，不用等磁盘落盘。
        rememberKey(chapterKey(bookUrl: bookUrl, index: index, convert: convert), cost: text.utf8.count,
                    object: ChapterBox(title: title, text: text, savedAt: savedAt))
        // 阶段 C：同步更新章包（空正文不覆盖包内已有正文）。
        if !text.isEmpty {
            updatePack(bookUrl: bookUrl, index: index) { pack in
                pack.title = title
                pack.text = text
                pack.convert = convert
                pack.chapterSavedAt = savedAt
            }
        }
        ioQueue.async {
            ensureFolder()
            let target = file(chapterParts(bookUrl: bookUrl, index: index, convert: convert))
            let existed = FileManager.default.fileExists(atPath: target.path)
            let payload: [String: Any] = [
                "bookUrl": bookUrl,
                "title": title,
                "text": text,
                "savedAt": savedAt,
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

    /// 正文权威刷新：调用方确认整章拉取成功后调用。非空整份替换
    /// （改文如实反映）；空表示确认真无正文，清掉该章正文种子
    /// （各 convert 变体一并清、评论保留），下次进章重新拉取，
    /// 不再拿旧文冒充。失败/超时/占位绝不走这里，走 saveChapter。
    static func saveChapterAuthoritative(bookUrl: String, index: Int,
                                         title: String, text: String,
                                         convert: String = "") {
        if text.isEmpty {
            clearChapter(bookUrl: bookUrl, index: index)
            DiagnosticsLog.shared.log(.load, "正文权威刷新为空 已清种子 章=\(index)")
            return
        }
        saveChapter(bookUrl: bookUrl, index: index, title: title,
                    text: text, convert: convert)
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
        /// 四级进度锚点（章=index + 段 + 段内 UTF-16 偏移 + 页）：
        /// 可选字段，旧格式无此四项照常解码（兼容），恢复时
        /// 按 position 派生段锚点迁移；新保存必写，之后以
        /// 锚点找页，不受评论卡入流改变分页影响。
        var anchorParagraph: Int?
        var anchorCharOffset: Int?
        var anchorPage: Int?
        var anchorPageCount: Int?
    }

    private static let localProgressPrefix = "ReaderLocalProgress."

    static func saveLocalProgress(bookUrl: String, index: Int, position: Int, chapterTitle: String, updatedAt: Int,
                                  anchorParagraph: Int? = nil, anchorCharOffset: Int? = nil,
                                  anchorPage: Int? = nil, anchorPageCount: Int? = nil) {
        // 无锚点调用方（provider 双写等）同章同 position 才
        // 保留已有锚点：position 已变（远端/书架进度落到
        // 章首等）还留旧锚点，快照就成了 position=0 +
        // 章末锚点错源，书架显 0% 进书却落最后一页。
        let existing = loadLocalProgress(bookUrl: bookUrl)
        // 单调守卫（问题1）：旧时间戳不覆盖新记录。服务端
        // 旧进度/拒写回包不能把本地快照拉回旧章，恢复目标
        // 不被一份过期记录改写；同戳允许（锚点补写）。
        if let existing, updatedAt < existing.updatedAt { return }
        let keep = (anchorParagraph == nil && existing?.index == index
                    && existing?.position == position) ? existing : nil
        let progress = LocalProgress(
            index: index, position: position, chapterTitle: chapterTitle, updatedAt: updatedAt,
            anchorParagraph: anchorParagraph ?? keep?.anchorParagraph,
            anchorCharOffset: anchorCharOffset ?? keep?.anchorCharOffset,
            anchorPage: anchorPage ?? keep?.anchorPage,
            anchorPageCount: anchorPageCount ?? keep?.anchorPageCount)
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
    /// key 与 payload 都带来源身份和版本；切源后旧 raw 不命中，
    /// 切线/换地址按别名表认领（见 loadRawChapter）。
    /// raw 种子写：非空整份替换，空写不冲掉已有非空种子；
    /// 确认真删空走 saveRawChapterAuthoritative。
    static func saveRawChapter(bookUrl: String, index: Int, raw: String, identity: String) {
        if raw.isEmpty,
           let existing = loadRawChapter(bookUrl: bookUrl, index: index, identity: identity),
           !existing.isEmpty {
            return
        }
        registerIdentityAlias(identity)
        let savedAt = Date().timeIntervalSince1970
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        rememberKey(rawKey(bookUrl: bookUrl, index: index, identity: identity),
                    cost: raw.utf8.count, object: StringBox(raw, savedAt: savedAt))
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

    /// raw 权威刷新：整章拉取成功后调用；空表示确认真无 raw，
    /// 同书源各别名一并清（防别名认领复活），下次重新拉取。
    static func saveRawChapterAuthoritative(bookUrl: String, index: Int,
                                            raw: String, identity: String) {
        guard raw.isEmpty else {
            saveRawChapter(bookUrl: bookUrl, index: index, raw: raw, identity: identity)
            return
        }
        let identities = [identity] + identityAliases(for: identity)
        for alias in identities {
            generationStore.bump(generationScope(bookUrl: bookUrl, identity: alias))
            forgetKey(rawKey(bookUrl: bookUrl, index: index, identity: alias))
        }
        let targets = identities.map {
            file([commentCacheVersion, $0, bookUrl, "raw", String(index)])
        }
        ioQueue.async {
            var removedBytes: Int64 = 0
            for target in targets {
                removedBytes += fileSize(at: target)
                try? FileManager.default.removeItem(at: target)
            }
            if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -removedBytes) }
        }
        DiagnosticsLog.shared.log(.load, "raw权威刷新为空 已清种子 章=\(index)")
    }

    /// raw 新鲜度：内存盒时间优先，其次严格/别名文件时间；
    /// 过期 raw 仍可作种子（loadRawChapter 照常返回），只判刷新。
    static func rawChapterFreshness(bookUrl: String, index: Int,
                                    identity: String,
                                    now: Date = Date()) -> CacheFreshness {
        let key = rawKey(bookUrl: bookUrl, index: index, identity: identity)
        if let box = memoryCache.object(forKey: key as NSString) as? StringBox,
           !box.value.isEmpty {
            return freshness(kind: .rawChapter,
                             savedAt: box.savedAt > 0 ? box.savedAt : nil,
                             hasContent: true, now: now)
        }
        for candidate in [identity] + identityAliases(for: identity) {
            let aliasKey = rawKey(bookUrl: bookUrl, index: index, identity: candidate)
            if let box = memoryCache.object(forKey: aliasKey as NSString) as? StringBox,
               !box.value.isEmpty {
                return freshness(kind: .rawChapter,
                                 savedAt: box.savedAt > 0 ? box.savedAt : nil,
                                 hasContent: true, now: now)
            }
            if let hit = readRawChapterFile(bookUrl: bookUrl, index: index,
                                            storedIdentity: candidate),
               !hit.raw.isEmpty {
                return freshness(kind: .rawChapter,
                                 savedAt: hit.savedAt > 0 ? hit.savedAt : nil,
                                 hasContent: true, now: now)
            }
        }
        return freshness(kind: .rawChapter, savedAt: nil,
                         hasContent: false, now: now)
    }

    /// raw 保存时间（问题7 毒包判别）：空 DP/作者说结算
    /// 时间早于 raw 保存时间 = 结算发生在正文解析之前，
    /// 是假空毒包，开章须复核一次。无 raw 返回 nil。
    static func rawChapterSavedAt(bookUrl: String, index: Int,
                                  identity: String) -> TimeInterval? {
        for candidate in [identity] + identityAliases(for: identity) {
            let key = rawKey(bookUrl: bookUrl, index: index, identity: candidate)
            if let box = memoryCache.object(forKey: key as NSString) as? StringBox,
               !box.value.isEmpty, box.savedAt > 0 {
                return box.savedAt
            }
            if let hit = readRawChapterFile(bookUrl: bookUrl, index: index,
                                            storedIdentity: candidate),
               !hit.raw.isEmpty, hit.savedAt > 0 {
                return hit.savedAt
            }
        }
        return nil
    }

    static func loadRawChapter(bookUrl: String, index: Int, identity: String) -> String? {
        // 迁移写捕获读开始时的代次：读期间发生清理（bump）时迁移写
        // 失效，不在删除后复活旧 raw。
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let key = rawKey(bookUrl: bookUrl, index: index, identity: identity)
        if let box = memoryCache.object(forKey: key as NSString) as? StringBox {
            registerIdentityAlias(identity)
            return box.value
        }
        if let hit = readRawChapterFile(bookUrl: bookUrl, index: index,
                                        storedIdentity: identity) {
            registerIdentityAlias(identity)
            rememberKey(key, cost: hit.raw.utf8.count,
                        object: StringBox(hit.raw, savedAt: hit.savedAt))
            return hit.raw
        }
        // 别名认领：切线/换地址后严格 identity 未命中，按同书源旧
        // identity 逐个试读内存/文件（文件名 hash 与内存键都按旧
        // identity 构造），命中作种子并迁移一份到新 identity。
        for alias in identityAliases(for: identity) {
            let aliasKey = rawKey(bookUrl: bookUrl, index: index, identity: alias)
            let hit: (raw: String, savedAt: TimeInterval)?
            if let box = memoryCache.object(forKey: aliasKey as NSString) as? StringBox {
                // 别名认领不续期：保留原始 savedAt，过期照常判刷新，
                // 不许切线一次就把旧 raw 洗成新鲜。
                hit = (box.value, box.savedAt)
            } else {
                hit = readRawChapterFile(bookUrl: bookUrl, index: index,
                                         storedIdentity: alias)
            }
            guard let hit else { continue }
            registerIdentityAlias(identity)
            rememberKey(key, cost: hit.raw.utf8.count,
                        object: StringBox(hit.raw, savedAt: hit.savedAt))
            migrateRawChapterFile(bookUrl: bookUrl, index: index, raw: hit.raw,
                                  identity: identity, savedAt: hit.savedAt,
                                  generation: generation)
            return hit.raw
        }
        return nil
    }

    /// 按存储 identity 读 raw 文件并校验 payload（bookUrl/identity/
    /// 版本）。过期不删、不丢：raw 是种子，过期只由
    /// rawChapterFreshness 判后台刷新（零等待口径）。
    private static func readRawChapterFile(bookUrl: String, index: Int,
                                           storedIdentity: String)
        -> (raw: String, savedAt: TimeInterval)? {
        let target = file([commentCacheVersion, storedIdentity, bookUrl, "raw", String(index)])
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["bookUrl"] as? String == bookUrl,
              object["identity"] as? String == storedIdentity,
              object["version"] as? String == commentCacheVersion,
              let raw = object["raw"] as? String else { return nil }
        let savedAt = object["savedAt"] as? TimeInterval ?? 0
        return (raw, savedAt)
    }

    /// 别名命中迁移：按新 identity 写一份 raw 文件（形状与
    /// saveRawChapter 一致，savedAt 保留原值不续期），代次守卫防复活。
    private static func migrateRawChapterFile(bookUrl: String, index: Int, raw: String,
                                              identity: String, savedAt: TimeInterval,
                                              generation: Int) {
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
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

    static func loadChapter(bookUrl: String, index: Int, convert: String = "") -> (title: String, text: String)? {
        let key = chapterKey(bookUrl: bookUrl, index: index, convert: convert)
        if let box = memoryCache.object(forKey: key as NSString) as? ChapterBox {
            return (box.title, box.text)
        }
        // 阶段 C：先查章包（Application Support，系统不清）；convert
        // 变体不符不命中，回退旧文件按变体找。
        if let pack = loadChapterPack(bookUrl: bookUrl, index: index),
           pack.convert == convert, let text = pack.text, !text.isEmpty {
            let title = pack.title ?? ""
            rememberKey(key, cost: text.utf8.count,
                        object: ChapterBox(title: title, text: text,
                                           savedAt: pack.chapterSavedAt ?? 0))
            return (title, text)
        }
        let target = file(chapterParts(bookUrl: bookUrl, index: index, convert: convert))
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String, !text.isEmpty else { return nil }
        // 1.9.89 正文先上屏：盘上有就上屏，不再按 7 天过期删除；过期正文
        // 由开读后的后台静默刷新负责更新（见 refreshChapterTextSilentlyIfStale），
        // 绝不为等新文而挡住开读。
        let title = object["title"] as? String ?? ""
        let savedAt = object["savedAt"] as? TimeInterval
        rememberKey(key, cost: text.utf8.count,
                    object: ChapterBox(title: title, text: text,
                                       savedAt: savedAt ?? 0))
        // 旧格式兼容迁移：读到旧文件顺手写包，下次走包路径。
        updatePack(bookUrl: bookUrl, index: index, seedFromDisk: false) { pack in
            // 包内已有更新的同变体正文时不回退（并发 saveChapter 刚写过）。
            if pack.convert == convert, let existing = pack.text, !existing.isEmpty,
               (pack.chapterSavedAt ?? 0) > (savedAt ?? 0) {
                return
            }
            pack.title = title
            pack.text = text
            pack.convert = convert
            pack.chapterSavedAt = savedAt ?? pack.chapterSavedAt
        }
        return (title, text)
    }

    /// 章节缓存的写入时间（秒）：用于判断盘上正文是否过期、要不要后台静默刷新。
    /// 读不到时间戳时返回 nil；新鲜度判定请走 chapterFreshness
    /// （无时间戳按过期种子处理、后台刷新，不再视为不旧）。
    static func chapterCacheSavedAt(bookUrl: String, index: Int, convert: String = "") -> TimeInterval? {
        // 内存盒优先：刚 saveChapter 还没落盘时时间也准。
        let key = chapterKey(bookUrl: bookUrl, index: index, convert: convert)
        if let box = memoryCache.object(forKey: key as NSString) as? ChapterBox,
           !box.text.isEmpty, box.savedAt > 0 {
            return box.savedAt
        }
        // 阶段 C：包内正文时间优先（与 loadChapter 命中口径一致）。
        if let pack = loadChapterPack(bookUrl: bookUrl, index: index),
           pack.convert == convert, pack.text?.isEmpty == false,
           let savedAt = pack.chapterSavedAt {
            return savedAt
        }
        let target = file(chapterParts(bookUrl: bookUrl, index: index, convert: convert))
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let savedAt = object["savedAt"] as? TimeInterval { return savedAt }
        if let mtime = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date {
            return mtime.timeIntervalSince1970
        }
        return nil
    }

    /// 正文新鲜度：有种子先上屏，needsRefresh 时后台静默刷新整份替换，
    /// 绝不为等新文挡开读。无种子 state=.missing 走前台拉取。
    static func chapterFreshness(bookUrl: String, index: Int,
                                 convert: String = "",
                                 now: Date = Date()) -> CacheFreshness {
        let hasContent = loadChapter(bookUrl: bookUrl, index: index,
                                     convert: convert)?.text.isEmpty == false
        return freshness(
            kind: .chapter,
            savedAt: hasContent
                ? chapterCacheSavedAt(bookUrl: bookUrl, index: index, convert: convert)
                : nil,
            hasContent: hasContent, now: now)
    }

    /// 段评种子落缓存（mergeSeed）：空永不覆盖非空——已有非空缓存时
    /// 空写入直接丢弃（不写盘、不更新内存、不动章包）；非空写入与旧
    /// 按段取并集、条数取大（见 mergedMarkers），刷新返回变少也不丢卡。
    /// 从未有过非空的章照旧写空条目（空永不新鲜、每次进章重拉）。
    /// 整章拉齐且要反映删除时走 saveDPAuthoritative 整份替换。
    /// key/payload 带来源身份与算法版本，本地/后端/切源后互不串味。
    static func saveDP(bookUrl: String, index: Int, markers rawMarkers: [DpMarker],
                       cards rawCards: [DpCard], identity: String) {
        saveDPInternal(bookUrl: bookUrl, index: index, markers: rawMarkers,
                       cards: rawCards, identity: identity, mode: .mergeSeed)
    }

    /// 段评权威刷新：调用方确认整章 markers 一次拉齐成功后调用，
    /// 整份替换种子——段评被删、条数变少、整章变空都如实反映，
    /// 不再靠并集把旧气泡留住。complete=false（子集/部分失败）
    /// 自动降级种子合并，部分结果永不删种子。刷新后应紧接着
    /// 权威刷新热评（saveDiscussionsAuthoritative），否则旧热评
    /// 种子还会留到下一次热评刷新。
    static func saveDPAuthoritative(bookUrl: String, index: Int,
                                    markers rawMarkers: [DpMarker],
                                    cards rawCards: [DpCard],
                                    identity: String, complete: Bool = true) {
        saveDPInternal(bookUrl: bookUrl, index: index, markers: rawMarkers,
                       cards: rawCards, identity: identity,
                       mode: complete ? .authoritative : .mergeSeed)
    }

    private static func saveDPInternal(bookUrl: String, index: Int,
                                       markers rawMarkers: [DpMarker],
                                       cards rawCards: [DpCard],
                                       identity: String, mode: CacheWriteMode) {
        registerIdentityAlias(identity)
        let newMarkers = DpMarker.normalized(rawMarkers)
        let newCards = DpCard.normalized(rawCards)
        let existing = loadDP(bookUrl: bookUrl, index: index, identity: identity)
        if mode == .mergeSeed, newMarkers.isEmpty && newCards.isEmpty,
           let existing, !existing.isEmpty {
            return
        }
        // 权威整份替换（可变少/变空）；种子合并只增不减。
        let markers = mode == .authoritative
            ? newMarkers
            : existing.map { mergedMarkers(old: $0.markers, new: newMarkers) } ?? newMarkers
        let cards = mode == .authoritative
            ? newCards
            : existing.map { DpCard.normalized($0.cards + newCards) } ?? newCards
        if mode == .authoritative {
            DiagnosticsLog.shared.log(
                .dp, "段评权威替换 章=\(index) 段 \(existing?.markers.count ?? 0)->\(markers.count)")
        }
        let savedAt = Date().timeIntervalSince1970
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        // 种子合并：本次整章 markers 非空才新置 complete；本次只有
        // 卡片/空 markers 时保留旧 complete，不降级已拉齐的标记。
        // 权威替换：complete 只认本次整份结果（变空也算拉齐，
        // 只是空条目 isFresh 仍为 false、防误挡重拉）。
        let entry = DPCacheEntry(
            markers: markers, cards: cards, savedAt: savedAt,
            identity: identity,
            complete: mode == .authoritative
                ? true
                : !markers.isEmpty
                    && (!newMarkers.isEmpty || existing?.complete == true))
        rememberKey(dpKey(bookUrl: bookUrl, index: index, identity: identity),
                    cost: markers.count * 64 + cards.count * 256,
                    object: DPBox(entry))
        // 阶段 C：同步更新章包（identity 变了先剥旧 identity 的热评）。
        updatePack(bookUrl: bookUrl, index: index) { pack in
            // 同书源只换地址/线路时保留已有热评，不剥离（阶段1）。
            if !sameCommentSource(pack.identity, identity) {
                stripPackDiscussions(&pack)
                stripPackAuthor(&pack)
            }
            pack.identity = identity
            pack.markers = markers
            pack.cards = cards.map { ChapterPackCard(paragraph: $0.paragraph, src: $0.src, alt: $0.alt) }
            pack.dpSavedAt = savedAt
            pack.dpComplete = entry.complete
        }
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            let payload: [String: Any] = [
                "bookUrl": bookUrl,
                "identity": identity,
                "version": commentCacheVersion,
                "savedAt": savedAt,
                "complete": entry.complete,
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

    // MARK: - identity 别名表（切线/换地址后按章认领）
    //
    // 孤岛口径：评论认领只看「同书源 + bookUrl + 章」，服务器地址/
    // 线路只是 identity 字符串里的易变段，不该让 panel/raw/dp/
    // discussions 整章重拉。identity 字符串本身保留兼容（文件名
    // hash、内存键、payload 都照旧带完整 identity，旧文件仍可读），
    // 另加一张持久化别名表：canonical（sameCommentSource 等价键）
    // -> 见过的完整 identity 列表（最近在前）。写入时登记，严格
    // identity 未命中时按别名逐个试读旧 identity 的内存/文件，
    // 命中作种子上屏并迁移一份到新 identity，下次严格命中。
    // 别名表损坏/丢失时降级为严格匹配（与旧行为一致），不崩不串源：
    // 试读仍校验 payload 的 bookUrl 与存储 identity，且别名必须与
    // 当前 identity 同 canonical（换书源永不认领）。

    /// 1.9.167 阶段1：identity 只把「同书源」与「换书源」分开。
    /// 服务器地址/线路变化不算换源：旧 ChapterPack 评论可按章作种子展示，
    /// 后台按新 identity 刷新合并；书源 origin/sourceID 变了才不认领，
    /// 避免切源后串旧源评论。展示认领看 (bookUrl,index)，identity 管刷新。
    static func sameCommentSource(_ lhs: String?, _ rhs: String) -> Bool {
        guard let lhs, !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        guard let a = commentSourceCanonicalKey(lhs),
              let b = commentSourceCanonicalKey(rhs) else { return false }
        return a == b
    }

    /// sameCommentSource 的等价键：剥掉易变段（后端地址/线路/
    /// sourceID），只留同书源判定段，且 server 与 local-source
    /// 两种格式共用同一键空间（全本地直连改造换 identity 格式
    /// 后，旧版 server 格式攒的段评/热评/作者说章包与 DP/
    /// discussions 文件必须能被 local-source 格式认领，否则
    /// 评论缓存等于清零重拉）：
    /// server|<地址>|<origin>|<bookUrl>[|<线路>]
    ///   -> src|<origin>|<bookUrl>
    /// local-source|<sourceID>|<bookSourceUrl>|<线路>|<bookUrl>
    ///   -> src|<bookSourceUrl>|<bookUrl>
    /// 即 origin == bookSourceUrl 且 bookUrl 相同才同源；
    /// 不同书源（origin/bookSourceUrl 不同）或不同 bookUrl
    /// 键必然不同，绝不误认。书源段或 bookUrl 为空（来源
    /// 不明）返回 nil：只认严格相等、不进别名表，宁可重拉
    /// 不串源。未知格式同样返回 nil。
    static func commentSourceCanonicalKey(_ identity: String) -> String? {
        let parts = identity.split(separator: "|", omittingEmptySubsequences: false)
            .map(String.init)
        let source: String
        let bookUrl: String
        if parts.first == "server", parts.count >= 4 {
            source = parts[2]
            bookUrl = parts[3]
        } else if parts.first == "local-source", parts.count >= 5 {
            source = parts[2]
            bookUrl = parts[4]
        } else {
            return nil
        }
        guard !source.isEmpty, !bookUrl.isEmpty else { return nil }
        return "src|\(source)|\(bookUrl)"
    }

    /// 别名表存储：Caches/ReaderCache/.identity-aliases.json（隐藏名，
    /// 与章计数索引同口径：files()/用量统计跳过，clear() 删目录时
    /// 一并消失）。锁保护内存副本，登记时同步落盘（小文件、仅新
    /// identity 或顺序变化时写）；读损坏降级空表 = 严格匹配。
    private final class IdentityAliasStore: @unchecked Sendable {
        private let lock = NSLock()
        /// nil = 还没从盘上加载。
        private var map: [String: [String]]?
        // 16：跨格式统一后同一本书的 server 旧 identity 与
        // local-source 新 identity 合并进同一 canonical 列表，
        // 上限太小会把旧 identity 挤掉、旧文件试读不到。
        private static let maxAliasesPerSource = 16
        private static let maxSources = 512

        private var fileURL: URL {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            // 与 ReaderCache.root 同目录（folderName = "ReaderCache"）。
            return base.appendingPathComponent("ReaderCache", isDirectory: true)
                .appendingPathComponent(".identity-aliases.json")
        }

        /// 锁内加载并校验：每条 identity 按当前 canonical 口径
        /// 重新归键（不信任盘上旧键）。旧版别名表以
        /// server|<origin>|<bookUrl> / local-source|<sourceID>|
        /// <bookSourceUrl>|<bookUrl> 为键，跨格式统一后旧键与
        /// 新键对不上，若按旧口径校验会把旧 server identity
        /// 整表丢弃、旧 DP/discussions/panel 文件再也试读不到；
        /// 重算归键后旧 identity 落到 src|<origin>|<bookUrl>
        /// 下，与新 local-source identity 同键可认领。算不出
        /// canonical 的 identity（未知格式/书源段为空）丢弃；
        /// 解码失败返回空表（降级严格匹配，旧文件本身不受影响）。
        private func loadLocked() -> [String: [String]] {
            if let map { return map }
            var cleaned: [String: [String]] = [:]
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
                for identities in decoded.values {
                    for identity in identities {
                        guard let canonical =
                                ReaderCache.commentSourceCanonicalKey(identity)
                        else { continue }
                        var list = cleaned[canonical] ?? []
                        guard !list.contains(identity),
                              list.count < Self.maxAliasesPerSource else { continue }
                        list.append(identity)
                        cleaned[canonical] = list
                    }
                }
            }
            map = cleaned
            return cleaned
        }

        private func persistLocked() {
            guard let map else { return }
            let url = fileURL
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(map) {
                try? data.write(to: url, options: .atomic)
            }
        }

        func register(_ identity: String) {
            guard let canonical = ReaderCache.commentSourceCanonicalKey(identity) else { return }
            lock.lock()
            defer { lock.unlock() }
            var current = loadLocked()
            var list = current[canonical] ?? []
            if list.first == identity { return }
            list.removeAll { $0 == identity }
            list.insert(identity, at: 0)
            if current[canonical] == nil, current.count >= Self.maxSources,
               let victim = current.keys.first {
                current.removeValue(forKey: victim)
            }
            current[canonical] = Array(list.prefix(Self.maxAliasesPerSource))
            map = current
            persistLocked()
        }

        /// 确保已登记但不重排：章包旧 identity 每次命中都登记时用，
        /// 已在表中直接返回，避免反复落盘把旧 identity 顶到最前。
        func ensureRegistered(_ identity: String) {
            guard let canonical = ReaderCache.commentSourceCanonicalKey(identity) else { return }
            lock.lock()
            defer { lock.unlock() }
            var current = loadLocked()
            var list = current[canonical] ?? []
            guard !list.contains(identity) else { return }
            list.append(identity)
            if current[canonical] == nil, current.count >= Self.maxSources,
               let victim = current.keys.first {
                current.removeValue(forKey: victim)
            }
            current[canonical] = Array(list.prefix(Self.maxAliasesPerSource))
            map = current
            persistLocked()
        }

        /// 同 canonical 的其它 identity（最近在前），不含自己。
        func aliases(for identity: String) -> [String] {
            guard let canonical = ReaderCache.commentSourceCanonicalKey(identity) else { return [] }
            lock.lock()
            defer { lock.unlock() }
            return (loadLocked()[canonical] ?? []).filter { $0 != identity }
        }

        func removeAll() {
            lock.lock()
            defer { lock.unlock() }
            map = [:]
            try? FileManager.default.removeItem(at: fileURL)
        }

        /// 清某本书缓存时摘掉它的别名（canonical 末段即 bookUrl）。
        func remove(bookUrl: String) {
            lock.lock()
            defer { lock.unlock() }
            var current = loadLocked()
            let doomed = current.keys.filter { $0.hasSuffix("|\(bookUrl)") }
            guard !doomed.isEmpty else { return }
            for key in doomed { current.removeValue(forKey: key) }
            map = current
            persistLocked()
        }
    }
    private static let identityAliasStore = IdentityAliasStore()

    private static func registerIdentityAlias(_ identity: String) {
        identityAliasStore.register(identity)
    }

    private static func ensureIdentityAliasRegistered(_ identity: String) {
        identityAliasStore.ensureRegistered(identity)
    }

    /// 当前 identity 的别名（同书源、不同地址/线路的旧 identity）。
    private static func identityAliases(for identity: String) -> [String] {
        identityAliasStore.aliases(for: identity)
    }

    /// DP 条目覆盖校验：complete 只认「markers 覆盖章包已知全部段」
    /// （包 markers + 热评段 + 失败段）。已知段有 markers 之外的，
    /// 说明这份 DP 是子集，降为种子（isFresh=false）逼后台重拉补齐，
    /// 不许非空子集永久冒充整章。包未知时只认条目自身 complete。
    private static func validatedDPEntry(_ entry: DPCacheEntry, bookUrl: String,
                                         index: Int, identity: String) -> DPCacheEntry {
        guard entry.complete, !entry.markers.isEmpty,
              let pack = loadChapterPack(bookUrl: bookUrl, index: index),
              sameCommentSource(pack.identity, identity) else { return entry }
        let covered = Set(entry.markers.map(\.paragraph))
        var expected = Set((pack.markers ?? []).map(\.paragraph))
        expected.formUnion((pack.discussions ?? []).map { $0.marker.paragraph })
        expected.formUnion(pack.failedParagraphs)
        guard expected.isSubset(of: covered) else {
            return DPCacheEntry(markers: entry.markers, cards: entry.cards,
                                savedAt: entry.savedAt, identity: entry.identity,
                                complete: false)
        }
        return entry
    }

    static func loadDP(bookUrl: String, index: Int, identity: String) -> DPCacheEntry? {
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let key = dpKey(bookUrl: bookUrl, index: index, identity: identity)
        if let box = memoryCache.object(forKey: key as NSString) as? DPBox,
           box.entry.identity == identity {
            registerIdentityAlias(identity)
            return validatedDPEntry(box.entry, bookUrl: bookUrl,
                                    index: index, identity: identity)
        }
        // 阶段 C：先查章包。阶段1：同书源换地址/线路也认领作种子，
        // 不再因 identity 字符串变化整章无气泡。
        if let pack = loadChapterPack(bookUrl: bookUrl, index: index),
           sameCommentSource(pack.identity, identity), let dpSavedAt = pack.dpSavedAt {
            if let packIdentity = pack.identity { ensureIdentityAliasRegistered(packIdentity) }
            registerIdentityAlias(identity)
            let entry = validatedDPEntry(DPCacheEntry(
                markers: DpMarker.normalized(pack.markers ?? []),
                cards: DpCard.normalized(pack.dpCards),
                savedAt: dpSavedAt,
                identity: identity,
                complete: pack.dpComplete ?? false
            ), bookUrl: bookUrl, index: index, identity: identity)
            rememberKey(key, cost: entry.markers.count * 64 + entry.cards.count * 256,
                        object: DPBox(entry))
            return entry
        }
        if let entry = readDPFile(bookUrl: bookUrl, index: index,
                                  storedIdentity: identity) {
            registerIdentityAlias(identity)
            rememberKey(key, cost: entry.markers.count * 64 + entry.cards.count * 256,
                        object: DPBox(entry))
            migrateDPEntryToPack(entry, bookUrl: bookUrl, index: index)
            return validatedDPEntry(entry, bookUrl: bookUrl,
                                    index: index, identity: identity)
        }
        // 别名认领：旧文件层按同书源旧 identity 逐个试读（内存键与
        // 文件名 hash 都按旧 identity 构造），命中作种子并迁移到
        // 新 identity（章包 + 旧格式文件各一份）。
        for alias in identityAliases(for: identity) {
            let aliasKey = dpKey(bookUrl: bookUrl, index: index, identity: alias)
            let stored: DPCacheEntry?
            if let box = memoryCache.object(forKey: aliasKey as NSString) as? DPBox,
               box.entry.identity == alias {
                stored = box.entry
            } else {
                stored = readDPFile(bookUrl: bookUrl, index: index,
                                    storedIdentity: alias)
            }
            guard let stored else { continue }
            let entry = DPCacheEntry(markers: stored.markers, cards: stored.cards,
                                     savedAt: stored.savedAt, identity: identity,
                                     complete: stored.complete)
            registerIdentityAlias(identity)
            rememberKey(key, cost: entry.markers.count * 64 + entry.cards.count * 256,
                        object: DPBox(entry))
            migrateDPEntryToPack(entry, bookUrl: bookUrl, index: index)
            writeDPFile(entry, bookUrl: bookUrl, index: index, generation: generation)
            return validatedDPEntry(entry, bookUrl: bookUrl,
                                    index: index, identity: identity)
        }
        return nil
    }

    /// 按存储 identity 读 DP 旧文件并校验 payload；条目 identity
    /// 为存储 identity，认领方负责改写为当前 identity 作种子。
    private static func readDPFile(bookUrl: String, index: Int,
                                   storedIdentity: String) -> DPCacheEntry? {
        let target = file([commentCacheVersion, storedIdentity, bookUrl, "dp", String(index)])
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["bookUrl"] as? String == bookUrl,
              object["identity"] as? String == storedIdentity,
              object["version"] as? String == commentCacheVersion else { return nil }
        let markerData = try? JSONSerialization.data(withJSONObject: object["markers"] ?? [])
        let cardData = try? JSONSerialization.data(withJSONObject: object["cards"] ?? [])
        let markers = markerData.flatMap { try? JSONDecoder().decode([DpMarker].self, from: $0) } ?? []
        let cards = cardData.flatMap { try? JSONDecoder().decode([DpCard].self, from: $0) } ?? []
        return DPCacheEntry(
            markers: DpMarker.normalized(markers),
            cards: DpCard.normalized(cards),
            savedAt: object["savedAt"] as? TimeInterval ?? 0,
            identity: storedIdentity,
            // 旧文件无 complete 字段：只作种子，后台重拉后才置齐。
            complete: object["complete"] as? Bool ?? false
        )
    }

    /// DP 条目迁移入章包：剥离口径统一 sameCommentSource——同书源
    /// 换地址/线路不剥已有热评，换书源才剥；包内同书源已有更新
    /// 段评时不回退。
    private static func migrateDPEntryToPack(_ entry: DPCacheEntry,
                                             bookUrl: String, index: Int) {
        updatePack(bookUrl: bookUrl, index: index, seedFromDisk: false) { pack in
            if sameCommentSource(pack.identity, entry.identity),
               (pack.dpSavedAt ?? 0) > entry.savedAt { return }
            if !sameCommentSource(pack.identity, entry.identity) {
                stripPackDiscussions(&pack)
            }
            pack.identity = entry.identity
            pack.markers = entry.markers
            pack.cards = entry.cards.map {
                ChapterPackCard(paragraph: $0.paragraph, src: $0.src, alt: $0.alt)
            }
            pack.dpSavedAt = entry.savedAt
            pack.dpComplete = entry.complete
        }
    }

    /// 别名命中迁移写 DP 旧格式文件（形状与 saveDP 一致，savedAt
    /// 保留原值），代次守卫防清理后复活。
    private static func writeDPFile(_ entry: DPCacheEntry, bookUrl: String,
                                    index: Int, generation: Int) {
        let scope = generationScope(bookUrl: bookUrl, identity: entry.identity)
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            let payload: [String: Any] = [
                "bookUrl": bookUrl,
                "identity": entry.identity,
                "version": commentCacheVersion,
                "savedAt": entry.savedAt,
                "complete": entry.complete,
                "markers": entry.markers.map {
                    ["paragraph": $0.paragraph, "count": $0.count, "url": $0.url ?? ""]
                },
                "cards": entry.cards.map {
                    ["paragraph": $0.paragraph, "src": $0.src, "alt": $0.alt]
                },
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            let target = file([commentCacheVersion, entry.identity, bookUrl, "dp", String(index)])
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
    }

    static func clearDP(bookUrl: String, index: Int, identity: String) {
        // 清理口径与认领口径一致（同书源+bookUrl+章）：别名 identity
        // 的内存/文件一并清，否则清完又被别名认领复活。
        let identities = [identity] + identityAliases(for: identity)
        for alias in identities {
            generationStore.bump(generationScope(bookUrl: bookUrl, identity: alias))
            forgetKey(dpKey(bookUrl: bookUrl, index: index, identity: alias))
        }
        // 阶段 C：同步剥包内段评（同书源的包都剥，换书源的包不动）。
        updatePack(bookUrl: bookUrl, index: index) { pack in
            if sameCommentSource(pack.identity, identity) { stripPackDP(&pack) }
        }
        let targets = identities.map {
            file([commentCacheVersion, $0, bookUrl, "dp", String(index)])
        }
        ioQueue.async {
            var removedBytes: Int64 = 0
            for target in targets {
                removedBytes += fileSize(at: target)
                try? FileManager.default.removeItem(at: target)
            }
            if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -removedBytes) }
        }
    }

    /// 清掉某一章的正文、原始正文、段评和讨论缓存，用于密钥占位/错误正文重试。
    /// 转换后文本存在独立 key 下，一并清除（已知转换模式只有 tw/cn）。
    /// 评论部分按 identity 清；identity 为空时只清正文，不误删其它来源评论。
    static func clearChapter(bookUrl: String, index: Int, identity: String = "") {
        forgetKey(chapterKey(bookUrl: bookUrl, index: index))
        forgetKey(chapterKey(bookUrl: bookUrl, index: index, convert: "tw"))
        forgetKey(chapterKey(bookUrl: bookUrl, index: index, convert: "cn"))
        // 同书源别名 identity 一并清（认领口径一致，防清后复活）。
        let commentIdentities = identity.isEmpty
            ? [] : [identity] + identityAliases(for: identity)
        for alias in commentIdentities {
            generationStore.bump(generationScope(bookUrl: bookUrl, identity: alias))
            forgetKey(rawKey(bookUrl: bookUrl, index: index, identity: alias))
            forgetKey(dpKey(bookUrl: bookUrl, index: index, identity: alias))
            forgetKey(discussionsKey(bookUrl: bookUrl, index: index, identity: alias))
            forgetKeys(withPrefix: "panel|\(commentCacheVersion)|\(alias)|\(bookUrl)|\(index)|")
        }
        // 阶段 C：同步剥章包——正文恒剥（与旧文件口径一致）；评论只在
        // identity 给出且匹配时剥，包变空由 updatePack 删盘。
        updatePack(bookUrl: bookUrl, index: index) { pack in
            pack.title = nil
            pack.text = nil
            pack.convert = ""
            pack.chapterSavedAt = nil
            if !identity.isEmpty && sameCommentSource(pack.identity, identity) {
                stripPackComments(&pack)
            }
        }
        let suffix = String(index)
        let chapterTarget = file([bookUrl, "chapter", suffix])
        let chapterTwTarget = file([bookUrl, "chapter", suffix, "tw"])
        let chapterCnTarget = file([bookUrl, "chapter", suffix, "cn"])
        var targets = [chapterTarget, chapterTwTarget, chapterCnTarget]
        for alias in commentIdentities {
            targets.append(file([commentCacheVersion, alias, bookUrl, "raw", suffix]))
            targets.append(file([commentCacheVersion, alias, bookUrl, "dp", suffix]))
            targets.append(file([commentCacheVersion, alias, bookUrl, "comments", suffix]))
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

    /// 切源后清掉整本书的 DP、discussions、panel 与 raw 评论缓存
    /// （同书源各线路别名一并清；切线/换地址不走这里、靠别名认领）。
    /// 先 bump 代次阻止旧异步写复活，再清内存；磁盘删除进同一串行队列，
    /// 排在清理前已开始的写之后，最终状态一定是已删除。
    static func clearAllCommentCaches(bookUrl: String, identity: String) {
        // 同书源别名 identity（不同地址/线路）一并清：切源时旧源
        // 各线路缓存全清，认领口径下不留复活入口；新源 canonical
        // 不同，不受影响。
        for alias in [identity] + identityAliases(for: identity) {
            generationStore.bump(generationScope(bookUrl: bookUrl, identity: alias))
            forgetKeys(withPrefix: "dp|\(commentCacheVersion)|\(alias)|\(bookUrl)|")
            forgetKeys(withPrefix: "comments|\(commentCacheVersion)|\(alias)|\(bookUrl)|")
            forgetKeys(withPrefix: "panel|\(commentCacheVersion)|\(alias)|\(bookUrl)|")
            forgetKeys(withPrefix: "raw|\(commentCacheVersion)|\(alias)|\(bookUrl)|")
        }
        // 阶段 C：LRU 里该书该 identity 的包同步剥评论字段并落盘；
        // 不在 LRU 的包文件由 io 队列扫盘剥（保序在先前包写之后）。
        let stripped = packStore.updateMatching(
            { $0.bookUrl == bookUrl && sameCommentSource($0.identity, identity) },
            { stripPackComments(&$0) }
        )
        for (key, pack) in stripped {
            if let pack {
                persistPack(pack)
            } else {
                // key 形如 pack|<bookUrl>|<index>，index 在最后一段。
                if let index = Int(key.split(separator: "|").last ?? "") {
                    deletePackFile(bookUrl: bookUrl, index: index)
                }
            }
        }
        ioQueue.async {
            removeCommentFiles(bookUrl: bookUrl, identity: identity, index: nil)
            stripPackCommentFiles(bookUrl: bookUrl, identity: identity)
        }
    }

    /// 扫盘剥掉该书该 identity 的包内评论（不在 LRU 的包）；
    /// LRU 里已有该章包时以 LRU 为准（已同步剥过/或清理后新写），跳过。
    /// 只在 ioQueue 上调用，与包写串行保序。字节增量逐文件报 AppCache。
    private static func stripPackCommentFiles(bookUrl: String, identity: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: packRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for url in names where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  var pack = try? JSONDecoder().decode(ChapterPack.self, from: data),
                  pack.bookUrl == bookUrl, sameCommentSource(pack.identity, identity),
                  packStore.get(packKey(bookUrl: pack.bookUrl, index: pack.index)) == nil
            else { continue }
            stripPackComments(&pack)
            pack.savedAt = Date().timeIntervalSince1970
            pack.refreshComplete()
            let oldSize = fileSize(at: url)
            if pack.hasContent, let encoded = try? JSONEncoder().encode(pack) {
                try? encoded.write(to: url, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            noteFileSizeChanged(at: url, oldSize: oldSize)
        }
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
                  sameCommentSource(object["identity"] as? String, identity),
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

    /// discussions 条目一致性校验：complete 只认实际覆盖——
    /// 「非空 + 无失败段 + 已知期望段全覆盖」。旧缓存 complete=true
    /// 但 failed 非空/覆盖不全的降为不完整继续补拉；反之旧标记
    /// complete=false 但实际已覆盖全部期望段且无失败段的升为完整
    /// （后台批量补齐落盘后不靠旧标记定稿）。期望段未知时传空，
    /// 只查非空与 failed、不凭空升级。
    private static func validatedDiscussionsEntry(
        _ entry: DiscussionsCacheEntry,
        expectedParagraphs: [Int] = []
    ) -> DiscussionsCacheEntry {
        // 孤岛结算口径：覆盖∪失败登记全段即 complete，
        // 单段失败不降级、不要求非空（全段失败也结算）。
        let settled = ParagraphDiscussion
            .hotCoveredParagraphs(entry.discussions)
            .union(entry.failedParagraphs)
        let expected = Set(expectedParagraphs)
        let complete = expected.isEmpty
            ? entry.complete && !settled.isEmpty
            : expected.isSubset(of: settled)
        guard complete != entry.complete else { return entry }
        return DiscussionsCacheEntry(
            discussions: entry.discussions, savedAt: entry.savedAt,
            identity: entry.identity,
            markerFingerprint: entry.markerFingerprint,
            complete: complete, failedParagraphs: entry.failedParagraphs)
    }

    /// 热评/本章说种子落缓存（mergeSeed）。partial 结果也保存以便先展示，
    /// 但 complete=false 且 isFresh 为 false，下次进章后台补齐。
    /// 阶段 A 合并规则：空永不覆盖非空（已有非空时空写入直接丢弃，
    /// 不写盘不更新内存不动章包）；非空与旧按段并集、评论去重合并，
    /// 批量失败/部分失败返回变少也不丢已展示的卡。
    /// complete 以本次覆盖为准：旧条目同指纹 complete 不再 OR 回
    /// true、更不清 failed——本次没拉到的段即使旧卡还在，也保留
    /// 失败段继续补拉刷新，不停在旧结果上定稿。整章拉齐且要反映
    /// 删除时走 saveDiscussionsAuthoritative 整份替换。
    static func saveDiscussions(bookUrl: String, index: Int,
                                discussions rawDiscussions: [ParagraphDiscussion],
                                identity: String, markerFingerprint: String,
                                complete: Bool, failedParagraphs: [Int] = []) {
        saveDiscussionsInternal(
            bookUrl: bookUrl, index: index, discussions: rawDiscussions,
            identity: identity, markerFingerprint: markerFingerprint,
            complete: complete, failedParagraphs: failedParagraphs,
            mode: .mergeSeed)
    }

    /// 热评权威刷新：调用方确认整章热评拉齐成功（complete 且无
    /// 失败段）后调用，整份替换种子——评论被删、热评换人、整章
    /// 变空都如实反映。complete=false 或有失败段时自动降级种子
    /// 合并，部分结果永不删已上屏的卡。
    static func saveDiscussionsAuthoritative(
        bookUrl: String, index: Int,
        discussions rawDiscussions: [ParagraphDiscussion],
        identity: String, markerFingerprint: String,
        complete: Bool, failedParagraphs: [Int] = []) {
        saveDiscussionsInternal(
            bookUrl: bookUrl, index: index, discussions: rawDiscussions,
            identity: identity, markerFingerprint: markerFingerprint,
            complete: complete, failedParagraphs: failedParagraphs,
            mode: complete ? .authoritative : .mergeSeed)
    }

    private static func saveDiscussionsInternal(
        bookUrl: String, index: Int,
        discussions rawDiscussions: [ParagraphDiscussion],
        identity: String, markerFingerprint: String,
        complete: Bool, failedParagraphs: [Int], mode: CacheWriteMode) {
        registerIdentityAlias(identity)
        let newDiscussions = ParagraphDiscussion.normalized(rawDiscussions)
        let existing = loadDiscussions(bookUrl: bookUrl, index: index, identity: identity)
        if mode == .mergeSeed, newDiscussions.isEmpty,
           let existing, !existing.discussions.isEmpty {
            return
        }
        // 权威整份替换（可变少/变空，删除如实反映）；种子合并只增不减。
        let discussions = mode == .authoritative
            ? newDiscussions
            : existing.map {
                mergedDiscussions(old: $0.discussions, new: newDiscussions)
            } ?? newDiscussions
        if mode == .authoritative {
            DiagnosticsLog.shared.log(
                .hot, "热评权威替换 章=\(index) 段 \(existing?.discussions.count ?? 0)->\(discussions.count)")
        }
        // 失败段 = 本次失败 ∪ 同指纹旧失败中本次未成功覆盖的段。
        // 本次失败不减旧覆盖（旧卡在也要重试刷新）；旧失败只被
        // 本次新覆盖的段消除，指纹变了旧失败作废、以本次为准。
        let newCovered = ParagraphDiscussion.hotCoveredParagraphs(newDiscussions)
        let carriedFailed: [Int]
        if mode == .authoritative {
            // 权威结果自带完整失败口径，旧失败段不携带，
            // 删除/补齐都以本次为准（本次失败段照常登记）。
            carriedFailed = []
        } else if let existing, existing.markerFingerprint == markerFingerprint {
            carriedFailed = existing.failedParagraphs.filter {
                !newCovered.contains($0)
            }
        } else {
            carriedFailed = []
        }
        let mergedFailed = Array(Set(failedParagraphs + carriedFailed)).sorted()
        // complete 以合并后实际覆盖为准，不 OR 旧 complete、也不
        // 只信本次标记：章包 markers 已知时覆盖全段+无失败才完整
        // （后台批量只补子集时，合并覆盖齐了自动升完整；本次声称
        // 完整但后段没覆盖的降不完整）。包 markers 未知时才信本次。
        let packMarkers: [Int] = {
            guard let pack = loadChapterPack(bookUrl: bookUrl, index: index),
                  sameCommentSource(pack.identity, identity) else { return [] }
            return (pack.markers ?? []).map(\.paragraph)
        }()
        let coveredAll = ParagraphDiscussion.hotCoveredParagraphs(discussions)
        // 权威替换的 complete 只认本次覆盖：包 markers 已知时仍要
        // 全覆盖（防调用方拿子集冒充整章把后段卡删掉），覆盖不全
        // 时条目降不完整继续补拉；但内容已整份替换，删除已反映。
        // 孤岛结算：覆盖∪失败登记全段即 complete。
        let settledAll = coveredAll.union(mergedFailed)
        let mergedComplete = packMarkers.isEmpty
            ? complete
            : Set(packMarkers).isSubset(of: settledAll)
        let savedAt = Date().timeIntervalSince1970
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let entry = DiscussionsCacheEntry(
            discussions: discussions, savedAt: savedAt, identity: identity,
            markerFingerprint: markerFingerprint, complete: mergedComplete,
            failedParagraphs: mergedFailed
        )
        rememberKey(discussionsKey(bookUrl: bookUrl, index: index, identity: identity),
                    cost: discussions.count * 512, object: DiscussionsBox(entry))
        // 阶段 C：同步更新章包（identity 变了先剥旧 identity 的段评）。
        updatePack(bookUrl: bookUrl, index: index) { pack in
            if !sameCommentSource(pack.identity, identity) {
                stripPackDP(&pack)
                stripPackAuthor(&pack)
            }
            pack.identity = identity
            pack.discussions = discussions
            pack.discussionsSavedAt = savedAt
            pack.markerFingerprint = markerFingerprint
            pack.discussionsComplete = mergedComplete
            pack.failedParagraphs = mergedFailed
        }
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            let payload = DiscussionsPayload(
                bookUrl: bookUrl, discussions: discussions, savedAt: savedAt,
                identity: identity, version: commentCacheVersion,
                markerFingerprint: markerFingerprint, complete: mergedComplete,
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
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let key = discussionsKey(bookUrl: bookUrl, index: index, identity: identity)
        // 覆盖校验的期望段：章包 markers（同书源才认）。只在条目
        // 声称 complete 时才查包，普通部分结果不额外读盘。
        func expectedParagraphs(ifComplete complete: Bool) -> [Int] {
            guard complete,
                  let pack = loadChapterPack(bookUrl: bookUrl, index: index),
                  sameCommentSource(pack.identity, identity) else { return [] }
            return (pack.markers ?? []).map(\.paragraph)
        }
        if let box = memoryCache.object(forKey: key as NSString) as? DiscussionsBox,
           box.entry.identity == identity {
            registerIdentityAlias(identity)
            return validatedDiscussionsEntry(
                box.entry,
                expectedParagraphs: expectedParagraphs(ifComplete: box.entry.complete))
        }
        // 阶段 C：先查章包。阶段1同上：同书源换地址/线路认领种子。
        // loadChapterPack 已做一致性校验，这里再按包 markers 核
        // 覆盖，双保险不认 complete=true 但后段缺失的旧包。
        if let pack = loadChapterPack(bookUrl: bookUrl, index: index),
           sameCommentSource(pack.identity, identity), let discussionsSavedAt = pack.discussionsSavedAt,
           let fingerprint = pack.markerFingerprint {
            if let packIdentity = pack.identity { ensureIdentityAliasRegistered(packIdentity) }
            registerIdentityAlias(identity)
            let entry = validatedDiscussionsEntry(
                DiscussionsCacheEntry(
                    discussions: ParagraphDiscussion.normalized(pack.discussions ?? []),
                    savedAt: discussionsSavedAt,
                    identity: identity,
                    markerFingerprint: fingerprint,
                    complete: pack.discussionsComplete,
                    failedParagraphs: pack.failedParagraphs
                ),
                expectedParagraphs: (pack.markers ?? []).map(\.paragraph))
            rememberKey(key, cost: entry.discussions.count * 512,
                        object: DiscussionsBox(entry))
            return entry
        }
        if let stored = readDiscussionsFile(bookUrl: bookUrl, index: index,
                                            storedIdentity: identity) {
            let entry = validatedDiscussionsEntry(
                stored,
                expectedParagraphs: expectedParagraphs(ifComplete: stored.complete))
            registerIdentityAlias(identity)
            rememberKey(key, cost: entry.discussions.count * 512,
                        object: DiscussionsBox(entry))
            migrateDiscussionsEntryToPack(entry, bookUrl: bookUrl, index: index)
            return entry
        }
        // 别名认领：旧文件层按同书源旧 identity 逐个试读，命中作
        // 种子并迁移到新 identity（章包 + 旧格式文件各一份）。
        for alias in identityAliases(for: identity) {
            let aliasKey = discussionsKey(bookUrl: bookUrl, index: index, identity: alias)
            let stored: DiscussionsCacheEntry?
            if let box = memoryCache.object(forKey: aliasKey as NSString) as? DiscussionsBox,
               box.entry.identity == alias {
                stored = box.entry
            } else {
                stored = readDiscussionsFile(bookUrl: bookUrl, index: index,
                                             storedIdentity: alias)
            }
            guard let stored else { continue }
            let entry = validatedDiscussionsEntry(
                DiscussionsCacheEntry(
                    discussions: stored.discussions, savedAt: stored.savedAt,
                    identity: identity, markerFingerprint: stored.markerFingerprint,
                    complete: stored.complete, failedParagraphs: stored.failedParagraphs),
                expectedParagraphs: expectedParagraphs(ifComplete: stored.complete))
            registerIdentityAlias(identity)
            rememberKey(key, cost: entry.discussions.count * 512,
                        object: DiscussionsBox(entry))
            migrateDiscussionsEntryToPack(entry, bookUrl: bookUrl, index: index)
            writeDiscussionsFile(entry, bookUrl: bookUrl, index: index,
                                 generation: generation)
            return entry
        }
        return nil
    }

    /// 按存储 identity 读 discussions 旧文件并校验 payload。
    private static func readDiscussionsFile(bookUrl: String, index: Int,
                                            storedIdentity: String) -> DiscussionsCacheEntry? {
        let target = file([commentCacheVersion, storedIdentity, bookUrl, "comments", String(index)])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(DiscussionsPayload.self, from: data),
              payload.bookUrl == bookUrl,
              payload.identity == storedIdentity,
              payload.version == commentCacheVersion,
              let fingerprint = payload.markerFingerprint else { return nil }
        // 旧文件同样过一致性校验：complete=true 但 failed 非空/
        // 讨论为空不认完整（覆盖核对在 loadDiscussions 按章包
        // markers 再做一层）。
        return validatedDiscussionsEntry(DiscussionsCacheEntry(
            discussions: ParagraphDiscussion.normalized(payload.discussions),
            savedAt: payload.savedAt ?? 0,
            identity: storedIdentity,
            markerFingerprint: fingerprint,
            complete: payload.complete ?? false,
            failedParagraphs: payload.failedParagraphs ?? []
        ))
    }

    /// discussions 条目迁移入章包：剥离口径统一 sameCommentSource
    /// ——同书源换地址/线路不剥已有段评，换书源才剥；包内同书源
    /// 已有更新热评时不回退。
    private static func migrateDiscussionsEntryToPack(_ rawEntry: DiscussionsCacheEntry,
                                                      bookUrl: String, index: Int) {
        // 迁移不把不一致的 complete 带进章包；包 markers 覆盖
        // 核对由 update 内的 refreshComplete 再做一层。
        let entry = validatedDiscussionsEntry(rawEntry)
        updatePack(bookUrl: bookUrl, index: index, seedFromDisk: false) { pack in
            if sameCommentSource(pack.identity, entry.identity),
               (pack.discussionsSavedAt ?? 0) > entry.savedAt { return }
            if !sameCommentSource(pack.identity, entry.identity) {
                stripPackDP(&pack)
            }
            pack.identity = entry.identity
            pack.discussions = entry.discussions
            pack.discussionsSavedAt = entry.savedAt
            pack.markerFingerprint = entry.markerFingerprint
            pack.discussionsComplete = entry.complete
            pack.failedParagraphs = entry.failedParagraphs
        }
    }

    /// 别名命中迁移写 discussions 旧格式文件（形状与 saveDiscussions
    /// 一致，savedAt 保留原值），代次守卫防清理后复活。
    private static func writeDiscussionsFile(_ rawEntry: DiscussionsCacheEntry,
                                             bookUrl: String, index: Int,
                                             generation: Int) {
        let entry = validatedDiscussionsEntry(rawEntry)
        let scope = generationScope(bookUrl: bookUrl, identity: entry.identity)
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            let payload = DiscussionsPayload(
                bookUrl: bookUrl, discussions: entry.discussions,
                savedAt: entry.savedAt, identity: entry.identity,
                version: commentCacheVersion,
                markerFingerprint: entry.markerFingerprint,
                complete: entry.complete, failedParagraphs: entry.failedParagraphs
            )
            guard let data = try? JSONEncoder().encode(payload) else { return }
            let target = file([commentCacheVersion, entry.identity, bookUrl,
                               "comments", String(index)])
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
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

        /// 统一新鲜度：非空 + 未超 panelTTL 才新鲜（tab 不分档，
        /// 各 tab 同寿；参数保留兼容旧调用）。过期面板仍可作种子
        /// 先上屏，调用方后台刷新后整份替换（删除靠替换反映）。
        func freshness(tab: String, now: Date = Date()) -> CacheFreshness {
            ReaderCache.freshness(kind: .panel, savedAt: savedAt,
                                  hasContent: !comments.isEmpty, now: now)
        }
        func isFresh(tab: String, now: Date = Date()) -> Bool {
            freshness(tab: tab, now: now).isFresh
        }
        var isUsableAsSeed: Bool { !comments.isEmpty }
        func needsRefresh(tab: String, now: Date = Date()) -> Bool {
            freshness(tab: tab, now: now).needsRefresh
        }
    }

    /// 面板种子写：非空整份替换首屏（顺序/total 以本次为准，
    /// 并集会把已删评论留住且打乱排序，面板不做并集）；
    /// 空写不冲掉已有非空种子（解析失败返回空时旧面板照常上屏）。
    static func saveDpPanel(bookUrl: String, index: Int, paragraph: Int,
                            tab: String, sort: String, comments: [DpComment],
                            total: Int, counts: DpCounts, hasMore: Bool,
                            identity: String, panelURL: String? = nil) {
        saveDpPanelInternal(bookUrl: bookUrl, index: index, paragraph: paragraph,
                            tab: tab, sort: sort, comments: comments,
                            total: total, counts: counts, hasMore: hasMore,
                            identity: identity, panelURL: panelURL,
                            mode: .mergeSeed)
    }

    /// 面板权威刷新：确认该段面板拉取成功后调用，整份替换，
    /// 评论删除/变空如实反映（空也覆盖种子）。失败/解析不出
    /// 绝不走这里，走 saveDpPanel 或直接不写。
    static func saveDpPanelAuthoritative(
        bookUrl: String, index: Int, paragraph: Int,
        tab: String, sort: String, comments: [DpComment],
        total: Int, counts: DpCounts, hasMore: Bool,
        identity: String, panelURL: String? = nil) {
        saveDpPanelInternal(bookUrl: bookUrl, index: index, paragraph: paragraph,
                            tab: tab, sort: sort, comments: comments,
                            total: total, counts: counts, hasMore: hasMore,
                            identity: identity, panelURL: panelURL,
                            mode: .authoritative)
    }

    private static func saveDpPanelInternal(
        bookUrl: String, index: Int, paragraph: Int,
        tab: String, sort: String, comments: [DpComment],
        total: Int, counts: DpCounts, hasMore: Bool,
        identity: String, panelURL: String?, mode: CacheWriteMode) {
        if mode == .mergeSeed, comments.isEmpty,
           let existing = loadDpPanel(bookUrl: bookUrl, index: index,
                                      paragraph: paragraph, tab: tab,
                                      sort: sort, identity: identity,
                                      panelURL: panelURL),
           !existing.comments.isEmpty {
            return
        }
        registerIdentityAlias(identity)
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
            panelURLHash: hash([""]) // 1.9.153：缓存键不再绑易变的面板地址
        )
        let key = panelKey(bookUrl: bookUrl, index: index, paragraph: paragraph, tab: tab, sort: sort,
                           identity: identity, panelURL: panelURL)
        rememberKey(key, cost: normalizedComments.count * 512, object: PanelBox(payload))
        let target = file([commentCacheVersion, identity, bookUrl, "panel", String(index),
                           String(paragraph), tab, sort, hash([""])])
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
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let generation = generationStore.current(scope)
        let key = panelKey(bookUrl: bookUrl, index: index, paragraph: paragraph, tab: tab, sort: sort,
                           identity: identity, panelURL: panelURL)
        if let box = memoryCache.object(forKey: key as NSString) as? PanelBox,
           box.panel.identity == identity,
           box.panel.version == commentCacheVersion {
            registerIdentityAlias(identity)
            return normalizedPanel(box.panel)
        }
        if let hit = readDpPanelFile(bookUrl: bookUrl, index: index, paragraph: paragraph,
                                     tab: tab, sort: sort, storedIdentity: identity) {
            registerIdentityAlias(identity)
            let normalized = normalizedPanel(hit.panel)
            rememberKey(key, cost: hit.bytes, object: PanelBox(normalized))
            return normalized
        }
        // 别名认领：切线/换地址后严格 identity 未命中，按同书源旧
        // identity 逐个试读内存/文件（内存键与文件名 hash 都按旧
        // identity 构造），命中作种子并迁移一份到新 identity，
        // 面板不重拉。认领只看同书源+bookUrl+章+段，换书源不认。
        for alias in identityAliases(for: identity) {
            let aliasKey = panelKey(bookUrl: bookUrl, index: index, paragraph: paragraph,
                                    tab: tab, sort: sort, identity: alias,
                                    panelURL: panelURL)
            let stored: CachedDpPanel?
            var bytes = 0
            if let box = memoryCache.object(forKey: aliasKey as NSString) as? PanelBox,
               box.panel.identity == alias,
               box.panel.version == commentCacheVersion {
                stored = box.panel
                bytes = box.panel.comments.count * 512
            } else if let hit = readDpPanelFile(bookUrl: bookUrl, index: index,
                                                paragraph: paragraph, tab: tab,
                                                sort: sort, storedIdentity: alias) {
                stored = hit.panel
                bytes = hit.bytes
            } else {
                stored = nil
            }
            guard let stored else { continue }
            let normalized = normalizedPanel(stored)
            // 种子改写 identity 为当前值：内存键、返回条目、迁移文件
            // 三处口径一致，后台刷新按新 identity 合并。
            let seed = CachedDpPanel(
                bookUrl: normalized.bookUrl, comments: normalized.comments,
                total: normalized.total, all: normalized.all,
                img: normalized.img, audio: normalized.audio,
                hasMore: normalized.hasMore, savedAt: normalized.savedAt,
                identity: identity, version: normalized.version,
                index: normalized.index, paragraph: normalized.paragraph,
                panelURLHash: normalized.panelURLHash)
            registerIdentityAlias(identity)
            rememberKey(key, cost: bytes, object: PanelBox(seed))
            writeDpPanelFile(seed, bookUrl: bookUrl, index: index,
                             paragraph: paragraph, tab: tab, sort: sort,
                             generation: generation)
            return seed
        }
        return nil
    }

    /// 按存储 identity 读面板文件并校验 payload（bookUrl/identity/
    /// 版本/章/段/面板哈希）；返回条目与文件字节数（内存 cost 用）。
    private static func readDpPanelFile(bookUrl: String, index: Int, paragraph: Int,
                                        tab: String, sort: String,
                                        storedIdentity: String)
        -> (panel: CachedDpPanel, bytes: Int)? {
        let target = file([commentCacheVersion, storedIdentity, bookUrl, "panel", String(index),
                           String(paragraph), tab, sort, hash([""])])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(CachedDpPanel.self, from: data),
              payload.bookUrl == bookUrl,
              payload.identity == storedIdentity,
              payload.version == commentCacheVersion,
              payload.index == index,
              payload.paragraph == paragraph,
              payload.panelURLHash == hash([""]) else { return nil }
        return (payload, data.count)
    }

    /// 别名命中迁移写面板文件（文件名 hash 按条目 identity 构造，
    /// 形状与 saveDpPanel 一致，savedAt 保留原值），代次守卫防复活。
    private static func writeDpPanelFile(_ panel: CachedDpPanel, bookUrl: String,
                                         index: Int, paragraph: Int,
                                         tab: String, sort: String,
                                         generation: Int) {
        guard let identity = panel.identity else { return }
        let scope = generationScope(bookUrl: bookUrl, identity: identity)
        let target = file([commentCacheVersion, identity, bookUrl, "panel", String(index),
                           String(paragraph), tab, sort, hash([""])])
        ioQueue.async {
            guard generationStore.isCurrent(generation, scope: scope) else { return }
            ensureFolder()
            guard let data = try? JSONEncoder().encode(panel) else { return }
            let oldSize = fileSize(at: target)
            try? data.write(to: target, options: .atomic)
            noteFileSizeChanged(at: target, oldSize: oldSize)
            AppCache.enforceLimitIfNeeded()
        }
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
        // 阶段 C：旧 Caches 目录 + 章包目录都扫（包 JSON 带 bookUrl）。
        for directory in [root, packRoot] {
            guard let names = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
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
        // 阶段 C：该书章包 LRU 一并清（排队包写已被 bumpAll 代次失效）。
        _ = packStore.updateMatching({ $0.bookUrl == bookUrl }, { pack in
            pack.title = nil
            pack.text = nil
            stripPackComments(&pack)
        })
        identityAliasStore.remove(bookUrl: bookUrl)
        noteBookCountsCleared(bookUrl: bookUrl)
        clearTOC(bookUrl: bookUrl)
        // 旧版本缓存没有 bookUrl；用目录里的章节标题认领旧正文缓存。
        // 阶段 C：章包目录同扫（包 JSON 带 bookUrl，按 owner 删）。
        var removedBytes = 0
        var scannedAny = false
        for directory in [root, packRoot] {
            guard let names = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            scannedAny = true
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
        }
        CurlLayoutDiskCache.clear(bookUrl: bookUrl) // 1.9.144 B
        guard scannedAny else { return false }
        if removedBytes > 0 { AppCache.noteReaderBytesChanged(by: -Int64(removedBytes)) }
        return !containsCache(bookUrl: bookUrl)
    }

    /// 目录种子双写 Application Support（与章包同级、系统
    /// 不自动清）：Caches 被系统清后整包还在、目录没了，
    /// 继续阅读还要等目录网络——双写后种子仍在、首帧直开。
    private static func tocSupportFile(bookUrl: String) -> URL {
        packRoot.deletingLastPathComponent()
            .appendingPathComponent("TOC", isDirectory: true)
            .appendingPathComponent(hash([bookUrl, "toc"]) + ".json")
    }

    static func clearTOC(bookUrl: String) {
        forgetKey(tocKey(bookUrl: bookUrl))
        for target in [file([bookUrl, "toc"]), tocSupportFile(bookUrl: bookUrl)] {
            let size = fileSize(at: target)
            try? FileManager.default.removeItem(at: target)
            if size > 0 { AppCache.noteReaderBytesChanged(by: -size) }
        }
    }

    /// 目录缓存的最后写入时间（内存盒优先，其次文件修改时间；
    /// 用于目录 TTL 判定，过期目录仍可作种子上屏定位）。
    static func tocModifiedAt(bookUrl: String) -> Date? {
        if let box = memoryCache.object(
            forKey: tocKey(bookUrl: bookUrl) as NSString) as? TOCBox,
           box.savedAt > 0 {
            return Date(timeIntervalSince1970: box.savedAt)
        }
        for target in [file([bookUrl, "toc"]), tocSupportFile(bookUrl: bookUrl)] {
            if let date = (try? FileManager.default.attributesOfItem(
                atPath: target.path))?[.modificationDate] as? Date {
                return date
            }
        }
        return nil
    }

    /// 目录新鲜度（tocTTL 1 天）：过期目录先上屏定位、后台对新目录，
    /// 采纳规则（前缀/差异/重定位）仍由调用方把关，这里只判新旧。
    static func tocFreshness(bookUrl: String,
                             now: Date = Date()) -> CacheFreshness {
        let hasContent = loadTOC(bookUrl: bookUrl)?.isEmpty == false
        return freshness(
            kind: .toc,
            savedAt: hasContent
                ? tocModifiedAt(bookUrl: bookUrl)?.timeIntervalSince1970
                : nil,
            hasContent: hasContent, now: now)
    }

    /// 目录种子写：非空整份替换，空写不冲掉已有非空目录种子；
    /// 确认目录真变空走 saveTOCAuthoritative。
    static func saveTOC(bookUrl: String, chapters: [Chapter]) {
        if chapters.isEmpty,
           let existing = loadTOC(bookUrl: bookUrl), !existing.isEmpty {
            return
        }
        rememberKey(tocKey(bookUrl: bookUrl),
                    cost: chapters.count * 128,
                    object: TOCBox(chapters,
                                   savedAt: Date().timeIntervalSince1970))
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
            for target in [file([bookUrl, "toc"]), tocSupportFile(bookUrl: bookUrl)] {
                try? FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                let oldSize = fileSize(at: target)
                try? data.write(to: target, options: .atomic)
                noteFileSizeChanged(at: target, oldSize: oldSize)
            }
        }
    }

    /// 目录权威刷新：确认目录拉取成功后调用，整份替换；
    /// 空表示确认真无目录，清掉种子下次重新拉取。
    static func saveTOCAuthoritative(bookUrl: String, chapters: [Chapter]) {
        guard !chapters.isEmpty else {
            clearTOC(bookUrl: bookUrl)
            DiagnosticsLog.shared.log(.load, "目录权威刷新为空 已清种子")
            return
        }
        saveTOC(bookUrl: bookUrl, chapters: chapters)
    }

    /// 读目录种子：过期照常返回（先上屏定位），新旧走 tocFreshness。
    static func loadTOC(bookUrl: String) -> [Chapter]? {
        let key = tocKey(bookUrl: bookUrl)
        if let box = memoryCache.object(forKey: key as NSString) as? TOCBox {
            return box.chapters
        }
        var target = file([bookUrl, "toc"])
        var data = try? Data(contentsOf: target)
        if data == nil {
            target = tocSupportFile(bookUrl: bookUrl)
            data = try? Data(contentsOf: target)
        }
        guard let data else { return nil }
        guard let list = try? JSONDecoder().decode([Chapter].self, from: data) else { return nil }
        let modified = (try? FileManager.default.attributesOfItem(
            atPath: target.path))?[.modificationDate] as? Date
        rememberKey(key, cost: list.count * 128,
                    object: TOCBox(list,
                                   savedAt: modified?.timeIntervalSince1970 ?? 0))
        return list
    }

    static func clear() {
        generationStore.bumpAll()
        forgetAllMemory()
        identityAliasStore.removeAll()
        // 阶段 C：章包 LRU + Application Support 包目录一并清。
        packStore.removeAll()
        invalidateCountsIndex()
        AppCache.resetReaderBytesCache()
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: packRoot)
        try? FileManager.default.removeItem(
            at: packRoot.deletingLastPathComponent()
                .appendingPathComponent("TOC", isDirectory: true))
        CurlLayoutDiskCache.clearAll() // 1.9.144 B：排版产物一并清
    }

    /// 三分类清理之「正文与互动」：正文/段评/本章说/目录/排版产物一并清，
    /// 神评卡原图（归图片组）保留，不跨组误伤。排版产物连带清
    /// （材料没了产物无意义，且可重算）。
    static func clearTextAndInteraction() {
        generationStore.bumpAll()
        forgetAllMemory()
        identityAliasStore.removeAll()
        packStore.removeAll()
        invalidateCountsIndex()
        if let files = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) {
            for url in files where !url.lastPathComponent.hasPrefix("cardimg-") {
                try? FileManager.default.removeItem(at: url)
            }
        }
        try? FileManager.default.removeItem(at: packRoot)
        try? FileManager.default.removeItem(
            at: packRoot.deletingLastPathComponent()
                .appendingPathComponent("TOC", isDirectory: true))
        CurlLayoutDiskCache.clearAll()
        AppCache.resetReaderBytesCache()
    }

    /// 只清排版产物（可重算、释放最快），正文与评论材料保留，
    /// 下次打开按材料重排。
    static func clearLayoutOnly() {
        CurlLayoutDiskCache.clearAll()
        AppCache.resetReaderBytesCache()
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
        // root 不存在（Caches 被系统清）时仍要扫章包兜底计数。
        let names = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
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
        // 阶段 C：章包与旧文件双写同一章，取大不相加；Caches 被系统
        // 清掉后旧文件为 0、包内正文章数兜底，计数不归零。
        var packChapters: [String: Set<Int>] = [:]
        let packNames = (try? FileManager.default.contentsOfDirectory(
            at: packRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        for url in packNames where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let pack = try? JSONDecoder().decode(ChapterPack.self, from: data),
                  pack.text?.isEmpty == false else { continue }
            packChapters[pack.bookUrl, default: []].insert(pack.index)
        }
        for (bookUrl, indices) in packChapters {
            counts[bookUrl] = max(counts[bookUrl] ?? 0, indices.count)
        }
        return counts
    }

    struct FileInfo {
        let url: URL
        let size: Int64
        let modified: Date
    }

    static func files() -> [FileInfo] {
        // 阶段 C：旧 Caches 目录 + 章包目录合并统计，包字节进
        // readerBytes/AppCache 总量，超限 evictOldest 可逐出最旧包。
        // 1.9.144 B：排版产物目录一并统计，存储页可见、可清。
        let layoutURLs = CurlLayoutDiskCache.allFiles().map(\.url)
        let urls = layoutURLs + [root, packRoot].flatMap { directory in
            (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        }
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
        /// 1.9.144 B：排版产物（页范围+卡位图）单独分类展示。
        var layout: Int64 = 0
        var chapter: Int64 = 0
        var dp: Int64 = 0
        var comments: Int64 = 0
        var toc: Int64 = 0
        var other: Int64 = 0
        /// 神评卡原图（cardimg-*.png）：归「图片与请求」组，不再混进其它。
        var cardImages: Int64 = 0
    }

    /// 按文件内容给缓存分类，存储用量页用来展示明细。
    static func classifiedBytes() -> ClassifiedBytes {
        var result = ClassifiedBytes()
        for info in files() {
            if info.url.path.contains("ReaderLayoutCache") {
                result.layout += info.size
                continue
            }
            if info.url.lastPathComponent.hasPrefix("cardimg-") {
                result.cardImages += info.size
                continue
            }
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
        // 1.9.144 B：先逐排版产物（可重算）后逐数据包/正文。
        let layoutFreed = CurlLayoutDiskCache.evictOldest(bytes: target)
        if layoutFreed >= target {
            AppCache.noteReaderBytesChanged(by: -layoutFreed)
            return layoutFreed
        }
        let sorted = files()
            .filter { !$0.url.path.contains("ReaderLayoutCache") }
            .sorted { $0.modified < $1.modified }
        var freed: Int64 = layoutFreed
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
