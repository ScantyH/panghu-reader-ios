import SwiftUI

struct MeView: View {
    @EnvironmentObject private var session: Session
    @State private var info: UserInfo?
    @State private var confirmLogout = false
    @State private var cacheMessage: String?
    @State private var showSwitchServer = false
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
                    HStack(spacing: 14) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 46))
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(session.username.isEmpty ? "未登录" : session.username)
                                .font(.headline)
                            Text(info?.role == "admin" ? "管理员" : "普通用户")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }

                Section("账号") {
                    NavigationLink { AccountView() } label: {
                        Label("账号与密码", systemImage: "person.badge.key")
                    }
                    if info?.role == "admin" {
                        NavigationLink { UsersView() } label: {
                            Label("用户管理", systemImage: "person.2")
                        }
                    }
                    Button("退出登录", role: .destructive) { confirmLogout = true }
                }

                Section("阅读") {
                    NavigationLink { SourcesView() } label: {
                        Label("书源管理", systemImage: "link")
                    }
                    NavigationLink { BookmarksView() } label: {
                        Label("书签", systemImage: "bookmark")
                    }
                    NavigationLink { CacheView() } label: {
                        Label("缓存管理", systemImage: "internaldrive")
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
                    NavigationLink { BackupView() } label: {
                        Label("WebDAV 备份与恢复", systemImage: "externaldrive")
                    }
                    NavigationLink { WarehouseView() } label: {
                        Label("书仓", systemImage: "books.vertical")
                    }
                    Button("清除本地阅读缓存") {
                        ReaderCache.clear()
                        cacheMessage = "已清除本地阅读缓存（已读章节的离线副本）"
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

                Section("显示") {
                    Picker("外观", selection: $appearance) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }
                    .pickerStyle(.segmented)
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
            .confirmationDialog("退出后回到连接页，可以换服务器或换账号；本地阅读缓存会保留。", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    Task { await session.signOutRemotely() }
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: $showSwitchServer) {
                ServerSwitchView()
            }
            .alert("提示", isPresented: Binding(
                get: { cacheMessage != nil },
                set: { if !$0 { cacheMessage = nil } }
            )) {
                Button("好") { cacheMessage = nil }
            } message: {
                Text(cacheMessage ?? "")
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
