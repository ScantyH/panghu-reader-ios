import SwiftUI

/// 「我的」页：后端模式与本地模式共用同一套列表、同一套液态玻璃样式。
/// 本地模式只是把目标页换成等价的本机实现，服务器专属的入口不伪造。
struct MeView: View {
    @EnvironmentObject private var session: Session
    @State private var info: UserInfo?
    @State private var showSwitchServer = false
    // 1.9.105：MCP app_open 打不开“AI 在线调试”页时从这里 push。
    @State private var showMCP = false
    @StateObject private var mcpNavigator = MCPNavigator.shared
    @ObservedObject private var avatars = UserAvatarStore.shared
    // 1.9.111：下载管理入口右端显示进行中的任务数。
    @ObservedObject private var audioStore = AudiobookStore.shared
    @ObservedObject private var videoStore = VideoStore.shared
    private var activeDownloadCount: Int {
        audioStore.downloadProgress.count + videoStore.downloadProgress.count
    }
    // 1.9.110：外观跟 reader.theme 走（与阅读器同一套选中状态）；
    // app.appearance（跟随系统/浅色/深色）退役，深色由主题的 isDark 决定。
    @AppStorage("reader.theme") private var themeRaw = ReaderTheme.lilac.rawValue
    @StateObject private var customThemes = CustomReaderThemeStore.shared
    @Environment(\.appPalette) private var palette

    var body: some View {
        NavigationStack {
            List {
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
                            Label("主题", systemImage: "paintpalette")
                            Spacer()
                            Text(AppTheme.displayName(themeRaw: themeRaw, customThemes: customThemes.themes))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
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
                        Label("书签", systemImage: "bookmark")
                    }
                    NavigationLink {
                        if session.localMode { LocalRssView() } else { RssView() }
                    } label: {
                        Label("RSS 订阅", systemImage: "dot.radiowaves.left.and.right")
                    }
                    NavigationLink {
                        AudiobookListView()
                    } label: {
                        Label("有声书", systemImage: "headphones")
                    }
                    NavigationLink {
                        VideoListView()
                    } label: {
                        Label("视频", systemImage: "film")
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
                        NetworkCacheSettingsView()
                    } label: {
                        Label("预加载与缓存", systemImage: "square.stack.3d.down.right")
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
                    NavigationLink {
                        CacheView()
                    } label: {
                        Label("章节缓存", systemImage: "internaldrive")
                    }
                    NavigationLink {
                        StorageUsageView()
                    } label: {
                        Label("存储用量", systemImage: "chart.pie")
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

                Section("设置") {
                    NavigationLink {
                        SettingsSearchView()
                    } label: {
                        Label("设置搜索", systemImage: "magnifyingglass")
                    }
                    NavigationLink {
                        AboutView()
                    } label: {
                        Label("关于与版本信息", systemImage: "info.circle")
                    }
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
                    NavigationLink {
                        MCPSettingsView()
                    } label: {
                        Label("AI 在线调试", systemImage: "terminal")
                    }
                    if session.localMode {
                        Button("退出本地模式", role: .destructive) {
                            session.exitLocalMode()
                        }
                    }
                }
                .listRowBackground(palette.cardFill)
            }
            .appThemedList(palette: palette)
            .navigationTitle("我的")
            .task { await load() }
            .navigationDestination(isPresented: $showMCP) { MCPSettingsView() }
            .onChange(of: mcpNavigator.openMCPPageRequest) { _, _ in showMCP = true }
            .sheet(isPresented: $showSwitchServer) {
                ServerSwitchView()
            }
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

