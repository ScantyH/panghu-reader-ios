import Foundation

/// 全缓存章预排版队列（1.9.144 B，主人新口径）。
/// 凡有数据缓存的章（已读/预加载/手动缓存/离线下载落 ChapterPack
/// 的章）全入队后台提前排版，排版产物落 CurlLayoutDiskCache，
/// 翻来翻去只读产物零计算——不是只排相邻章。
/// - 队列落盘（Application Support/PanghuReader/PreLayoutQueue.json），
///   杀进程后重启续排；几何指纹（字号/字体/行距/边距/尺寸等）变了
///   旧队列作废、按新指纹全量重排，优先级当前章>相邻>窗口>其余
///   缓存章后台追赶（主人拍板，不全量立即重排防发热）。
/// - 执行在 ReaderView 的后台任务里逐章取数排版（材料走数据包，
///   与进章同一口径 key 才对得上）；本类型只管队列状态与持久化，
///   线程安全（锁保护），不碰 UI。
final class ReaderPreLayoutQueue: @unchecked Sendable {
    static let shared = ReaderPreLayoutQueue()

    struct Job: Codable, Equatable {
        var bookUrl: String
        var index: Int
        /// 越小越先：0 当前章，1 相邻，2 预加载窗口，3 其余缓存章。
        var priority: Int
        /// 失败次数与下次可重试时间（退避防失败 job 忙循环；
        /// 旧队列文件无此字段，decodeIfPresent 兼容）。
        var attempts: Int = 0
        var nextRetryAt: Double = 0

        enum CodingKeys: String, CodingKey {
            case bookUrl, index, priority, attempts, nextRetryAt
        }

        init(bookUrl: String, index: Int, priority: Int,
             attempts: Int = 0, nextRetryAt: Double = 0) {
            self.bookUrl = bookUrl
            self.index = index
            self.priority = priority
            self.attempts = attempts
            self.nextRetryAt = nextRetryAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            bookUrl = try container.decode(String.self, forKey: .bookUrl)
            index = try container.decode(Int.self, forKey: .index)
            priority = try container.decode(Int.self, forKey: .priority)
            attempts = try container.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
            nextRetryAt = try container.decodeIfPresent(Double.self, forKey: .nextRetryAt) ?? 0
        }
    }

    private struct Persisted: Codable {
        var geometryFingerprint: String
        var jobs: [Job]
        /// 已排完的章（同指纹下不重复排；指纹变整体清空）。
        var done: [String]
        /// v1：done 只记真落盘成功的章。旧版失败也记 done，
        /// 升级时清空存量 done 全量后台重排一次（低优先级逐章）。
        var version: Int = 1

        enum CodingKeys: String, CodingKey {
            case geometryFingerprint, jobs, done, version
        }

        init(geometryFingerprint: String, jobs: [Job], done: [String],
             version: Int = 1) {
            self.geometryFingerprint = geometryFingerprint
            self.jobs = jobs
            self.done = done
            self.version = version
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            geometryFingerprint = try container.decode(String.self, forKey: .geometryFingerprint)
            jobs = try container.decode([Job].self, forKey: .jobs)
            done = try container.decode([String].self, forKey: .done)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        }
    }

    private let lock = NSLock()
    private var state = Persisted(geometryFingerprint: "", jobs: [], done: [])
    private var loaded = false

