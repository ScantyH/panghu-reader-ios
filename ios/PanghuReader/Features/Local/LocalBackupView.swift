import SwiftUI

/// 本地备份（1.9.115，第 2 条借鉴：备份完整度对齐模板“一键完整备份”）。
/// v1 已有：本地书、分组、封面、书源文件、书签、替换规则、RSS、书源网络书。
/// v2 新增（全部可选，老 v1 备份照样能解出来，缺的字段恢复时不动）：
/// 自定义主题、听书配置、阅读/书架/搜索设置、搜索历史。
/// 不进备份的：WebDAV 地址与密码（备份目的地与凭证不该进备份文件）、
/// 章节缓存正文（体积大，恢复后按需重拉）、统计（服务端算的）、
/// 有声书/视频（条目指向本机媒体文件，光备条目没用）、
/// 密钥类（MiMo API Key、CustomTTS 里带 auth/key/token 的请求头）。
struct LocalBackupPayload: Codable {
    var version: Int = 3
    var createdAt: Double
    var books: [LocalBook]
    var groups: [String]
    var covers: [String: Data]
    var sources: [LocalSourceBackup]
    var bookmarks: [LocalBookmark]
    var replaceRules: [LocalReplaceRule]? = nil
    var rssFeeds: [String]? = nil
    /// 书源网络书（本地模式搜索后加入书架的书）。
    var sourceBooks: [LocalSourceBook]? = nil
    /// “我的主题”（1.9.100 自定义主题，Application Support 里的 themes.json）。
    var customThemes: [CustomReaderTheme]? = nil
    /// 听书配置（1.9.102 / 1.9.109）：引擎、音色、语速、定时与三路服务配置。
    var tts: LocalTTSBackup? = nil
    /// 阅读/书架/搜索设置（reader.* 等 AppStorage 键，只存用户改过的）。
    var settings: LocalSettingsSnapshot? = nil
    /// 搜索历史（最近 10 个关键词，后端与本地搜索共用同一份）。
    var searchHistory: [String]? = nil
    /// 四期 CSS 叠加层（按 themeRaw 索引；老备份无此字段照样解）。
    var themeOverlays: [String: ReaderThemeOverlay]? = nil
    /// 五期书源模块（.cay 全量，含启停与顺序；老备份无此字段照样解，
    /// 缺失时恢复不动现有模块）。
    var sourceModules: [SourceModule]? = nil
    /// 五期导入朗读源与选中项（老备份无此字段照样解，缺失时不动现有朗读源）。
    var ttsSources: [ImportedTTSSource]? = nil
    var ttsSelectedSourceID: String? = nil
    /// 六期布局容器文档（日/夜两套+总开关的导出 JSON，老备份无此字段照样解）。
    var layoutDocuments: Data? = nil
}

/// 听书配置快照（1.9.115）。密钥不进备份：MiMo 的 apiKey 备份时强制置空，
/// CustomTTS 里名字含 auth/key/token 的请求头备份时去掉；恢复时原有密钥保留。
struct LocalTTSBackup: Codable {
    var engine: String?
    var rate: Double?
    var voice: String?
    var edgeVoice: String?
    var dialogueVoice: String?
    var dialogueDistinction: Bool?
    var prefetchNext: Bool?
    var skipSilence: Bool?
    var followReading: Bool?
    var continuousReading: Bool?
    var stopAtChapterEnd: Bool?
    var sleepMinutes: Int?
    // 多角色与预合成（大改版一期）：新字段全可选，老备份照样能解。
    var multiRole: Bool?
    var roles: [TTSRole]?
    var roleScriptEnabled: Bool?
    var roleScript: String?
    var preSynthesizeCount: Int?
    var trimSilence: Bool?
    var http: HttpTTSConfig?
    var custom: CustomTTSConfig?
    var mimo: MiMoTTSConfig?
}

/// 阅读/书架/搜索设置快照（1.9.115）：只存 UserDefaults 里有值的键，
/// 恢复时只写备份里有的键，不动其它设置。
/// 不进备份的：webdav.*（备份目的地与密码）、*Version（迁移标记）、
/// search.history（上面单独字段）、tts.*（上面单独存）。
struct LocalSettingsSnapshot: Codable {
    var strings: [String: String] = [:]
    var doubles: [String: Double] = [:]
    var ints: [String: Int] = [:]
    var bools: [String: Bool] = [:]
}

enum LocalBackupExtras {
    // MARK: - 设置键清单（按 UserDefaults 里的实际类型分桶）

