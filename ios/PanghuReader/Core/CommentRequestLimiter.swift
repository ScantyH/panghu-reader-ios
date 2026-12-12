import Foundation

/// 全局评论请求限流：当前章、查看全部、预加载共用同一上限，
/// 避免三处各开并发叠加成一堆面板请求。等待者按优先级调度，
/// 取消时从队列移除，不占用名额。
/// 1.9.135：面板直拉改走 URLSession，不再受 2 个 WKWebView worker 限制，
/// 上限从 4 放到 8（与 fetchHotFirsts 每批 8 段对齐），一章热评一批并行出。
///
/// 孤岛口径（抢占）：当前章到达时不该等预加载把已发出的请求跑完。
/// 排队中的等待者靠 Task 取消摘除（已有）；已经拿到名额、请求已发出
/// 的持有者靠 lease 感知抢占——cancelActive(priority:) 只给活跃
/// lease 打取消标记、不动计数，持有者在下一个 await 检查点看到
/// lease.isCancelled 后自己取消底层请求并 release。标记与 release
/// 分开，是为了不双重扣减名额：谁拿到名额谁归还，抢占方只通知。
@MainActor
final class CommentRequestLimiter {
    // 1.9.167 阶段0止血：128 并发只是把同一个 WKWebView/书源队列堆满，
    // 超时后每段再三路兜底雪崩。降回 12，靠后端整章批量+流式交付提速。
    static let shared = CommentRequestLimiter(limit: 12)
    /// 1.9.168 孤岛分组隔离：qget 直拉单独一道闸（上限 4），
    /// 不再与后端批量/URLSession 直拉共用名额挤同一个 WKWebView；
    /// 超时僵尸 JS 有界，当前章批量路不受直拉拖累。
    static let qget = CommentRequestLimiter(limit: 4)

    /// 一次名额租约。acquireLease 拿到后，持有者用 isCancelled 感知
    /// 抢占（cancelActive 打的标记），用 release() 归还名额；
    /// release 幂等，重复调用不双重扣减。lease 只在 MainActor 上用，
    /// 与 limiter 同隔离域，不跨线程传递。
    @MainActor
    final class Lease {
        let id = UUID()
        let priority: CommentFetchPriority
        /// 被 cancelActive(priority:) 或 cancel() 标记后为 true。
        /// 标记不释放名额：持有者应尽快取消底层请求并 release()。
        private(set) var isCancelled = false
        /// 是否仍占着名额（已授予且未 release）。
        private(set) var isActive = false
        fileprivate weak var limiter: CommentRequestLimiter?

        fileprivate init(priority: CommentFetchPriority, limiter: CommentRequestLimiter) {
            self.priority = priority
            self.limiter = limiter
        }

        fileprivate func markCancelled() { isCancelled = true }
        fileprivate func markActive() { isActive = true }
        fileprivate func markReleased() { isActive = false }

        /// 只标记自己被抢占，不释放名额（与 cancelActive 同口径）。
        func cancel() { limiter?.cancel(lease: self) }

        /// 归还名额，幂等：第二次起无操作，不会误扣别人的名额。
        func release() { limiter?.release(lease: self) }
    }

    /// 活跃名额登记：lease 式与旧式 acquire 都登记，cancelActive
    /// 才能标记到已发出的请求；旧式持有者没有 lease 对象感知标记，
    /// 只能等它自己 release（迁移到 acquireLease 后才可抢占感知）。
    private struct ActiveRecord {
        let lease: Lease
        let sequence: Int
        /// true = 调用方持有 lease 对象；false = 旧式 acquire/release。
        let leaseBacked: Bool
    }

    private let limit: Int
    private var active = 0
    /// 分道记账：预加载最多占 3、查看全部最多占 4，当前章可用满
    /// 全局上限——预加载先到也占不满，当前章永远有空位，不用抢占
    /// 已运行请求（孤岛四组独立线程/队列的等价隔离）。
    private var activeByLane: [Int: Int] = [:]
    private var sequence = 0
    private var waiters: [Waiter] = []
    private var activeRecords: [UUID: ActiveRecord] = [:]

    private final class Waiter {
        let id = UUID()
        let lease: Lease
        let leaseBacked: Bool
        let sequence: Int
        let continuation: CheckedContinuation<Bool, Never>
        let priority: CommentFetchPriority
        init(lease: Lease, priority: CommentFetchPriority, leaseBacked: Bool,
             sequence: Int, continuation: CheckedContinuation<Bool, Never>) {
            self.priority = priority
            self.lease = lease
            self.leaseBacked = leaseBacked
            self.sequence = sequence
            self.continuation = continuation
        }
    }

    private final class WaiterIDBox: @unchecked Sendable {
        var id: UUID?
    }

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    private func laneCap(_ priority: CommentFetchPriority) -> Int {
        switch priority {
        case .preload: return min(3, limit)
        case .allComments: return min(4, limit)
        case .current: return limit
        }
    }

    private func canRun(_ priority: CommentFetchPriority) -> Bool {
        active < limit
            && (activeByLane[priority.rawValue] ?? 0) < laneCap(priority)
    }

