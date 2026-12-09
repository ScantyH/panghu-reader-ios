import SwiftUI

/// 设置搜索（1.9.97，第 17 条）：索引我的页与各功能页的设置项，
/// 搜到点一下跳到对应页面。放在我的页的 NavigationStack 里推，
/// 这里不另建 NavigationStack。
struct SettingsSearchView: View {
    @EnvironmentObject private var session: Session
    @State private var query = ""
    @State private var showSwitchServer = false

    private enum Destination {
        case account, appAppearance, readerAppearance, sources, bookmarks, rss,
             replaceRules, preloadCache, bookGroups, warehouse, chapterCache,
             storageUsage, serverCache, backup, about, diagnostics, switchServer
    }

    private struct Entry: Identifiable {
        let id = UUID()
        let title: String
        let keywords: String
        let icon: String
        let section: String
        let destination: Destination
    }

    private var entries: [Entry] {
        var list: [Entry] = [
            Entry(title: "阅读外观", keywords: "外观 字体 字号 行距 段距 翻页 动画 背景 亮度 标题 简繁 加载动画 菜单",
                  icon: "textformat", section: "阅读", destination: .readerAppearance),
            Entry(title: "App 外观", keywords: "外观 浅色 深色 跟随系统 主题 夜间",
                  icon: "moon", section: "阅读", destination: .appAppearance),
            Entry(title: "书源管理", keywords: "书源 换源 导入书源 书源包 批量测试 扫码",
                  icon: "link", section: "阅读", destination: .sources),
            Entry(title: "书签", keywords: "书签 标记",
                  icon: "bookmark", section: "阅读", destination: .bookmarks),
            Entry(title: "RSS 订阅", keywords: "RSS 订阅 订阅源",
                  icon: "dot.radiowaves.left.and.right", section: "阅读", destination: .rss),
            Entry(title: "替换规则", keywords: "替换规则 净化 正则 屏蔽词",
                  icon: "wand.and.stars", section: "阅读", destination: .replaceRules),
            Entry(title: "预加载与缓存", keywords: "预加载 缓存 后台加载 缓存章节 预缓存",
                  icon: "square.stack.3d.down.right", section: "阅读", destination: .preloadCache),
            Entry(title: "书籍与分组", keywords: "书籍 分组 移动分组 书架分组",
                  icon: "folder.badge.plus", section: "数据", destination: .bookGroups),
            Entry(title: "书仓管理", keywords: "书仓 仓库 文件 导入书 TXT PDF",
                  icon: "books.vertical", section: "数据", destination: .warehouse),
            Entry(title: "章节缓存", keywords: "章节缓存 缓存 清缓存",
                  icon: "internaldrive", section: "数据", destination: .chapterCache),
            Entry(title: "存储用量", keywords: "存储 用量 空间 大小",
                  icon: "chart.pie", section: "数据", destination: .storageUsage),
            Entry(title: "备份与恢复", keywords: "备份 恢复 WebDAV 导出 导入备份",
                  icon: "externaldrive", section: "数据", destination: .backup),
            Entry(title: "关于与版本信息", keywords: "关于 版本 更新",
                  icon: "info.circle", section: "设置", destination: .about),
            Entry(title: "诊断日志", keywords: "诊断 日志",
                  icon: "list.bullet.rectangle", section: "服务器", destination: .diagnostics),
            Entry(title: "切换后端 / 本地模式", keywords: "切换 后端 本地模式 服务器 实例 地址",
                  icon: "arrow.triangle.2.circlepath", section: "服务器", destination: .switchServer),
        ]
        // 服务端缓存只在后端模式有入口，本地模式不列。
        if !session.localMode {
            list.insert(
                Entry(title: "服务端缓存", keywords: "服务端缓存 后端缓存",
                      icon: "externaldrive.badge.icloud", section: "数据", destination: .serverCache),
                at: list.firstIndex(where: { $0.destination == .backup }) ?? list.count
            )
        }
        return list
    }

