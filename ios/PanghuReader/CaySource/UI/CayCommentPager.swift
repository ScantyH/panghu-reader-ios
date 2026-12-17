import Foundation

/// 对应孤岛 `CayCore.CommentPager`（E1+E2 字段/成员名）：
/// comments / total / page / cursor / hasMore / isLoading / error / knownIDs / generation /
/// suspended / continuesAfterEmptyPage；fetch / refresh / loadMore / cancel / suspend / resume。
///
/// 纯 Foundation，可单元测试（不依赖 SwiftUI/Combine）。
final class CayCommentPager {

    typealias Fetch = (_ page: Int, _ cursor: String?) async throws -> CayCommentPage

    private let fetch: Fetch
    private let maxEmptySkips = 8

    private(set) var comments: [CayComment] = []
    private(set) var total: Int?
    private(set) var page = 1
    private(set) var cursor: String?
    private(set) var hasMore = true
    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var knownIDs: Set<String> = []
    private(set) var generation = 0
    private(set) var suspended = false

    /// 空页且 hasMore=true 时继续请求（§14.8 要求）。
    var continuesAfterEmptyPage = true
    /// 只有段评列表把 cursor 回传；本章说与回复只传 page。
    var passesCursor = true
    /// 状态变化回调（SwiftUI 侧用它刷新界面）。
    var onChange: (() -> Void)?

    init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    func refresh() async {
        generation += 1
        comments = []
        total = nil
        page = 1
        cursor = nil
        hasMore = true
        error = nil
        knownIDs = []
        onChange?()
        await fetchNext()
    }

    func loadMore() async {
        guard hasMore, !isLoading, !suspended else { return }
        await fetchNext()
    }

    func cancel() {
        generation += 1
        isLoading = false
        onChange?()
    }

    func suspend() { suspended = true }

    func resume() { suspended = false }

    private func fetchNext() async {
        let currentGeneration = generation
        isLoading = true
        error = nil
        onChange?()
        var skips = 0
        while true {
            let requestedPage = page
            let requestedCursor = passesCursor ? cursor : nil
            do {
                let result = try await fetch(requestedPage, requestedCursor)
                guard currentGeneration == generation else { return }
                let added = appendNew(result.comments)
                total = result.total ?? total
                cursor = result.cursor
                let more = result.hasMore(page: requestedPage)
                let isEmpty = result.comments.isEmpty
                if isEmpty && more && continuesAfterEmptyPage && skips < maxEmptySkips {
                    // 空页但 hasMore：继续往后请求，页码推进。
                    page = requestedPage + 1
                    skips += 1
                    continue
                }
                if !isEmpty && added == 0 && more {
                    // 非空重复页没有新 ID：停止（文档 §14.6 回复去重口径）。
                    hasMore = false
                    break
                }
                hasMore = more
                page = requestedPage + 1
                break
            } catch {
                guard currentGeneration == generation else { return }
                self.error = error.localizedDescription
                // 失败不提前推进页码：同一页重试使用同一游标。
                hasMore = true
                break
            }
        }
        isLoading = false
        onChange?()
    }

    @discardableResult
    private func appendNew(_ incoming: [CayComment]) -> Int {
        var added = 0
        for comment in incoming where knownIDs.insert(comment.id).inserted {
            comments.append(comment)
            added += 1
        }
        return added
    }
}