    private var fileURL: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        let dir = base.appendingPathComponent("PanghuReader", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("PreLayoutQueue.json")
    }

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              var decoded = try? JSONDecoder().decode(Persisted.self, from: data)
        else { return }
        if decoded.version < 1 {
            // 存量 done 混有假完成（失败记完成），清掉重排；
            // jobs 保留，done 章下次 enqueueAllCached 重新入队。
            decoded.done = []
            decoded.version = 1
            state = decoded
            persistLocked()
            return
        }
        state = decoded
    }

    private func persistLocked() {
        guard let fileURL, let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func doneKey(_ job: Job) -> String { "\(job.bookUrl)#\(job.index)" }

    /// 入队本书全部缓存章。几何指纹变化时旧队列+已排记录整体作废，
    /// 按优先级重新全量排；同指纹只补未排/未入队的章。
    func enqueueAllCached(
        bookUrl: String,
        cachedIndexes: [Int],
        current: Int,
        window: [Int],
        geometryFingerprint: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        if state.geometryFingerprint != geometryFingerprint {
            state = Persisted(
                geometryFingerprint: geometryFingerprint, jobs: [], done: []
            )
        }
        let done = Set(state.done)
        var queued = Set(state.jobs.map(doneKey))
        for index in cachedIndexes {
            let job = Job(
                bookUrl: bookUrl,
                index: index,
                priority: index == current ? 0
                    : abs(index - current) == 1 ? 1
                    : window.contains(index) ? 2 : 3
            )
            let key = doneKey(job)
            if done.contains(key) || queued.contains(key) { continue }
            state.jobs.append(job)
            queued.insert(key)
        }
        // 同书已有排队章按新当前章刷新优先级（翻章后相邻关系变了）。
        state.jobs = state.jobs.map { job in
            guard job.bookUrl == bookUrl else { return job }
            var job = job
            job.priority = job.index == current ? 0
                : abs(job.index - current) == 1 ? 1
                : window.contains(job.index) ? 2 : 3
            return job
        }
        state.jobs.sort {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return abs($0.index - current) < abs($1.index - current)
        }
        persistLocked()
    }

    /// 取下一个到期待排章（不移除，排完调 markDone/markFailed；
    /// 中途杀进程下次续排）。退避未到期的 job 跳过不忙循环。
    func nextJob(bookUrl: String) -> Job? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        let now = Date().timeIntervalSince1970
        return state.jobs.first {
            $0.bookUrl == bookUrl && $0.nextRetryAt <= now
        }
    }

    /// 本书最近一个退避到期时间（无待重试 job 时 nil），
    /// 队列循环据此睡到到期或退出等下次 startPreload 拉起。
    func nextRetryDate(bookUrl: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        let now = Date().timeIntervalSince1970
        return state.jobs
            .filter { $0.bookUrl == bookUrl && $0.nextRetryAt > now }
            .map(\.nextRetryAt).min()
            .map { Date(timeIntervalSince1970: $0) }
    }

    /// 预排失败：不记 done，attempts+1 并指数退避
    ///（60s 起、上限 1 小时），材料补齐/requeue 时清退避。
    func markFailed(_ job: Job) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        guard let position = state.jobs.firstIndex(where: {
            doneKey($0) == doneKey(job)
        }) else { return }
        state.jobs[position].attempts += 1
        let backoff = min(3600.0, 60.0 * pow(2.0, Double(state.jobs[position].attempts - 1)))
        state.jobs[position].nextRetryAt =
            Date().timeIntervalSince1970 + backoff
        persistLocked()
    }

    /// 包缺失/正文空：移除 job 但不记 done，包回来后
    /// 下次 enqueueAllCached 自然重新入队。
    func drop(_ job: Job) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        state.jobs.removeAll { doneKey($0) == doneKey(job) }
        persistLocked()
    }

    func markDone(_ job: Job) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        state.jobs.removeAll { doneKey($0) == doneKey(job) }
        let key = doneKey(job)
        if !state.done.contains(key) { state.done.append(key) }
        persistLocked()
    }

    /// 数据指纹变（热评补齐等）时单章重排：移出已排记录重新入队。
    func requeue(bookUrl: String, index: Int, priority: Int = 2) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        let job = Job(bookUrl: bookUrl, index: index, priority: priority)
        state.done.removeAll { $0 == doneKey(job) }
        if let position = state.jobs.firstIndex(where: {
            doneKey($0) == doneKey(job)
        }) {
            // 材料补齐触发重排：清退避立刻可排。
            state.jobs[position].attempts = 0
            state.jobs[position].nextRetryAt = 0
        } else {
            state.jobs.append(job)
            state.jobs.sort { $0.priority < $1.priority }
        }
        persistLocked()
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        return state.jobs.count
    }
}

/// 卡图后台渲染调度（目标2，孤岛口径）：热评/本章说 Top-3/图卡
/// 位图不在主线程逐张 ImageRenderer 渲，统一进这条后台并发队列
/// （最多 3 路并行，防整章几十张卡同时渲把 CPU 打满发热）。
/// - 同 artKey 在途去重：交付、预渲邻章、预排三路同时要同一张
///   卡只渲一次，其余等待者共享同一张图。
/// - 优先级：当前章 high、邻章 normal、其余缓存章 low，
///   与 ReaderPreLayoutQueue 的章优先级同一口径。
/// - 不做取消：渲完的卡进内存/盘缓存，下次翻回直接命中，
///   取消反而浪费已做的功；等待者被取消也只是不再等，
///   渲染照常完成并落缓存。
/// 本类型只管调度与去重，不碰 UI、不认卡片内容；真正的
/// CoreGraphics 绘制在 ReaderExtras.ReaderCardBitmapRenderer。
final class ReaderCardRenderQueue: @unchecked Sendable {
    static let shared = ReaderCardRenderQueue()

    private let operationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.panghu.reader.card-render"
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private let lock = NSLock()
    /// artKey → 等待者回调（结果以 AnyObject 擦除类型，
    /// 实际恒为 UIImage；回调负责 resume 各自的 continuation）。
    private var waiters: [String: [(AnyObject?) -> Void]] = [:]

    /// 提交一张卡的后台渲染：同 key 在途时不重复入队，
    /// 直接挂等待者共享结果。work 在后台队列执行，
    /// 必须是非主线程隔离的纯绘制（读快照 spec、写缓存）。
    func run<T: AnyObject>(
        key: String,
        priority: Operation.QueuePriority = .normal,
        work: @escaping @Sendable () -> T?
    ) async -> T? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if waiters[key] != nil {
                waiters[key]?.append { continuation.resume(returning: $0 as? T) }
                lock.unlock()
                return
            }
            waiters[key] = [{ continuation.resume(returning: $0 as? T) }]
            lock.unlock()

            let operation = BlockOperation { [weak self] in
                let result = work()
                guard let self else { return }
                self.lock.lock()
                let callbacks = self.waiters.removeValue(forKey: key) ?? []
                self.lock.unlock()
                // 先摘在途记录再唤醒：唤醒后立刻再要同 key 的
                // 调用方会走缓存命中，而不是挂到已完成的记录上。
                for callback in callbacks {
                    callback(result)
                }
            }
            operation.queuePriority = priority
            operationQueue.addOperation(operation)
        }
    }

    /// 在途卡数（诊断/汇报用，不参与调度决策）。
    var inFlightCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }
}
