import SwiftUI

@main
struct PanghuReaderApp: App {
    @UIApplicationDelegateAdaptor(PanghuAppDelegate.self) private var appDelegate
    @StateObject private var session = Session()
    @StateObject private var documentImport = DocumentImportCenter.shared
    // 1.9.129：App 主题与阅读器解耦——App 读 app.theme，阅读器继续读
    // reader.theme，各自存选中值；首次启动时 app.theme 从当前 reader.theme
    // 迁移过来。深色与否由 App 主题的 isDark 决定；
    // app.appearance（跟随系统/浅色/深色）退役。
    @AppStorage("app.theme") private var themeRaw = ReaderTheme.lilac.rawValue
    // 1.9.129：夜间模式（只管 App 页面）：开时强制深色；阅读器是否跟随
    // 由 app.nightModeForReader 决定（阅读器侧在 ReaderView 的 palette
    // 派生处读这两个 key）。
    @AppStorage("app.nightMode") private var nightMode = false
    @StateObject private var customThemes = CustomReaderThemeStore.shared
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
        // 1.9.97：用户导入的字体是进程级注册，启动时重新注册一遍。
        CustomFontStore.registerAll()
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024,
            diskPath: "PanghuCoverCache"
        )
    }

    private var appPalette: AppPalette {
        AppTheme.resolve(themeRaw: themeRaw, customThemes: customThemes.themes)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                // 后端模式与本地模式共用同一套主界面，只在数据来源上分流。
                if session.signedIn {
                    MainTabView()
                } else {
                    LoginView()
                }
            }
            .environmentObject(session)
            .environment(\.appPalette, appPalette)
            .preferredColorScheme(nightMode ? .dark : (appPalette.isDark ? .dark : .light))
            .tint(appPalette.accent)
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
                // 回到前台时确认会话还在；后端重启后旧 token 会返回 NEED_LOGIN，自动回登录页
                if phase == .active {
                    Task { await session.refreshUserInfo() }
                    Task.detached(priority: .utility) { AppCache.enforceLimitIfNeeded() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .panghuNeedsLogin)) { _ in
                session.signOut()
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
