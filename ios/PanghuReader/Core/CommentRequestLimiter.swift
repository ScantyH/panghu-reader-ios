import Foundation

/// 全局评论请求限流：当前章、查看全部、预加载共用同一上限，
/// 避免三处各开并发叠加成一堆面板请求。等待者按优先级调度，
/// 取消时从队列移除，不占用名额。
/// 1.9.135：面板直拉改走 URLSession，不再受 2 个 WKWebView worker 限制，
/// 上限从 4 放到 8（与 fetchHotFirsts 每批 8 段对齐），一章热评一批并行出。
@MainActor
final class CommentRequestLimiter {
    // 1.9.167 阶段0止血：128 并发只是把同一个 WKWebView/书源队列堆满，
    // 超时后每段再三路兜底雪崩。降回 12，靠后端整章批量+流式交付提速。
    static let shared = CommentRequestLimiter(limit: 12)
    /// 1.9.168 孤岛分组隔离：qget 直拉单独一道闸（上限 4），
    /// 不再与后端批量/URLSession 直拉共用名额挤同一个 WKWebView；
    /// 超时僵尸 JS 有界，当前章批量路不受直拉拖累。
    static let qget = CommentRequestLimiter(limit: 4)

    private let limit: Int
    private var active = 0
    /// 分道记账：预加载最多占 3、查看全部最多占 4，当前章可用满
    /// 全局上限——预加载先到也占不满，当前章永远有空位，不用抢占
    /// 已运行请求（孤岛四组独立线程/队列的等价隔离）。
    private var activeByLane: [Int: Int] = [:]
    private var sequence = 0
    private var waiters: [Waiter] = []

    private final class Waiter {
        let id = UUID()
        let priority: CommentFetchPriority
        let sequence: Int
        let continuation: CheckedContinuation<Bool, Never>
        init(priority: CommentFetchPriority, sequence: Int,
             continuation: CheckedContinuation<Bool, Never>) {
            self.priority = priority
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

    private func markActive(_ priority: CommentFetchPriority) {
        active += 1
        activeByLane[priority.rawValue, default: 0] += 1
    }

    /// 返回 false 表示等待期间被取消，调用方不应发起请求、也不用 release。
    func acquire(priority: CommentFetchPriority) async -> Bool {
        if Task.isCancelled { return false }
        if canRun(priority), waiters.isEmpty {
            markActive(priority)
            return true
        }
        let box = WaiterIDBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                sequence += 1
                let waiter = Waiter(priority: priority, sequence: sequence,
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
                waiter.continuation.resume(returning: false)
            }
        }
    }

    /// release 必须带 acquire 时的优先级，分道记账才对得上；
    /// 旧调用点不带参按 current 记（已逐处改传真实优先级）。
    func release(priority: CommentFetchPriority = .current) {
        active = max(0, active - 1)
        activeByLane[priority.rawValue] = max(
            0, (activeByLane[priority.rawValue] ?? 0) - 1)
        pump()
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
            markActive(waiter.priority)
            waiter.continuation.resume(returning: true)
        }
    }
}
