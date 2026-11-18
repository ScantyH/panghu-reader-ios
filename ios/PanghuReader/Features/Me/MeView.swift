import SwiftUI

struct MeView: View {
    @EnvironmentObject private var session: Session
    @State private var info: UserInfo?
    @State private var confirmLogout = false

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

                Section("阅读") {
                    NavigationLink { WebPageView(title: "书源管理", path: "sources") } label: {
                        Label("书源管理", systemImage: "link")
                    }
                    NavigationLink { WebPageView(title: "RSS 订阅", path: "rss") } label: {
                        Label("RSS 订阅", systemImage: "dot.radiowaves.left.and.right")
                    }
                    NavigationLink { WebPageView(title: "替换规则", path: "replace") } label: {
                        Label("替换规则", systemImage: "wand.and.stars")
                    }
                    NavigationLink { WebPageView(title: "书签", path: "bookmarks") } label: {
                        Label("书签", systemImage: "bookmark")
                    }
                    NavigationLink { WebPageView(title: "缓存管理", path: "cache") } label: {
                        Label("缓存管理", systemImage: "internaldrive")
                    }
                    NavigationLink { WebPageView(title: "阅读统计", path: "stats") } label: {
                        Label("阅读统计", systemImage: "chart.bar")
                    }
                }

                Section("数据") {
                    NavigationLink { WebPageView(title: "本地书与分组", path: "settings/shelf") } label: {
                        Label("本地书与分组", systemImage: "folder.badge.plus")
                    }
                    NavigationLink { WebPageView(title: "备份与恢复", path: "backup") } label: {
                        Label("备份与恢复", systemImage: "externaldrive")
                    }
                    NavigationLink { WebPageView(title: "WebDAV", path: "webdav") } label: {
                        Label("WebDAV", systemImage: "network")
                    }
                    NavigationLink { WebPageView(title: "书仓", path: "warehouse") } label: {
                        Label("书仓", systemImage: "books.vertical")
                    }
                }

                Section("账号") {
                    LabeledContent("实例", value: session.instance)
                    NavigationLink { WebPageView(title: "账号与密码", path: "settings/account") } label: {
                        Label("账号与密码", systemImage: "person.badge.key")
                    }
                    if info?.role == "admin" {
                        NavigationLink { WebPageView(title: "用户管理", path: "users") } label: {
                            Label("用户管理", systemImage: "person.2")
                        }
                    }
                    if session.authEnabled != false {
                        Button("退出登录", role: .destructive) { confirmLogout = true }
                    }
                }

                Section("关于") {
                    LabeledContent("版本", value: version)
                    if let url = session.client?.webURL(path: "bookshelf") {
                        Link(destination: url) {
                            Label("在浏览器打开网页版", systemImage: "safari")
                        }
                    }
                }
            }
            .navigationTitle("我的")
            .task { await load() }
            .confirmationDialog("退出登录后需要重新输入账号密码。", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    Task { await session.signOutRemotely() }
                }
                Button("取消", role: .cancel) {}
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