    private var filteredEntries: [Entry] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return entries }
        return entries.filter {
            $0.title.localizedCaseInsensitiveContains(key)
                || $0.keywords.localizedCaseInsensitiveContains(key)
                || $0.section.localizedCaseInsensitiveContains(key)
        }
    }

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ForEach(["阅读", "数据", "设置", "服务器"], id: \.self) { section in
                    let rows = filteredEntries.filter { $0.section == section }
                    if !rows.isEmpty {
                        Section(section) {
                            ForEach(rows) { entry in row(entry) }
                        }
                    }
                }
            } else if filteredEntries.isEmpty {
                Text("没有找到相关设置")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(filteredEntries) { entry in row(entry) }
            }
        }
        .navigationTitle("设置搜索")
        .searchable(text: $query, prompt: "搜索设置")
        .sheet(isPresented: $showSwitchServer) {
            ServerSwitchView()
        }
    }

    @ViewBuilder
    private func row(_ entry: Entry) -> some View {
        // 切换后端页自带 NavigationStack，用 sheet 打开，不走 push。
        if entry.destination == .switchServer {
            Button { showSwitchServer = true } label: {
                Label(entry.title, systemImage: entry.icon)
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink { destination(for: entry.destination) } label: {
                Label(entry.title, systemImage: entry.icon)
            }
        }
    }

    @ViewBuilder
    private func destination(for target: Destination) -> some View {
        switch target {
        case .account: AccountView()
        case .appAppearance: AppAppearancePage()
        case .readerAppearance: ReaderAppearancePage()
        case .sources:
            if session.localMode { LocalSourceManagerView() } else { SourcesView() }
        case .bookmarks:
            if session.localMode { LocalAllBookmarksView() } else { BookmarksView() }
        case .rss:
            if session.localMode { LocalRssView() } else { RssView() }
        case .replaceRules:
            if session.localMode { LocalReplaceRulesView() } else { ReplaceRulesView() }
        case .preloadCache: NetworkCacheSettingsView()
        case .bookGroups: BookGroupsView()
        case .warehouse:
            if session.localMode { LocalBooksView() } else { WarehouseView() }
        case .chapterCache: CacheView()
        case .storageUsage: StorageUsageView()
        case .serverCache: ServerCacheView()
        case .backup:
            if session.localMode { LocalBackupView() } else { BackupView() }
        case .about: AboutView()
        case .diagnostics: DiagnosticsView()
        case .switchServer: ServerSwitchView()
        }
    }
}

/// App 外观独立页：与我的页里同一份 AppStorage（跟随系统/浅色/深色）。
private struct AppAppearancePage: View {
    @AppStorage("app.appearance") private var appearance = "system"

    var body: some View {
        Form {
            Picker("外观", selection: $appearance) {
                Text("跟随系统").tag("system")
                Text("浅色").tag("light")
                Text("深色").tag("dark")
            }
            .pickerStyle(.segmented)
        }
        .navigationTitle("App 外观")
    }
}

/// 阅读外观独立页：复用 ReaderDisplayPanel，绑定同一份 AppStorage；
/// 在阅读器外改完，下次进阅读器即生效，onApply 不需要重排当前阅读器
/// （阅读器没打开）；面板里的「完成」点按后退回搜索页。
private struct ReaderAppearancePage: View {
    @AppStorage("reader.fontSize") private var fontSize = 19.0
    @AppStorage("reader.lineHeight") private var lineHeight = 1.9
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = 0.85
    @AppStorage("reader.letterSpacing") private var letterSpacing = 0.0
    @AppStorage("reader.firstLineIndent") private var firstLineIndent = 2.0
    @AppStorage("reader.textAlignment") private var textAlignment = "leading"
    @AppStorage("reader.theme") private var themeRaw = ReaderTheme.lilac.rawValue
    @AppStorage("reader.turnMode") private var turnMode = "curl"
    @AppStorage("reader.leftPadding") private var leftPadding = 8.0
    @AppStorage("reader.rightPadding") private var rightPadding = 8.0
    @AppStorage("reader.topPadding") private var topPadding = 0.0
    @AppStorage("reader.bottomPadding") private var bottomPadding = 0.0
    @AppStorage("reader.titleScale") private var titleScale = 1.3
    @AppStorage("reader.fontName") private var fontName = "Songti SC"
    @AppStorage("reader.convert") private var convertMode = ""
    @AppStorage("reader.showPageHUD") private var showPageHUD = true
    @AppStorage("reader.pageHUDAlign") private var pageHUDAlign = "leading"
    @AppStorage("reader.showPercentHUD") private var showPercentHUD = true
    @AppStorage("reader.percentHUDAlign") private var percentHUDAlign = "trailing"
    @AppStorage("reader.loadingStyle") private var loadingStyle = "pulse"
    @AppStorage("reader.loadingSize") private var loadingSize = 1.0
    @AppStorage("reader.loadingSpeed") private var loadingSpeed = 1.0

    var body: some View {
        ReaderDisplayPanel(
            fontSize: $fontSize,
            lineHeight: $lineHeight,
            paragraphSpacing: $paragraphSpacing,
            letterSpacing: $letterSpacing,
            firstLineIndent: $firstLineIndent,
            textAlignment: $textAlignment,
            themeRaw: $themeRaw,
            turnMode: $turnMode,
            leftPadding: $leftPadding,
            rightPadding: $rightPadding,
            topPadding: $topPadding,
            bottomPadding: $bottomPadding,
            titleScale: $titleScale,
            fontName: $fontName,
            convertMode: $convertMode,
            showPageHUD: $showPageHUD,
            pageHUDAlign: $pageHUDAlign,
            showPercentHUD: $showPercentHUD,
            percentHUDAlign: $percentHUDAlign,
            loadingStyle: $loadingStyle,
            loadingSize: $loadingSize,
            loadingSpeed: $loadingSpeed,
            onApply: {}
        )
    }
}
