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
    }

    private struct Persisted: Codable {
        var geometryFingerprint: String
        var jobs: [Job]
        /// 已排完的章（同指纹下不重复排；指纹变整体清空）。
        var done: [String]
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
              let decoded = try? JSONDecoder().decode(Persisted.self, from: data)
        else { return }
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

    /// 取下一个待排章（不移除，排完调 markDone；中途杀进程下次续排）。
    func nextJob(bookUrl: String) -> Job? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        return state.jobs.first { $0.bookUrl == bookUrl }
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
        if !state.jobs.contains(where: { doneKey($0) == doneKey(job) }) {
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
