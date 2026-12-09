import Foundation
import SwiftUI

/// 自定义阅读主题（1.9.100，第 15 条第一刀：只做阅读器主题编辑）。
/// 胖虎自己的 JSON 格式，不照抄模板的 .cay 格式；App 全局主题（书架、
/// 我的页）不在这一刀，留给后面版本。
/// - 19 套成品主题（ReaderTheme）一个不动：自定义主题只从成品复制出来，
///   存在单独的“我的主题”区，不进成品列表。
/// - 六个可改元素：正文 / 标题 / 背景 / 热评卡 / 段评气泡 / 页脚·进度，
///   字号/行距/字体复用现有设置，不重复做。
/// - 存 Application Support/PanghuReader/CustomThemes/themes.json（文件，
///   不是 UserDefaults：主题是结构化列表，导入导出直接读写同一份 JSON；
///   口径与 CustomFontStore（PanghuReader/Fonts）一致）。
/// - 颜色只存 #RRGGBB 十六进制串：JSON 里可读、可手改，导入时可校验。
struct CustomReaderTheme: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    /// 复制来源的成品主题 rawValue（只用于删主题后回落、导出来源标注，
    /// 不参与渲染：渲染的六个颜色全是下面这六个值）。
    var sourceTheme: String
    var background: String
    var text: String
    var title: String
    var hotCard: String
    var bubble: String
    var footer: String
    /// 是否深色：决定 palette 的 preferredColorScheme、玻璃不透明度、
    /// accent 明暗档；复制时取来源主题的 isDark，用户在编辑器里可改。
    var isDark: Bool

    var backgroundColor: Color { Color(hex: background) ?? .white }
    var textColor: Color { Color(hex: text) ?? .black }
    var titleColor: Color { Color(hex: title) ?? textColor }
    var hotCardColor: Color { Color(hex: hotCard) ?? backgroundColor }
    var bubbleColor: Color { Color(hex: bubble) ?? backgroundColor }
    var footerColor: Color { Color(hex: footer) ?? textColor }

    /// 从成品主题复制：初始值就是原成品主题的全部值（标题今天就是正文色、
    /// 气泡与热评卡今天都是 artCardFill，见下）。
    static func from(_ theme: ReaderTheme, name: String) -> CustomReaderTheme {
        CustomReaderTheme(
            id: UUID().uuidString,
            name: name,
            sourceTheme: theme.rawValue,
            background: theme.hex,
            text: theme.text.hexString,
            title: theme.text.hexString,
            hotCard: theme.artCardFill.hexString,
            bubble: theme.artCardFill.hexString,
            footer: theme.text.hexString,
            isDark: theme.isDark
        )
    }
}

/// 导出文件信封：format + version 先行，导入时先验这两个字段，
/// 格式不对直接拒掉，不静默吞掉一半字段。
struct CustomReaderThemeFile: Codable {
    static let format = "panghu-theme"
    static let version = 1
    var format: String
    var version: Int
    var theme: CustomReaderTheme

    init(theme: CustomReaderTheme) {
        self.format = Self.format
        self.version = Self.version
        self.theme = theme
    }
}

extension Color {
    /// "#RRGGBB" / "RRGGBB" → Color；非法返回 nil，调用方回落默认值。
    init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}

/// “我的主题”列表：单例 + @Published，ReaderView 与外观面板都观察它，
/// 改颜色立刻进 palette（themeRaw 不变，palette.signature 变了就重排）。
@MainActor
final class CustomReaderThemeStore: ObservableObject {
    static let shared = CustomReaderThemeStore()

    /// reader.theme 里自定义主题的写法："custom:<id>"，
    /// 与 19 套成品的 rawValue（paper/lilac/…）不重叠。
    nonisolated static let themeRawPrefix = "custom:"

    static func themeRaw(for id: String) -> String { themeRawPrefix + id }

