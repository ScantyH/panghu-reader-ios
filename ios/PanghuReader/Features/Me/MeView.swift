import SwiftUI

/// 「我的」页：后端模式与本地模式共用同一套列表、同一套液态玻璃样式。
/// 本地模式只是把目标页换成等价的本机实现，服务器专属的入口不伪造。
struct MeView: View {
    @EnvironmentObject private var session: Session
    @State private var info: UserInfo?
    @State private var showSwitchServer = false
    /// 菜单落位：设置拼音搜索（标题/全拼/首字母，见 SettingsSearchRegistry）。
    @State private var settingsQuery = ""
    private var isSearchingSettings: Bool {
        !settingsQuery.trimmingCharacters(in: .whitespaces).isEmpty
    }
    private var settingsResults: [SettingsSearchItem] {
        SettingsSearchRegistry.search(settingsQuery, localMode: session.localMode)
    }
    @ObservedObject private var avatars = UserAvatarStore.shared
    // 1.9.111：下载管理入口右端显示进行中的任务数。
    @ObservedObject private var audioStore = AudiobookStore.shared
    @ObservedObject private var videoStore = VideoStore.shared
    private var activeDownloadCount: Int {
        audioStore.downloadProgress.count + videoStore.downloadProgress.count
    }
    // 1.9.129：App 外观跟 app.theme 走（只管 App 页面，与阅读器的
    // reader.theme 解耦）；深色由主题的 isDark 决定，夜间模式见主题页。
    @AppStorage("app.theme") private var themeRaw = ReaderTheme.lilac.rawValue
    @StateObject private var customThemes = CustomReaderThemeStore.shared
    @Environment(\.appPalette) private var palette