    static let stringKeys = [
        "reader.theme", "app.theme", "app.appearance", "reader.textAlignment", "reader.turnMode",
        "reader.pageHUDAlign", "reader.percentHUDAlign", "reader.loadingStyle",
        "reader.fontName", "reader.convert", "reader.menu.progressMode",
        // 菜单落位：点击区域/面板高度/气泡样式/热评模板（自定 JSON 随备份走）。
        "reader.tap.leftAction", "reader.tap.centerAction", "reader.tap.rightAction",
        "reader.panel.heightMode",
        "reader.bubble.style", "reader.bubble.numberMode", "reader.bubble.heatMode",
        "reader.hotTemplate.preset", "reader.hotTemplate.customJSON",
        "reader.screen.orientation", "shelf.progressStyle",
        "search.scope", "search.group", "search.source", "search.selectedSources",
        "local.search.selectedSources", "rss.activeGroup",
    ]
    static let doubleKeys = [
        "reader.fontSize", "reader.lineHeight", "reader.paragraphSpacing",
        "reader.letterSpacing", "reader.firstLineIndent",
        "reader.leftPadding", "reader.rightPadding", "reader.topPadding", "reader.bottomPadding",
        "reader.titleScale", "reader.loadingSize", "reader.loadingSpeed",
        "reader.preloadThreshold", "reader.screen.brightness",
    ]
    static let intKeys = [
        "reader.preloadCount", "reader.commentsWaitAll", "shelf.viewMode", "shelf.activeGroup",
        "reader.bubble.heatThreshold",
        "search.concurrency", "local.search.concurrency",
    ]
    static let boolKeys = [
        "reader.showPageHUD", "reader.showPercentHUD", "reader.customBackground",
        "app.nightModeForReader",
        "reader.menu.toc", "reader.menu.settings", "reader.menu.appearance",
        "reader.menu.prevChapter", "reader.menu.nextChapter",
        "reader.screen.showBrightness", "reader.screen.keepAwake",
        "reader.screen.hideStatusBar", "reader.screen.hideHomeIndicator",
        "reader.screen.followSystemBrightness",
        // 菜单落位：上滑退出/左滑关评论/气泡跟随主题/目录正倒序。
        // reader.panel.lastDetent.* 是 per-sheet 临时状态，不进备份。
        "reader.gesture.swipeUpExit", "reader.panel.swipeLeftCloseComments",
        "reader.bubble.followTheme", "reader.toc.reversed",
        "search.precise", "local.search.precise",
    ]

    static func snapshotSettings() -> LocalSettingsSnapshot? {
        let defaults = UserDefaults.standard
        var snapshot = LocalSettingsSnapshot()
        for key in stringKeys {
            if let value = defaults.string(forKey: key) { snapshot.strings[key] = value }
        }
        for key in doubleKeys {
            if defaults.object(forKey: key) != nil { snapshot.doubles[key] = defaults.double(forKey: key) }
        }
        for key in intKeys {
            if defaults.object(forKey: key) != nil { snapshot.ints[key] = defaults.integer(forKey: key) }
        }
        for key in boolKeys {
            if defaults.object(forKey: key) != nil { snapshot.bools[key] = defaults.bool(forKey: key) }
        }
        guard !snapshot.strings.isEmpty || !snapshot.doubles.isEmpty
                || !snapshot.ints.isEmpty || !snapshot.bools.isEmpty else { return nil }
        return snapshot
    }

    static func restoreSettings(_ snapshot: LocalSettingsSnapshot) {
        let defaults = UserDefaults.standard
        for (key, value) in snapshot.strings { defaults.set(value, forKey: key) }
        for (key, value) in snapshot.doubles { defaults.set(value, forKey: key) }
        for (key, value) in snapshot.ints { defaults.set(value, forKey: key) }
        for (key, value) in snapshot.bools { defaults.set(value, forKey: key) }
    }

    // MARK: - 听书配置