    /// 授予名额：计数与登记同一步完成，cancelActive 才能找到它。
    private func grant(_ lease: Lease, leaseBacked: Bool) {
        active += 1
        activeByLane[lease.priority.rawValue, default: 0] += 1
        sequence += 1
        activeRecords[lease.id] = ActiveRecord(
            lease: lease, sequence: sequence, leaseBacked: leaseBacked)
        lease.markActive()
    }

    /// 归还一条已登记名额：按登记时的真实优先级扣减分道计数。
    private func retire(_ record: ActiveRecord) {
        activeRecords.removeValue(forKey: record.lease.id)
        active = max(0, active - 1)
        let lane = record.lease.priority.rawValue
        activeByLane[lane] = max(0, (activeByLane[lane] ?? 0) - 1)
        record.lease.markReleased()
        pump()
    }

    /// lease 式获取名额。返回 nil 表示等待期间被取消，调用方不应
    /// 发起请求、也不用 release。拿到 lease 后应在每个 await 检查点
    /// 看 lease.isCancelled（抢占标记），并在结束时 lease.release()。
    func acquireLease(priority: CommentFetchPriority) async -> Lease? {
        let lease = Lease(priority: priority, limiter: self)
        guard await acquire(lease: lease, leaseBacked: true) else { return nil }
        // 授予与外层取消竞速：已取消就立刻归还，不占着名额发请求。
        if Task.isCancelled {
            release(lease: lease)
            return nil
        }
        return lease
    }

    /// 返回 false 表示等待期间被取消，调用方不应发起请求、也不用 release。
    /// 旧式接口保留兼容；新代码（尤其预加载）请用 acquireLease，
    /// 否则 cancelActive 的抢占标记无人感知。
    func acquire(priority: CommentFetchPriority) async -> Bool {
        let lease = Lease(priority: priority, limiter: self)
        return await acquire(lease: lease, leaseBacked: false)
    }

    private func acquire(lease: Lease, leaseBacked: Bool) async -> Bool {
        if Task.isCancelled { return false }
        if canRun(lease.priority), waiters.isEmpty {
            grant(lease, leaseBacked: leaseBacked)
            return true
        }
        let box = WaiterIDBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                sequence += 1
                let waiter = Waiter(lease: lease, priority: lease.priority,
                                    leaseBacked: leaseBacked,
                                    sequence: sequence,
                                    continuation: continuation)
                box.id = waiter.id
                waiters.append(waiter)
                pump()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let id = box.id,
                      let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                let waiter = self.waiters.remove(at: index)
                waiter.lease.markCancelled()
                waiter.continuation.resume(returning: false)
            }
        }
    }

    /// 归还 lease 名额，幂等：已归还/从未授予时无操作，
    /// 不会误扣其它持有者的名额（抢占标记与归还分离的前提）。
    func release(lease: Lease) {
        guard let record = activeRecords[lease.id], record.lease === lease else {
            lease.markReleased()
            return
        }
        retire(record)
    }

    /// 只标记单个 lease 被抢占，不释放名额；持有者感知后自行
    /// 取消底层请求并 release。返回是否新打上标记。
    @discardableResult
    func cancel(lease: Lease) -> Bool {
        guard activeRecords[lease.id] != nil, !lease.isCancelled else { return false }
        lease.markCancelled()
        return true
    }

    /// 抢占某优先级全部已发出的请求：只给活跃 lease 打取消标记，
    /// 不动计数、不 pump——名额仍由持有者归还，避免双重 release
    /// 把上限放穿。排队中的等待者不在此列（靠 Task 取消摘除）。
    /// 返回本次新标记的数量。典型用法：当前章开拉前
    /// cancelActive(priority: .preload)。
    @discardableResult
    func cancelActive(priority: CommentFetchPriority) -> Int {
        var marked = 0
        for record in activeRecords.values
        where record.lease.priority == priority && !record.lease.isCancelled {
            record.lease.markCancelled()
            marked += 1
        }
        return marked
    }

    /// release 必须带 acquire 时的优先级，分道记账才对得上；
    /// 旧调用点不带参按 current 记（已逐处改传真实优先级）。
    /// 旧式归还只认领旧式登记（不误扣 lease 名额）；优先级对不上
    /// 时认领最旧的一条旧式登记并按其真实优先级扣减，计数不漂移；
    /// 无旧式登记时无操作（重复 release 不再误扣）。
    func release(priority: CommentFetchPriority = .current) {
        let legacy = activeRecords.values
            .filter { !$0.leaseBacked }
            .sorted { $0.sequence < $1.sequence }
        guard let record = legacy.first(where: { $0.lease.priority == priority })
            ?? legacy.first else { return }
        retire(record)
    }

    private func pump() {
        while active < limit, !waiters.isEmpty {
            waiters.sort {
                if $0.priority != $1.priority { return $0.priority > $1.priority }
                return $0.sequence < $1.sequence
            }
            // 跳过已达分道上限的等待者继续看下一个：预加载道满时
            // 当前章等待者照样放行，不被队首堵住。
            guard let index = waiters.firstIndex(where: { canRun($0.priority) })
            else { return }
            let waiter = waiters.remove(at: index)
            grant(waiter.lease, leaseBacked: waiter.leaseBacked)
            waiter.continuation.resume(returning: true)
        }
    }
}
