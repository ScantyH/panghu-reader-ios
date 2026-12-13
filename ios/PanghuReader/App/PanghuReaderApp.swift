import SwiftUI

@main
struct PanghuReaderApp: App {
    @UIApplicationDelegateAdaptor(PanghuAppDelegate.self) private var appDelegate
    @StateObject private var session = Session()
    @StateObject private var documentImport = DocumentImportCenter.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 1.9.129：首次迁移——app.theme 还没存过时，从当前 reader.theme
        // 抄一份过来，之后两边各自存选中值、互不影响。
        if UserDefaults.standard.object(forKey: "app.theme") == nil {
            UserDefaults.standard.set(
                UserDefaults.standard.string(forKey: "reader.theme") ?? ReaderTheme.lilac.rawValue,
                forKey: "app.theme"
            )
        }
        // 1.9.133：1.9.129 的 app.nightMode==true 迁移为 dark 档，之后退役
        // app.nightMode（迁移完就删 key；只以夜间的旧开关为准，老的
        // app.appearance 残留值不参与迁移）。
        if UserDefaults.standard.bool(forKey: "app.nightMode") {
            UserDefaults.standard.set("dark", forKey: "app.appearance")
        }
        UserDefaults.standard.removeObject(forKey: "app.nightMode")
        // 1.9.97：用户导入的字体是进程级注册，启动时重新注册一遍。
        CustomFontStore.registerAll()
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024,
            diskPath: "PanghuCoverCache"
        )
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(session)
                .tint(.primary)
                .task {
                    await session.refreshUserInfo()
                    Task.detached(priority: .utility) { AppCache.enforceLimitIfNeeded() }
                }
                .task {
                    // 每小时醒一次；真正扫描按 24 小时间隔节流。
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 3600_000_000_000)
                        guard !Task.isCancelled else { return }
                        Task.detached(priority: .utility) { AppCache.enforceLimitIfNeeded() }
                    }
                }
                .onChange(of: scenePhase) { phase in
                    // PF-10：切后台时把本地书库待写入的进度/分组立即落盘，
                    // 兜底 save() 的 0.4 秒合并窗口，避免杀进程丢数据。
                    if phase == .background {
                        LocalLibrary.shared.flushPendingSave()
                    }
                    // 回到前台时确认会话还在；后端重启后旧 token 会返回 NEED_LOGIN，
                    // 由下方 onReceive 走自动重登（失败才回登录页）
                    if phase == .active {
                        Task { await session.refreshUserInfo() }
                        Task.detached(priority: .utility) { AppCache.enforceLimitIfNeeded() }
                    }
                }
                // NEED_LOGIN 不再直接 signOut：交给 Session 自动重登换新 token，
                // 带上失效 token 哈希以忽略迟到的旧通知；重登成功广播
                // .panghuDidRelogin，条件不满足或失败才回登录页回填。
                .onReceive(NotificationCenter.default.publisher(for: .panghuNeedsLogin)) { note in
                    session.handleNeedsLogin(tokenHash: note.userInfo?["tokenHash"] as? String)
                }
                .onOpenURL { url in
                    documentImport.handle(url)
                }
                .alert("书源导入", isPresented: Binding(
                    get: { documentImport.message != nil },
                    set: { if !$0 { documentImport.message = nil } }
                )) {
                    Button("好") { documentImport.message = nil }
                } message: {
                    Text(documentImport.message ?? "")
                }
        }
    }
}

/// 1.9.138：App 主题的 palette 计算必须放在视图层级里。之前
/// `PanghuReaderApp` 结构体里直接读 `@Environment(\.colorScheme)`，
/// App 不在视图层级内，拿到的恒是默认值 .light——跟随系统 + 系统深色时
/// isNightActive 恒为假，底色永远停在选中的浅色主题上；字色却是视图层
/// 的真实系统深色（变白），白字铺浅底、几乎看不清。挪到 RootView 里，
/// colorScheme 在视图层级内读，是活的，底色与字色用同一条线。
struct RootView: View {
    // 1.9.129：App 主题与阅读器解耦——App 读 app.theme，阅读器继续读
    // reader.theme，各自存选中值；首次启动时 app.theme 从当前 reader.theme
    // 迁移过来（迁移逻辑在 PanghuReaderApp.init）。
    // 1.9.133：夜间模式恢复三档，复用老 key app.appearance
    //（system 跟随系统 / light 白天 / dark 夜间；老用户手机可能还存着值）。
    // 夜间生效时 App 页面直接解析成品主题「夜间」ReaderTheme.dark；
    // 其余时候深色与否仍由 app.theme 的 isDark 决定。
    @AppStorage("app.theme") private var themeRaw = ReaderSettingsDefaults.themeRaw
    @AppStorage("app.appearance") private var appearance = ReaderSettingsDefaults.appAppearanceRaw
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var customThemes = CustomReaderThemeStore.shared
    @EnvironmentObject private var session: Session

    /// 夜间是否正作用在 App 页面上：dark 档恒生效；system 档跟系统深色走。
    private var isNightActive: Bool {
        appearance == "dark" || (appearance == "system" && colorScheme == .dark)
    }

    private var appPalette: AppPalette {
        if isNightActive {
            return AppTheme.resolve(themeRaw: ReaderTheme.dark.rawValue, customThemes: customThemes.themes)
        }
        return AppTheme.resolve(themeRaw: themeRaw, customThemes: customThemes.themes)
    }

    var body: some View {
        Group {
            // 后端模式与本地模式共用同一套主界面，只在数据来源上分流。
            if session.signedIn {
                MainTabView()
            } else {
                LoginView()
            }
        }
        // 1.9.151：主题底色铺满安全区，顶部状态栏/工具栏与底部标签栏
        // 下方不再露系统白底；所有主题与夜间模式同走 appPalette。
        .background(appPalette.base.ignoresSafeArea())
        .environment(\.appPalette, appPalette)
        .preferredColorScheme(appearance == "system" ? nil : (appearance == "dark" ? .dark : .light))
    }
}