    nonisolated static func id(from themeRaw: String) -> String? {
        guard themeRaw.hasPrefix(themeRawPrefix) else { return nil }
        let id = String(themeRaw.dropFirst(themeRawPrefix.count))
        return id.isEmpty ? nil : id
    }

    @Published private(set) var themes: [CustomReaderTheme] = []

    enum ImportError: LocalizedError {
        case unreadable
        case wrongFormat
        case invalidTheme

        var errorDescription: String? {
            switch self {
            case .unreadable: return "文件读不出来"
            case .wrongFormat: return "不是胖虎主题文件（需要 panghu-theme 格式）"
            case .invalidTheme: return "主题内容不完整，颜色或名字缺失"
            }
        }
    }

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PanghuReader/CustomThemes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("themes.json")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([CustomReaderTheme].self, from: data) {
            themes = decoded
        }
    }

    func theme(id: String) -> CustomReaderTheme? {
        themes.first { $0.id == id }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(themes) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 复制成品主题成“我的主题”：名字冲突自动加“ 2 / 3 …”，
    /// 返回新建的主题（调用方一般随即打开编辑器）。
    @discardableResult
    func duplicate(_ source: ReaderTheme) -> CustomReaderTheme {
        let baseName = source.name
        var name = baseName
        var suffix = 2
        while themes.contains(where: { $0.name == name }) {
            name = "\(baseName) \(suffix)"
            suffix += 1
        }
        let created = CustomReaderTheme.from(source, name: name)
        themes.append(created)
        save()
        return created
    }

    func update(_ theme: CustomReaderTheme) {
        guard let index = themes.firstIndex(where: { $0.id == theme.id }) else { return }
        themes[index] = theme
        save()
    }

    func rename(id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var theme = theme(id: id) else { return }
        theme.name = trimmed
        update(theme)
    }

    /// 删除：只删列表里的主题；正用着它时调用方把 themeRaw 切回来源主题。
    func delete(id: String) {
        themes.removeAll { $0.id == id }
        save()
    }

    /// 1.9.115：本地备份恢复——整表替换（调用方已验过解码），写盘后刷新列表。
    /// 正在用的自定义主题若不在新表里，调用方负责把 reader.theme 切回来源主题。
    func restore(themes newThemes: [CustomReaderTheme]) {
        themes = newThemes
        save()
    }

    /// 导出：写一份胖虎 JSON 到临时目录，返回文件 URL（给 ShareLink 用）。
    func exportFile(for theme: CustomReaderTheme) -> URL? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(CustomReaderThemeFile(theme: theme)) else { return nil }
        let safeName = theme.name
            .components(separatedBy: CharacterSet(charactersIn: "/\\?%*|\"<>:"))
            .joined(separator: "_")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeName).panghu-theme.json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// 导入：验格式 → 验名字与六个颜色齐全 → 换新 id、名字冲突加后缀 → 进列表。
    @discardableResult
    func importData(_ data: Data) -> Result<CustomReaderTheme, Error> {
        guard let file = try? JSONDecoder().decode(CustomReaderThemeFile.self, from: data),
              file.format == CustomReaderThemeFile.format,
              file.version == CustomReaderThemeFile.version
        else {
            return .failure(ImportError.wrongFormat)
        }
        var theme = file.theme
        guard !theme.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Color(hex: theme.background) != nil,
              Color(hex: theme.text) != nil,
              Color(hex: theme.title) != nil,
              Color(hex: theme.hotCard) != nil,
              Color(hex: theme.bubble) != nil,
              Color(hex: theme.footer) != nil
        else {
            return .failure(ImportError.invalidTheme)
        }
        theme.id = UUID().uuidString
        var name = theme.name
        var suffix = 2
        while themes.contains(where: { $0.name == name }) {
            name = "\(theme.name) \(suffix)"
            suffix += 1
        }
        theme.name = name
        themes.append(theme)
        save()
        return .success(theme)
    }
}