    var body: some View {
        NavigationStack {
            List {
                if isSearchingSettings {
                    settingsSearchSection
                } else {
                Section {
                    NavigationLink {
                        AccountView()
                    } label: {
                        HStack(spacing: 14) {
                            UserAvatarView(
                                localImage: session.localMode ? avatars.image : nil,
                                remoteAvatar: info?.avatar ?? "",
                                size: 54
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(session.username.isEmpty ? (session.localMode ? "本地用户" : "未登录") : session.username)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(session.localMode ? "本地模式" : (info?.role == "admin" ? "管理员" : "普通用户"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .listRowBackground(palette.cardFill)

                Section("显示") {
                    NavigationLink {
                        AppThemePickerView()
                    } label: {
                        HStack {
                            Label("外观主题", systemImage: "paintpalette")
                            Spacer()
                            Text(AppTheme.displayName(themeRaw: themeRaw, customThemes: customThemes.themes))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    // 1.9.129：阅读外观独立保留，提到我的页一级，放在主题正下方；
                    NavigationLink {
                        ReaderAppearancePage()
                    } label: {
                        Label("阅读外观", systemImage: "textformat")
                    }
                    // 菜单落位：阅读设置独立页（点击区域/上滑退出/面板高度等），
                    // 与阅读器内设置面板同一份 AppStorage。
                    NavigationLink {
                        ReaderSettingsPage()
                    } label: {
                        Label("阅读设置", systemImage: "hand.tap")
                    }
                    // 六期：HTML 布局容器（25 区域自定义布局编辑）。
                    NavigationLink {
                        LayoutEditorView()
                    } label: {
                        Label("布局容器", systemImage: "rectangle.3.group")
                    }
                }
                .listRowBackground(palette.cardFill)

                Section("阅读") {
                    NavigationLink {
                        if session.localMode { LocalSourceManagerView() } else { SourcesView() }
                    } label: {
                        Label("书源管理", systemImage: "link")
                    }
                    NavigationLink {
                        if session.localMode { LocalAllBookmarksView() } else { BookmarksView() }
                    } label: {
                        Label("书签管理", systemImage: "bookmark")
                    }
                    NavigationLink {
                        AudiobookListView()
                    } label: {
                        Label("有声书", systemImage: "headphones")
                    }
                    NavigationLink {
                        DownloadCenterView()
                    } label: {
                        HStack {
                            Label("下载管理", systemImage: "arrow.down.circle")
                            Spacer()
                            if activeDownloadCount > 0 {
                                Text("\(activeDownloadCount) 个任务")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    NavigationLink {
                        if session.localMode { LocalReplaceRulesView() } else { ReplaceRulesView() }
                    } label: {
                        Label("替换规则", systemImage: "wand.and.stars")
                    }
                    NavigationLink {
                        if session.localMode { LocalRssView() } else { RssView() }
                    } label: {
                        Label("RSS 订阅", systemImage: "dot.radiowaves.left.and.right")
                    }
                }
                .listRowBackground(palette.cardFill)

                Section("数据") {
                    NavigationLink {
                        BookGroupsView()
                    } label: {
                        Label("书籍与分组", systemImage: "folder.badge.plus")
                    }
                    NavigationLink {
                        if session.localMode { LocalBooksView() } else { WarehouseView() }
                    } label: {
                        Label("书仓管理", systemImage: "books.vertical")
                    }
                    // 1.9.129：存储中间页删了，三个子入口直接升到这里。
                    NavigationLink {
                        StorageUsageView()
                    } label: {
                        Label("存储用量", systemImage: "chart.pie")
                    }
                    NavigationLink {
                        CacheView()
                    } label: {
                        Label("章节缓存", systemImage: "internaldrive")
                    }
                    if !session.localMode {
                        NavigationLink {
                            ServerCacheView()
                        } label: {
                            Label("服务端缓存", systemImage: "externaldrive.badge.icloud")
                        }
                    }
                    NavigationLink {
                        if session.localMode { LocalBackupView() } else { BackupView() }
                    } label: {
                        Label("备份与恢复", systemImage: "externaldrive")
                    }
                }
                .listRowBackground(palette.cardFill)

                NavigationLink {
                    AboutView()
                } label: {
                    Label("关于与版本信息", systemImage: "info.circle")
                }
                .listRowBackground(palette.cardFill)

                Section("服务器") {
                    LabeledContent("实例", value: session.localMode ? "本地模式" : session.instance)
                    Button {
                        showSwitchServer = true
                    } label: {
                        Label("切换后端 / 本地模式", systemImage: "arrow.triangle.2.circlepath")
                    }
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        Label("诊断日志", systemImage: "list.bullet.rectangle")
                    }
                    if session.localMode {
                        Button("退出本地模式", role: .destructive) {
                            session.exitLocalMode()
                        }
                    }
                }
                .listRowBackground(palette.cardFill)
                }
            }
            .searchable(text: $settingsQuery,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索设置（支持拼音）")
            .appThemedList(palette: palette)
            .navigationTitle("我的")
            .task { await load() }
            .sheet(isPresented: $showSwitchServer) {
                ServerSwitchView()
            }
        }
    }

    /// 设置搜索结果：命中直达目标页；无结果给空态与清除入口。
    @ViewBuilder
    private var settingsSearchSection: some View {
        if settingsResults.isEmpty {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "text.magnifyingglass")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("没有找到设置项")
                        .font(.headline)
                    Text("试试中文、全拼或首字母，如「气泡」「qipao」「qp」。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("清除搜索") { settingsQuery = "" }
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
            .listRowBackground(palette.cardFill)
        } else {
            Section("设置") {
                ForEach(settingsResults) { item in
                    NavigationLink {
                        SettingsSearchDestinationView(
                            item: item, localMode: session.localMode)
                    } label: {
                        Label(item.title, systemImage: item.icon)
                    }
                }
            }
            .listRowBackground(palette.cardFill)
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        info = try? await client.userInfo()
        if let info, !info.username.isEmpty {
            session.username = info.username
        }
    }
}

