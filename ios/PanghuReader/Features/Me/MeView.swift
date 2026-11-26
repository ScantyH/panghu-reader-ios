import SwiftUI

struct MeView: View {
    @EnvironmentObject private var session: Session
    @State private var info: UserInfo?
    @State private var showSwitchServer = false
    @State private var showStats = false
    @ObservedObject private var avatars = UserAvatarStore.shared
    @AppStorage("app.appearance") private var appearance = "system"

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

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

                Section("显示") {
                    Picker("外观", selection: $appearance) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }
                    .pickerStyle(.segmented)
                }

                Section("阅读") {
                    NavigationLink { SourcesView() } label: {
                        Label("书源管理", systemImage: "link")
                    }
                    Button {
                        showStats = true
                    } label: {
                        Label("阅读记录", systemImage: "chart.bar")
                    }
                    NavigationLink { BookmarksView() } label: {
                        Label("书签", systemImage: "bookmark")
                    }
                    NavigationLink { RssView() } label: {
                        Label("RSS 订阅", systemImage: "dot.radiowaves.left.and.right")
                    }
                    NavigationLink { ReplaceRulesView() } label: {
                        Label("替换规则", systemImage: "wand.and.stars")
                    }
                }

                Section("数据") {
                    NavigationLink { LocalBooksView() } label: {
                        Label("本地书与分组", systemImage: "folder.badge.plus")
                    }
                    NavigationLink { WarehouseView() } label: {
                        Label("书仓", systemImage: "books.vertical")
                    }
                    NavigationLink { CacheView() } label: {
                        Label("缓存管理", systemImage: "internaldrive")
                    }
                    NavigationLink { StorageUsageView() } label: {
                        Label("存储用量", systemImage: "chart.pie")
                    }
                    NavigationLink { BackupView() } label: {
                        Label("WebDAV 备份与恢复", systemImage: "externaldrive")
                    }
                }

                Section("设置") {
                    NavigationLink { NetworkCacheSettingsView() } label: {
                        Label("网络与缓存", systemImage: "internaldrive")
                    }
                    NavigationLink { AboutView() } label: {
                        Label("关于与版本信息", systemImage: "info.circle")
                    }
                }

                Section("服务器") {
                    LabeledContent("实例", value: session.instance)
                    Button {
                        showSwitchServer = true
                    } label: {
                        Label("切换后端 / 本地模式", systemImage: "arrow.triangle.2.circlepath")
                    }
                    NavigationLink { DiagnosticsView() } label: {
                        Label("诊断日志", systemImage: "list.bullet.rectangle")
                    }
                }

                Section("关于") {
                    LabeledContent("应用", value: "胖虎阅读")
                    LabeledContent("版本", value: version)
                    LabeledContent("最低系统", value: "iOS 26.0")
                    if let url = session.client?.webURL(path: "bookshelf") {
                        Link(destination: url) {
                            Label("在浏览器打开网页版", systemImage: "safari")
                        }
                    }
                }
            }
            .navigationTitle("我的")
            .task { await load() }
            .sheet(isPresented: $showSwitchServer) {
                ServerSwitchView()
            }
            .sheet(isPresented: $showStats) {
                StatsView()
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
