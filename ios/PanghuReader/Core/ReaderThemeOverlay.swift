
import Foundation
import SwiftUI

/// 四期主题叠加：CSS 叠加层 + 应用/阅读主题绑定 + 日夜单独样式 +
/// 主题包打包。底座不动：ReaderTheme 19 成品、精选背景原图、自定义
/// 六色 themes.json 格式与 rawValue 全保留，旧用户零迁移；叠加层按
/// themeRaw 挂在旁路 JSON 里，空叠加 = 现有行为。
struct ReaderThemeOverlay: Codable, Equatable {
    /// 日间四区 CSS（region rawValue → CSS 文本）。
    var dayCSS: [String: String] = [:]
    /// 独立夜间四区 CSS（separateNight 开且夜间生效时用）。
    var nightCSS: [String: String] = [:]
    var separateNight: Bool = false
    /// 应用-阅读主题绑定：开时切换任一同步另一（app.theme ↔ reader.theme）。
    var bound: Bool = false

    var isEmpty: Bool {
        dayCSS.values.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && nightCSS.values.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && !separateNight && !bound
    }

    func css(region: ReaderCSSRegion, dark: Bool) -> String {
        if dark && separateNight, let night = nightCSS[region.rawValue],
           !night.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return night
        }
        return dayCSS[region.rawValue] ?? ""
    }
}

@MainActor
final class ReaderThemeOverlayStore: ObservableObject {
    static let shared = ReaderThemeOverlayStore()

    @Published private(set) var overlays: [String: ReaderThemeOverlay] = [:]
    /// 五期远程样式到数版本号：http()/图片到数时 bump，
    /// 观察本 store 的阅读器/书架/详情重算样式并重排/重绘。
    @Published private(set) var remoteRevision = 0
    /// 自定义测试文本（三处共用、本机保存、不随包导出，CSS_GUIDE 明示）。
    @Published var testTitle: String = "第1章、测试标题"
    @Published var testBody: String = "这是一段测试正文，用来预览 CSS 效果。\n“对话文字”会被 ::match 高亮，书名《测试之书》也可以。\n热门段落的段评气泡会按 count 条件换样式。"

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PanghuReader/CustomThemes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("overlays.json")
    }

    private struct Persisted: Codable {
        var overlays: [String: ReaderThemeOverlay]
        var testTitle: String?
        var testBody: String?
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: .readerCSSRemoteDidUpdate, object: nil,
            queue: .main) { [weak self] _ in
            Task { @MainActor in self?.remoteRevision += 1 }
        }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Persisted.self, from: data) {
            overlays = decoded.overlays
            if let t = decoded.testTitle { testTitle = t }
            if let b = decoded.testBody { testBody = b }
        }
    }

    func overlay(for themeRaw: String) -> ReaderThemeOverlay {
        overlays[themeRaw] ?? ReaderThemeOverlay()
    }

    func update(_ overlay: ReaderThemeOverlay, for themeRaw: String) {
        if overlay.isEmpty {
            overlays.removeValue(forKey: themeRaw)
        } else {
            overlays[themeRaw] = overlay
        }
        save()
    }

    func setCSS(_ css: String, region: ReaderCSSRegion, night: Bool, for themeRaw: String) {
        var overlay = self.overlay(for: themeRaw)
        if night {
            overlay.nightCSS[region.rawValue] = css
        } else {
            overlay.dayCSS[region.rawValue] = css
        }
        update(overlay, for: themeRaw)
    }

    func saveTestText() { save() }

    /// 备份恢复：整表替换（调用方已验解码）。
    func restore(overlays newOverlays: [String: ReaderThemeOverlay]) {
        overlays = newOverlays
        save()
    }

    func deleteOverlay(for themeRaw: String) {
        overlays.removeValue(forKey: themeRaw)
        save()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let persisted = Persisted(overlays: overlays, testTitle: testTitle, testBody: testBody)
        guard let data = try? encoder.encode(persisted) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 当前主题全部区域 CSS 解析打包（阅读器一帧共用）。
    /// 解析失败的区域回退空表（底座主题），错误由编辑器提示。
    /// 几何指纹只含阅读四区；颜色指纹含阅读四区 + 评论区，
    /// 非阅读区域（书架/详情等）不失效阅读排版。
    func resolved(themeRaw: String, dark: Bool) -> ReaderCSSResolved {
        let overlay = self.overlay(for: themeRaw)
        func sheet(_ region: ReaderCSSRegion) -> ReaderCSSSheet {
            ReaderCSSSheet.parse(overlay.css(region: region, dark: dark),
                                 region: region)
        }
        let content = sheet(.content)
        let title = sheet(.title)
        let hot = sheet(.hot)
        let chapter = sheet(.chapter)
        let comment = sheet(.comment)
        let reading = [content, title, hot, chapter]
        return ReaderCSSResolved(
            content: content, title: title, hot: hot, chapter: chapter,
            shelf: sheet(.shelf), detail: sheet(.detail),
            explore: sheet(.explore), menu: sheet(.menu),
            header: sheet(.header), footer: sheet(.footer),
            comment: comment,
            replies: sheet(.replies), player: sheet(.player),
            audio: sheet(.audio), tts: sheet(.tts),
            author: sheet(.author),
            geometryFingerprint: reading.map(\.geometryFingerprint)
                .joined(separator: "|"),
            colorFingerprint: (reading + [comment]).map(\.colorFingerprint)
                .joined(separator: "|"))
    }

    /// 绑定同步：切换应用或阅读主题时，若当前叠加层开了绑定，
    /// 另一边跟随。调用方在改 themeRaw 后调这里。
    func syncBinding(changedTo themeRaw: String, isAppSide: Bool) {
        let overlay = self.overlay(for: themeRaw)
        guard overlay.bound else { return }
        let otherKey = isAppSide ? "reader.theme" : "app.theme"
        if UserDefaults.standard.string(forKey: otherKey) != themeRaw {
            UserDefaults.standard.set(themeRaw, forKey: otherKey)
        }
    }
}

