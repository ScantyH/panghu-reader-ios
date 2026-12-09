import SwiftUI

/// MCP 打开阅读器时要呈现的书：后端书（Book）或本地书源书（OfflineSearchBook）。
struct MCPOpenBookRequest: Identifiable {
    let id = UUID()
    var book: Book?
    var localBook: OfflineSearchBook?
    var chapterIndex: Int?
    var title: String
}

/// AI 在线调试（MCP）的导航中枢：Tab 切换 + 打开阅读器 + 打开 MCP 设置页。
/// 新文件（1.9.105，第 21 条），不动阅读器核心；
/// MainTabView / MeView / BookshelfView 只订阅它。
@MainActor
final class MCPNavigator: ObservableObject {
    static let shared = MCPNavigator()

    /// Tab 序号：0 书架 / 1 发现 / 2 统计 / 3 我的。
    @Published var selectedTab = 0
    /// 打开阅读器的请求；BookshelfView 的 fullScreenCover 订阅，关闭后自动清掉。
    @Published var openBook: MCPOpenBookRequest?
    /// 打开 MCP 设置页的请求序号；MeView 订阅，变了就 push MCP 设置页。
    @Published var openMCPPageRequest = 0

    private init() {}

    func openTab(_ index: Int) {
        selectedTab = index
    }

    func openMCPSettings() {
        selectedTab = 3
        // TabView 是懒加载：等“我的”页挂载后再发请求，否则 MeView 收不到。
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            self.openMCPPageRequest += 1
        }
    }
}