    static func snapshotTTS() -> LocalTTSBackup? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "tts.engine") != nil
                || defaults.object(forKey: "tts.rate") != nil
                || defaults.object(forKey: "tts.voice") != nil
                || defaults.object(forKey: "tts.edgeVoice") != nil
                || defaults.object(forKey: "tts.dialogueVoice") != nil
                || defaults.object(forKey: "tts.multiRole") != nil
                || defaults.object(forKey: "tts.roles") != nil
                || TTSServiceStore.load(HttpTTSConfig.self, key: TTSServiceStore.httpKey) != nil
                || TTSServiceStore.load(CustomTTSConfig.self, key: TTSServiceStore.customKey) != nil
                || TTSServiceStore.load(MiMoTTSConfig.self, key: TTSServiceStore.mimoKey) != nil
        else { return nil }
        var backup = LocalTTSBackup()
        backup.engine = defaults.string(forKey: "tts.engine")
        if defaults.object(forKey: "tts.rate") != nil { backup.rate = defaults.double(forKey: "tts.rate") }
        backup.voice = defaults.string(forKey: "tts.voice")
        backup.edgeVoice = defaults.string(forKey: "tts.edgeVoice")
        backup.dialogueVoice = defaults.string(forKey: "tts.dialogueVoice")
        if defaults.object(forKey: "tts.dialogueDistinction") != nil { backup.dialogueDistinction = defaults.bool(forKey: "tts.dialogueDistinction") }
        if defaults.object(forKey: "tts.prefetchNext") != nil { backup.prefetchNext = defaults.bool(forKey: "tts.prefetchNext") }
        if defaults.object(forKey: "tts.skipSilence") != nil { backup.skipSilence = defaults.bool(forKey: "tts.skipSilence") }
        if defaults.object(forKey: "tts.followReading") != nil { backup.followReading = defaults.bool(forKey: "tts.followReading") }
        if defaults.object(forKey: "tts.continuousReading") != nil { backup.continuousReading = defaults.bool(forKey: "tts.continuousReading") }
        if defaults.object(forKey: "tts.stopAtChapterEnd") != nil { backup.stopAtChapterEnd = defaults.bool(forKey: "tts.stopAtChapterEnd") }
        if defaults.object(forKey: "tts.sleepMinutes") != nil { backup.sleepMinutes = defaults.integer(forKey: "tts.sleepMinutes") }
        if defaults.object(forKey: "tts.multiRole") != nil { backup.multiRole = defaults.bool(forKey: "tts.multiRole") }
        if let data = defaults.data(forKey: "tts.roles") {
            backup.roles = try? JSONDecoder().decode([TTSRole].self, from: data)
        }
        if defaults.object(forKey: "tts.roleScriptEnabled") != nil { backup.roleScriptEnabled = defaults.bool(forKey: "tts.roleScriptEnabled") }
        backup.roleScript = defaults.string(forKey: "tts.roleScript")
        if defaults.object(forKey: "tts.preSynthesizeCount") != nil { backup.preSynthesizeCount = defaults.integer(forKey: "tts.preSynthesizeCount") }
        if defaults.object(forKey: "tts.trimSilence") != nil { backup.trimSilence = defaults.bool(forKey: "tts.trimSilence") }
        backup.http = TTSServiceStore.load(HttpTTSConfig.self, key: TTSServiceStore.httpKey)
        if var custom = TTSServiceStore.load(CustomTTSConfig.self, key: TTSServiceStore.customKey) {
            // 带凭证的请求头不进备份（名字含 auth/key/token 的都去掉）。
            custom.headers = custom.headers.filter {
                let name = $0.name.lowercased()
                return !name.contains("auth") && !name.contains("key") && !name.contains("token")
            }
            backup.custom = custom
        }
        if var mimo = TTSServiceStore.load(MiMoTTSConfig.self, key: TTSServiceStore.mimoKey) {
            mimo.apiKey = ""
            backup.mimo = mimo
        }
        return backup
    }

    static func restoreTTS(_ backup: LocalTTSBackup) {
        let defaults = UserDefaults.standard
        if let value = backup.engine { defaults.set(value, forKey: "tts.engine") }
        if let value = backup.rate { defaults.set(value, forKey: "tts.rate") }
        if let value = backup.voice { defaults.set(value, forKey: "tts.voice") }
        if let value = backup.edgeVoice { defaults.set(value, forKey: "tts.edgeVoice") }
        if let value = backup.dialogueVoice { defaults.set(value, forKey: "tts.dialogueVoice") }
        if let value = backup.dialogueDistinction { defaults.set(value, forKey: "tts.dialogueDistinction") }
        if let value = backup.prefetchNext { defaults.set(value, forKey: "tts.prefetchNext") }
        if let value = backup.skipSilence { defaults.set(value, forKey: "tts.skipSilence") }
        if let value = backup.followReading { defaults.set(value, forKey: "tts.followReading") }
        if let value = backup.continuousReading { defaults.set(value, forKey: "tts.continuousReading") }
        if let value = backup.stopAtChapterEnd { defaults.set(value, forKey: "tts.stopAtChapterEnd") }
        if let value = backup.sleepMinutes { defaults.set(value, forKey: "tts.sleepMinutes") }
        if let value = backup.multiRole { defaults.set(value, forKey: "tts.multiRole") }
        if let value = backup.roles, !value.isEmpty, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: "tts.roles")
        }
        if let value = backup.roleScriptEnabled { defaults.set(value, forKey: "tts.roleScriptEnabled") }
        if let value = backup.roleScript { defaults.set(value, forKey: "tts.roleScript") }
        if let value = backup.preSynthesizeCount { defaults.set(min(5, max(1, value)), forKey: "tts.preSynthesizeCount") }
        if let value = backup.trimSilence { defaults.set(value, forKey: "tts.trimSilence") }
        if let http = backup.http, let data = try? JSONEncoder().encode(http) {
            defaults.set(data, forKey: TTSServiceStore.httpKey)
        }
        if let custom = backup.custom, let data = try? JSONEncoder().encode(custom) {
            defaults.set(data, forKey: TTSServiceStore.customKey)
        }
        if let mimo = backup.mimo, let data = try? JSONEncoder().encode(mimo) {
            // 备份里的 apiKey 恒为空：有现成密钥时保留，不用空串覆盖。
            if mimo.apiKey.isEmpty,
               let current = TTSServiceStore.load(MiMoTTSConfig.self, key: TTSServiceStore.mimoKey),
               !current.apiKey.isEmpty {
                var merged = mimo
                merged.apiKey = current.apiKey
                if let mergedData = try? JSONEncoder().encode(merged) {
                    defaults.set(mergedData, forKey: TTSServiceStore.mimoKey)
                    return
                }
            }
            defaults.set(data, forKey: TTSServiceStore.mimoKey)
        }
    }

    // MARK: - 搜索历史

    static func snapshotSearchHistory() -> [String]? {
        let history = SearchHistoryStore.history(from: UserDefaults.standard.string(forKey: "search.history") ?? "")
        return history.isEmpty ? nil : history
    }

    static func restoreSearchHistory(_ history: [String]) {
        UserDefaults.standard.set(history.joined(separator: "\n"), forKey: "search.history")
    }
}