// MARK: - 主题包打包 / 导入导出

/// 胖虎主题包 v2：自定义主题六色（或成品 rawValue）+ CSS 叠加层 +
/// 引用素材（url(asset:)）+ 引用字体 + 自定义背景原图，全部原字节
/// base64 进包，质量优先不压缩。旧 .panghu-theme.json 六色包继续
/// 可导入（CustomReaderThemeStore.importData 不动）。
/// 与孤岛 .cay 互通口径：导入时识别 readerStyle.typography.contentCSS
/// 等文档明示路径（子集映射，未覆盖字段忽略并提示）；导出为胖虎
/// 格式，不冒充 .cay 完整 schema（文档未给完整 schema）。
struct ReaderThemePackFile: Codable {
    static let format = "panghu-theme-pack"
    static let version = 2
    var format: String
    var version: Int
    var name: String
    /// 成品主题 rawValue 或 custom:<id>（导入自定义时换新 id）。
    var themeRaw: String
    var customTheme: CustomReaderTheme?
    var overlay: ReaderThemeOverlay
    var assets: [PackAsset] = []
    var fonts: [PackAsset] = []
    var background: PackAsset?

    struct PackAsset: Codable {
        var name: String
        var dataBase64: String
    }
}

enum ReaderThemePack {
    enum PackError: LocalizedError {
        case wrongFormat
        case unreadable
        var errorDescription: String? {
            switch self {
            case .wrongFormat: return "不是胖虎主题包，也不是可识别的孤岛 .cay 主题"
            case .unreadable: return "文件读不出来"
            }
        }
    }

