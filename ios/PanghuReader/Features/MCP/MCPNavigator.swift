import SwiftUI

/// MCP 打开阅读器时要呈现的书：后端书（Book）或本地书源书（OfflineSearchBook）。
struct MCPOpenBookRequest: Identifiable {
    let id = UUID()
    var book: Book?
    var localBook: OfflineSearchBook?
    var chapterIndex: Int?
    var title: String
}

/// AI 在线调试（MCP）的导航中枢：Tab 切换 + 打开阅读器。
/// 新文件（1.9.105，第 21 条），不动阅读器核心；
/// MainTabView / BookshelfView 只订阅它。
/// 1.9.130：openMCPSettings / openMCPPageRequest 已删（AI 在线调试设置页
/// 在 1.9.129 随入口一起移除，无人再调用）。
@MainActor
final class MCPNavigator: ObservableObject {
    static let shared = MCPNavigator()

    /// Tab 序号：0 书架 / 1 发现 / 2 统计 / 3 我的。
    @Published var selectedTab = 0
    /// 打开阅读器的请求；BookshelfView 的 fullScreenCover 订阅，关闭后自动清掉。
    @Published var openBook: MCPOpenBookRequest?

    private init() {}

    func openTab(_ index: Int) {
        selectedTab = index
    }
}
