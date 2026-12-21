import SwiftUI

/// MCP 打开阅读器时要呈现的书：后端书（Book）或本地书源书（OfflineSearchBook）。
struct MCPOpenBookRequest: Identifiable {
    let id = UUID()
    var book: Book?
    var localBook: OfflineSearchBook?
    var chapterIndex: Int?
    var title: String
}

/// 六期 app_open 扩面：非 Tab 页的打开请求（BookshelfView sheet 呈现）。
struct MCPPageRequest: Identifiable {
    let id = UUID()
    var page: String
}

/// AI 在线调试（MCP）的导航中枢：Tab 切换 + 打开阅读器 + 打开子页。
/// 新文件（1.9.105，第 21 条），不动阅读器核心；
/// MainTabView / BookshelfView 只订阅它。
/// 1.9.130：openMCPSettings / openMCPPageRequest 已删（AI 在线调试设置页
/// 在 1.9.129 随入口一起移除，无人再调用）。
/// 六期：requestedPage 承接 search/sources/audio/video/bookmarks/
/// cache/backup/css/modules/layout，BookshelfView 以 sheet 呈现
/// MCPPageDestinationView；mcp 无对应页，工具层明确报错。
@MainActor
final class MCPNavigator: ObservableObject {
    static let shared = MCPNavigator()

    /// Tab 序号：0 书架 / 1 发现 / 2 统计 / 3 我的 / 4 孤岛（Cay 搜索）。
    /// 孤岛追加为 4，保留旧调用方对统计/我的的 2/3 编号。
    @Published var selectedTab = 0
    /// 打开阅读器的请求；BookshelfView 的 fullScreenCover 订阅，关闭后自动清掉。
    @Published var openBook: MCPOpenBookRequest?
    /// 打开子页的请求；BookshelfView 的 sheet 订阅，关闭后自动清掉。
    @Published var requestedPage: MCPPageRequest?

    private init() {}

    func openTab(_ index: Int) {
        selectedTab = index
    }

    func openPage(_ page: String) {
        // 子页 sheet 挂在书架 Tab 上，先切回书架保证能呈现。
        selectedTab = 0
        requestedPage = MCPPageRequest(page: page)
    }
}

/// app_open 子页目的地（独立 struct，不进 BookshelfView body 类型链）。
/// 本地/后端分流与「我的」页入口同口径；video 无列表页，
/// 有继续观看进播放页、没有如实空态，不造假页面。
struct MCPPageDestinationView: View {
    let page: String
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var videoStore = VideoStore.shared

    var body: some View {
        NavigationStack {
            destination
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
    }

    @ViewBuilder
    private var destination: some View {
        switch page {
        case "search":
            if session.localMode { OfflineSearchView() } else { SearchView() }
        case "sources":
            if session.localMode { LocalSourceManagerView() } else { SourcesView() }
        case "cay":
            CaySearchView()
        case "caySources":
            CaySourcesView()
        case "audio":
            AudiobookListView()
        case "video":
            if let item = videoStore.continueWatchingSeries {
                VideoPlayerView(seriesID: item.id)
            } else {
                EmptyStateView(icon: "play.rectangle",
                               title: "还没有视频",
                               message: "视频从书源模块页面进入，这里没有继续观看记录。")
            }
        case "bookmarks":
            if session.localMode { LocalAllBookmarksView() } else { BookmarksView() }
        case "cache":
            CacheView()
        case "backup":
            if session.localMode { LocalBackupView() } else { BackupView() }
        case "css":
            ReaderCSSEditorView(
                themeRaw: UserDefaults.standard.string(forKey: "reader.theme")
                    ?? ReaderTheme.lilac.rawValue)
        case "modules":
            SourceModuleManagerView()
        case "layout":
            LayoutEditorView()
        default:
            EmptyStateView(icon: "questionmark.circle",
                           title: "没有这个页面",
                           message: page)
        }
    }
}