enum LocalWebDAVClient {
    static func upload(_ data: Data, to urlString: String, username: String, password: String) async throws {
        let request = try makeRequest(urlString: urlString, method: "PUT", username: username, password: password)
        var mutable = request
        mutable.httpBody = data
        mutable.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await URLSession.shared.data(for: mutable)
        try validate(response)
    }

    static func download(from urlString: String, username: String, password: String) async throws -> Data {
        let request = try makeRequest(urlString: urlString, method: "GET", username: username, password: password)
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response)
        return data
    }

    private static func makeRequest(urlString: String, method: String, username: String, password: String) throws -> URLRequest {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw LocalLibraryError.message("WebDAV 地址不合法")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 90
        if !username.isEmpty {
            let credential = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LocalLibraryError.message("WebDAV 没有返回有效响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LocalLibraryError.message("WebDAV 返回 HTTP \(http.statusCode)")
        }
    }
}

struct LocalBackupView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var sources = LocalSourcesStore.shared
    @ObservedObject private var bookmarks = LocalBookmarksStore.shared
    @ObservedObject private var replaceRules = LocalReplaceRulesStore.shared
    @ObservedObject private var rss = LocalRssStore.shared
    @ObservedObject private var sourceShelf = LocalSourceShelf.shared
    @StateObject private var customThemes = CustomReaderThemeStore.shared

    @AppStorage("webdav.url") private var url = ""
    @AppStorage("webdav.username") private var username = ""
    @AppStorage("webdav.password") private var password = ""

    @State private var busy = false
    @State private var message: String?
    @State private var confirmingRestore = false

    var body: some View {
        Form {
            Section {
                TextField("WebDAV 文件地址", text: $url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("用户名", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码", text: $password)
            } header: {
                Text("WebDAV")
            } footer: {
                Text("填到具体文件，例如 https://你的 WebDAV 服务器/panghu/local-backup.json。目录需要提前存在。")
            }

            Section {
                Button {
                    Task { await backup() }
                } label: {
                    Label(busy ? "处理中…" : "备份到 WebDAV", systemImage: "arrow.up.doc")
                }
                .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty)

                Button {
                    confirmingRestore = true
                } label: {
                    Label("从 WebDAV 恢复", systemImage: "arrow.down.doc")
                }
                .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                Text("备份包含本地书（正文、进度、封面）、书源网络书书架、分组、书源文件、书源模块、书签、替换规则、RSS、我的主题、听书配置与朗读源、阅读设置与搜索历史；恢复会覆盖当前本地数据。")
            }
        }
        .navigationTitle("本地备份")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("从 WebDAV 恢复？", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("恢复并覆盖本地数据", role: .destructive) {
                Task { await restore() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("恢复后当前本地书、分组、书源、书签、主题、听书与阅读设置会被覆盖。")
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func backup() async {
        busy = true
        defer { busy = false }
        do {
            let payload = LocalBackupPayload(
                createdAt: Date().timeIntervalSince1970,
                books: library.books,
                groups: library.groups,
                covers: library.backupCovers(),
                sources: sources.backup(),
                bookmarks: bookmarks.bookmarks,
                replaceRules: replaceRules.rules,
                rssFeeds: rss.feedURLs,
                sourceBooks: sourceShelf.books,
                customThemes: customThemes.themes.isEmpty ? nil : customThemes.themes,
                tts: LocalBackupExtras.snapshotTTS(),
                settings: LocalBackupExtras.snapshotSettings(),
                searchHistory: LocalBackupExtras.snapshotSearchHistory(),
                themeOverlays: ReaderThemeOverlayStore.shared.overlays.isEmpty
                    ? nil : ReaderThemeOverlayStore.shared.overlays,
                sourceModules: SourceModuleStore.shared.modules.isEmpty
                    ? nil : SourceModuleStore.shared.modules,
                ttsSources: TTSSourceStore.shared.sources.isEmpty
                    ? nil : TTSSourceStore.shared.sources,
                ttsSelectedSourceID: TTSSourceStore.shared.selectedID,
                layoutDocuments: LayoutContainerStore.shared.exportData()
            )
            let data = try JSONEncoder().encode(payload)
            try await LocalWebDAVClient.upload(
                data,
                to: url,
                username: username,
                password: password
            )
            message = "已备份 \(library.books.count + sourceShelf.books.count) 本书、\(sources.files.count) 个书源文件，共 \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))"
        } catch {
            message = error.localizedDescription
        }
    }

    private func restore() async {
        busy = true
        defer { busy = false }
        do {
            let data = try await LocalWebDAVClient.download(
                from: url,
                username: username,
                password: password
            )
            let payload = try JSONDecoder().decode(LocalBackupPayload.self, from: data)
            library.restore(books: payload.books, groups: payload.groups, covers: payload.covers)
            sources.restore(payload.sources)
            bookmarks.replaceAll(payload.bookmarks)
            replaceRules.replaceAll(payload.replaceRules ?? [])
            rss.replaceFeedURLs(payload.rssFeeds ?? [])
            sourceShelf.restore(payload.sourceBooks ?? [])
            if let themes = payload.customThemes { customThemes.restore(themes: themes) }
            if let tts = payload.tts { LocalBackupExtras.restoreTTS(tts) }
            if let settings = payload.settings { LocalBackupExtras.restoreSettings(settings) }
            if let history = payload.searchHistory { LocalBackupExtras.restoreSearchHistory(history) }
            if let overlays = payload.themeOverlays {
                ReaderThemeOverlayStore.shared.restore(overlays: overlays)
            }
            if let modules = payload.sourceModules {
                SourceModuleStore.shared.replaceAll(modules)
            }
            if let ttsSources = payload.ttsSources {
                TTSSourceStore.shared.restore(
                    sources: ttsSources, selectedID: payload.ttsSelectedSourceID)
            }
            if let layout = payload.layoutDocuments {
                // 布局文档损坏不拖垮整份恢复：失败保留现有布局。
                _ = try? LayoutContainerStore.shared.restore(data: layout)
            }
            // 正用着的自定义主题若不在恢复后的表里，切回默认主题，别留一个指不到的 custom:<id>。
            // 放设置恢复之后：备份里的 reader.theme 若也指向缺失主题，这里一并兜底。
            if payload.customThemes != nil || payload.settings != nil {
                let themeRaw = UserDefaults.standard.string(forKey: "reader.theme") ?? ""
                if let id = CustomReaderThemeStore.id(from: themeRaw), customThemes.theme(id: id) == nil {
                    UserDefaults.standard.set(ReaderTheme.lilac.rawValue, forKey: "reader.theme")
                }
            }
            OfflineSourceStore.shared.reload()
            var restored = "已恢复 \(payload.books.count + (payload.sourceBooks?.count ?? 0)) 本书、\(payload.sources.count) 个书源文件"
            if let themes = payload.customThemes { restored += "、\(themes.count) 个自定义主题" }
            if payload.tts != nil || payload.settings != nil { restored += "、听书与阅读设置" }
            if let modules = payload.sourceModules { restored += "、\(modules.count) 个书源模块" }
            if let ttsSources = payload.ttsSources { restored += "、\(ttsSources.count) 个朗读源" }
            message = restored
        } catch {
            message = error.localizedDescription
        }
    }
}