    /// 导出当前主题为主题包文件（临时目录，给 ShareLink 用）。
    @MainActor
    static func exportFile(themeRaw: String, name: String) -> URL? {
        let overlay = ReaderThemeOverlayStore.shared.overlay(for: themeRaw)
        var custom: CustomReaderTheme?
        if let id = CustomReaderThemeStore.id(from: themeRaw) {
            custom = CustomReaderThemeStore.shared.theme(id: id)
        }
        // 收集 CSS 引用的素材 url(asset:名称)。
        var assetNames = Set<String>()
        for css in Array(overlay.dayCSS.values) + Array(overlay.nightCSS.values) {
            assetNames.formUnion(assetReferences(in: css))
        }
        let assets: [ReaderThemePackFile.PackAsset] = assetNames.sorted().compactMap { assetName in
            let url = MCPAssetStore.fileURL(for: assetName)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return .init(name: assetName, dataBase64: data.base64EncodedString())
        }
        // 引用字体：CSS font-family 里出现的导入字体文件整包带走。
        var fonts: [ReaderThemePackFile.PackAsset] = []
        let allCSS = (Array(overlay.dayCSS.values) + Array(overlay.nightCSS.values))
            .joined(separator: "\n")
        for info in CustomFontStore.customFonts()
        where allCSS.contains(info.name) || allCSS.contains(info.display) {
            for file in fontFiles(for: info) {
                if let data = try? Data(contentsOf: file) {
                    fonts.append(.init(name: file.lastPathComponent,
                                       dataBase64: data.base64EncodedString()))
                }
            }
        }
        // 自定义背景原图（原字节，不压缩）。
        var background: ReaderThemePackFile.PackAsset?
        if UserDefaults.standard.bool(forKey: "reader.customBackground") {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = base.appendingPathComponent("ReaderBackground", isDirectory: true)
            for fileName in ["background.png", "background.jpg", "background.heic"] {
                let url = dir.appendingPathComponent(fileName)
                if let data = try? Data(contentsOf: url) {
                    background = .init(name: fileName, dataBase64: data.base64EncodedString())
                    break
                }
            }
        }
        let pack = ReaderThemePackFile(
            format: ReaderThemePackFile.format,
            version: ReaderThemePackFile.version,
            name: name, themeRaw: themeRaw, customTheme: custom,
            overlay: overlay, assets: assets, fonts: fonts, background: background)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(pack) else { return nil }
        let safeName = name
            .components(separatedBy: CharacterSet(charactersIn: "/\\?%*|\"<>:"))
            .joined(separator: "_")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeName).panghu-theme-pack.json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private static func fontFiles(for info: CustomFontStore.FontInfo) -> [URL] {
        let dir = CustomFontStore.directory
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter {
            ["ttf", "otf", "ttc"].contains($0.pathExtension.lowercased())
                && $0.deletingPathExtension().lastPathComponent
                    .localizedCaseInsensitiveContains(info.name)
        }
    }

    static func assetReferences(in css: String) -> Set<String> {
        var names = Set<String>()
        var search = css[...]
        while let range = search.range(of: "url(asset:") {
            let rest = search[range.upperBound...]
            if let close = rest.firstIndex(of: ")") {
                let name = String(rest[..<close])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if !name.isEmpty { names.insert(name) }
                search = rest[close...]
            } else {
                break
            }
        }
        return names
    }

    /// 导入主题包：胖虎 v2 全量；孤岛 .cay 按文档明示路径子集映射。
    /// 返回导入后的 themeRaw 与提示（未覆盖字段说明）。
    @MainActor
    static func importData(_ data: Data) -> Result<(themeRaw: String, note: String), Error> {
        if let pack = try? JSONDecoder().decode(ReaderThemePackFile.self, from: data),
           pack.format == ReaderThemePackFile.format {
            return importPack(pack)
        }
        return importCay(data)
    }

