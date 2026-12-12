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

    private let limit: Int
    private var active = 0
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

    /// 返回 false 表示等待期间被取消，调用方不应发起请求、也不用 release。
    func acquire(priority: CommentFetchPriority) async -> Bool {
        if Task.isCancelled { return false }
        if active < limit, waiters.isEmpty {
            active += 1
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

    func release() {
        active = max(0, active - 1)
        pump()
    }

    private func pump() {
        while active < limit, !waiters.isEmpty {
            waiters.sort {
                if $0.priority != $1.priority { return $0.priority > $1.priority }
                return $0.sequence < $1.sequence
            }
            let waiter = waiters.removeFirst()
            active += 1
            waiter.continuation.resume(returning: true)
        }
    }
}
