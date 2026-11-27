import SwiftUI

struct MeView: View {
    @EnvironmentObject private var session: Session
    @State private var info: UserInfo?
    @State private var showSwitchServer = false
    @ObservedObject private var avatars = UserAvatarStore.shared
    @AppStorage("app.appearance") private var appearance = "system"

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
                    NavigationLink { CacheView() } label: {
                        Label("章节缓存", systemImage: "internaldrive")
                    }
                    NavigationLink { StorageUsageView() } label: {
                        Label("存储用量", systemImage: "chart.pie")
                    }
                    NavigationLink { BackupView() } label: {
                        Label("备份与恢复", systemImage: "externaldrive")
                    }
                    NavigationLink { ServerCacheView() } label: {
                        Label("服务端缓存", systemImage: "externaldrive.badge.icloud")
                    }
                    NavigationLink { LocalBooksView() } label: {
                        Label("本地书与分组", systemImage: "folder.badge.plus")
                    }
                    NavigationLink { WarehouseView() } label: {
                        Label("书仓", systemImage: "books.vertical")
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
            }
            .navigationTitle("我的")
            .task { await load() }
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