    @MainActor
    private static func importPack(_ pack: ReaderThemePackFile)
        -> Result<(themeRaw: String, note: String), Error> {
        var themeRaw = pack.themeRaw
        var note = ""
        if var custom = pack.customTheme {
            // 自定义主题换新 id、名字冲突加后缀（与六色包导入同口径）。
            custom.id = UUID().uuidString
            let store = CustomReaderThemeStore.shared
            var name = custom.name
            var suffix = 2
            while store.themes.contains(where: { $0.name == name }) {
                name = "\(custom.name) \(suffix)"; suffix += 1
            }
            custom.name = name
            store.restore(themes: store.themes + [custom])
            themeRaw = CustomReaderThemeStore.themeRaw(for: custom.id)
        } else if ReaderTheme(rawValue: themeRaw) == nil {
            themeRaw = ReaderTheme.lilac.rawValue
            note = "包内成品主题不存在，已回落淡紫底座。"
        }
        // 素材：同名同内容跳过、同名异内容以包为准（CSS_GUIDE 明示）。
        for asset in pack.assets {
            guard let bytes = Data(base64Encoded: asset.dataBase64) else { continue }
            let url = MCPAssetStore.fileURL(for: asset.name)
            if let existing = try? Data(contentsOf: url), existing == bytes { continue }
            try? bytes.write(to: url, options: .atomic)
        }
        // 字体：落盘后注册。
        for font in pack.fonts {
            guard let bytes = Data(base64Encoded: font.dataBase64) else { continue }
            let url = CustomFontStore.directory.appendingPathComponent(font.name)
            try? bytes.write(to: url, options: .atomic)
        }
        if !pack.fonts.isEmpty { CustomFontStore.registerAll() }
        // 背景原图：经 ReaderBackgroundStore 保存（原格式原字节）。
        if let background = pack.background,
           let bytes = Data(base64Encoded: background.dataBase64) {
            if ReaderBackgroundStore.shared.save(bytes) {
                UserDefaults.standard.set(true, forKey: "reader.customBackground")
            }
        }
        ReaderThemeOverlayStore.shared.update(pack.overlay, for: themeRaw)
        return .success((themeRaw, note))
    }

    /// 孤岛 .cay 子集导入：只认文档明示路径
    /// readerStyle.typography.contentCSS（正文）及同级 titleCSS/hotCSS/
    /// chapterCSS 猜测键与 nightReaderStyle 对应路径；其余字段（布局、
    /// Dock、加载动画等）本期不映射，提示说明，不冒充完整互通。
    @MainActor
    private static func importCay(_ data: Data)
        -> Result<(themeRaw: String, note: String), Error> {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            return .failure(PackError.wrongFormat)
        }
        func cssMap(_ styleKey: String) -> [String: String] {
            guard let style = root[styleKey] as? [String: Any],
                  let typography = style["typography"] as? [String: Any]
            else { return [:] }
            var map: [String: String] = [:]
            let keys: [(String, ReaderCSSRegion)] = [
                ("contentCSS", .content), ("titleCSS", .title),
                ("hotCSS", .hot), ("chapterCSS", .chapter),
                ("chapterCommentsCSS", .chapter),
            ]
            for (key, region) in keys {
                if let css = typography[key] as? String, !css.isEmpty {
                    map[region.rawValue] = css
                }
            }
            return map
        }
        let day = cssMap("readerStyle")
        let night = cssMap("nightReaderStyle")
        guard !day.isEmpty || !night.isEmpty else {
            return .failure(PackError.wrongFormat)
        }
        // 落到一份新的自定义主题上（复制淡紫底座），不覆盖现有主题。
        let created = CustomReaderThemeStore.shared.duplicate(.lilac)
        var renamed = created
        renamed.name = (root["name"] as? String) ?? "孤岛导入主题"
        CustomReaderThemeStore.shared.update(renamed)
        let themeRaw = CustomReaderThemeStore.themeRaw(for: created.id)
        var overlay = ReaderThemeOverlay()
        overlay.dayCSS = day
        overlay.nightCSS = night
        overlay.separateNight = !night.isEmpty
        ReaderThemeOverlayStore.shared.update(overlay, for: themeRaw)
        return .success((themeRaw,
                         "已按文档明示路径导入阅读区 CSS 子集；布局/Dock/素材等未映射字段已忽略。"))
    }
}
