import SwiftUI

/// 菜单落位：「我的」页设置拼音搜索。设置项注册表（标题/关键词/目标页），
/// 拼音索引用 CFStringTransform 转写生成（全拼 + 首字母），支持中文、
/// 全拼、首字母三种查法；新增设置项须同步登记到 registry，否则搜不到。
/// 目标页按本地/后端模式分流，与「我的」列表同一口径，不伪造入口。
struct SettingsSearchItem: Identifiable {
    let id: String
    let title: String
    /// 额外关键词（同义词/子设置名），也参与拼音匹配。
    let keywords: [String]
    let icon: String
    /// 仅后端模式出现（本地模式搜不到，避免点进不存在的页）。
    var serverOnly: Bool = false
    let destination: Destination

    enum Destination {
        case account, appTheme, readerAppearance, readerSettings
        case sources, bookmarks, audiobooks, downloads, replaceRules, rss
        case bookGroups, warehouse, storage, chapterCache, serverCache
        case backup, about, diagnostics
    }

    /// 可搜索文本：标题 + 关键词。
    var searchTexts: [String] { [title] + keywords }
}

enum SettingsSearchRegistry {
    static let items: [SettingsSearchItem] = [
        .init(id: "account", title: "账号", keywords: ["用户", "登录", "头像"], icon: "person.crop.circle", destination: .account),
        .init(id: "appTheme", title: "外观主题", keywords: ["主题", "夜间模式", "深色", "app外观"], icon: "paintpalette", destination: .appTheme),
        .init(id: "readerAppearance", title: "阅读外观", keywords: ["字号", "行距", "字体", "背景", "翻页动画", "段评气泡", "气泡样式", "热评卡", "热评模板", "边距", "标题", "简繁", "加载动画"], icon: "textformat", destination: .readerAppearance),
        .init(id: "readerSettings", title: "阅读设置", keywords: ["点击区域", "上滑退出", "面板高度", "左滑关评论", "底部菜单", "预加载", "屏幕方向", "亮度", "常亮", "评论齐了再显示"], icon: "hand.tap", destination: .readerSettings),
        .init(id: "sources", title: "书源管理", keywords: ["书源", "源"], icon: "link", destination: .sources),
        .init(id: "bookmarks", title: "书签管理", keywords: ["书签"], icon: "bookmark", destination: .bookmarks),
        .init(id: "audiobooks", title: "有声书", keywords: ["听书", "音频"], icon: "headphones", destination: .audiobooks),
        .init(id: "downloads", title: "下载管理", keywords: ["下载", "任务"], icon: "arrow.down.circle", destination: .downloads),
        .init(id: "replaceRules", title: "替换规则", keywords: ["替换", "净化"], icon: "wand.and.stars", destination: .replaceRules),
        .init(id: "rss", title: "RSS 订阅", keywords: ["订阅", "rss"], icon: "dot.radiowaves.left.and.right", destination: .rss),
        .init(id: "bookGroups", title: "书籍与分组", keywords: ["分组", "书籍"], icon: "folder.badge.plus", destination: .bookGroups),
        .init(id: "warehouse", title: "书仓管理", keywords: ["书仓", "本地书"], icon: "books.vertical", destination: .warehouse),
        .init(id: "storage", title: "存储用量", keywords: ["存储", "空间", "占用"], icon: "chart.pie", destination: .storage),
        .init(id: "chapterCache", title: "章节缓存", keywords: ["缓存", "离线"], icon: "internaldrive", destination: .chapterCache),
        .init(id: "serverCache", title: "服务端缓存", keywords: ["服务端", "服务器缓存"], icon: "externaldrive.badge.icloud", serverOnly: true, destination: .serverCache),
        .init(id: "backup", title: "备份与恢复", keywords: ["备份", "恢复", "导入", "导出"], icon: "externaldrive", destination: .backup),
        .init(id: "about", title: "关于与版本信息", keywords: ["关于", "版本"], icon: "info.circle", destination: .about),
        .init(id: "diagnostics", title: "诊断日志", keywords: ["诊断", "日志"], icon: "list.bullet.rectangle", destination: .diagnostics),
    ]

    /// 拼音转写：中文 → 无调拼音（空格分隔音节）；非中文原样保留。
    /// CFStringTransform 失败时回落原文，搜索仍可按中文命中。
    static func pinyin(of text: String) -> String {
        let mutable = NSMutableString(string: text) as CFMutableString
        let latin = CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        guard latin else { return text.lowercased() }
        let stripped = NSMutableString(string: mutable as String) as CFMutableString
        _ = CFStringTransform(stripped, nil, kCFStringTransformStripDiacritics, false)
        return (stripped as String).lowercased()
    }

    /// 全拼连写（去空格）与首字母串，两种拼音查法都支持。
    static func pinyinKeys(of text: String) -> [String] {
        let syllables = pinyin(of: text)
            .split(whereSeparator: { $0 == " " || $0 == "'" })
            .map(String.init)
        guard !syllables.isEmpty else { return [] }
        let full = syllables.joined()
        let initials = syllables.compactMap(\.first).map(String.init).joined()
        return [full, initials]
    }

    /// 匹配：中文 contains / 全拼 contains / 首字母 contains，
    /// 查询里的空格与大小写不敏感。空查询返回全部（调用方决定展示）。
    static func search(_ query: String, localMode: Bool) -> [SettingsSearchItem] {
        let available = items.filter { !localMode || !$0.serverOnly }
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return available }
        let compactKey = key.replacingOccurrences(of: " ", with: "")
        return available.filter { item in
            item.searchTexts.contains { text in
                if text.lowercased().contains(key) { return true }
                return pinyinKeys(of: text).contains { $0.contains(compactKey) }
            }
        }
    }
}

/// 搜索结果行 → 目标页（与「我的」列表同一分流口径）。
struct SettingsSearchDestinationView: View {
    let item: SettingsSearchItem
    let localMode: Bool

    var body: some View {
        switch item.destination {
        case .account: AccountView()
        case .appTheme: AppThemePickerView()
        case .readerAppearance: ReaderAppearancePage()
        case .readerSettings: ReaderSettingsPage()
        case .sources:
            if localMode { LocalSourceManagerView() } else { SourcesView() }
        case .bookmarks:
            if localMode { LocalAllBookmarksView() } else { BookmarksView() }
        case .audiobooks: AudiobookListView()
        case .downloads: DownloadCenterView()
        case .replaceRules:
            if localMode { LocalReplaceRulesView() } else { ReplaceRulesView() }
        case .rss:
            if localMode { LocalRssView() } else { RssView() }
        case .bookGroups: BookGroupsView()
        case .warehouse:
            if localMode { LocalBooksView() } else { WarehouseView() }
        case .storage: StorageUsageView()
        case .chapterCache: CacheView()
        case .serverCache: ServerCacheView()
        case .backup:
            if localMode { LocalBackupView() } else { BackupView() }
        case .about: AboutView()
        case .diagnostics: DiagnosticsView()
        }
    }
}
