import SwiftUI

// MARK: - 孤岛风格枚举（名字与孤岛还原出的类型一致）

/// 孤岛 `PageMode` 有 9 种；这里先落地滚动与翻页两种核心模式，其余 case 保留给后续扩展。
enum CayPageMode: String, CaseIterable, Codable {
    case scroll, paged

    var title: String { self == .scroll ? "滚动" : "翻页" }
}

/// 孤岛 `HotCommentStyle`（5 个 case，E1 精确）。
enum CayHotStyle: String, CaseIterable, Codable {
    case glass, card, line, custom, hidden

    var title: String {
        switch self {
        case .glass: return "玻璃"
        case .card: return "卡片"
        case .line: return "引用线"
        case .custom: return "自定义"
        case .hidden: return "隐藏"
        }
    }
}

/// 孤岛 `[chapterStyle=…]` / `[authorNoteStyle=…]`：glass / card / plain / hidden。
enum CayChapterStyle: String, CaseIterable, Codable {
    case glass, card, plain, hidden

    var title: String {
        switch self {
        case .glass: return "玻璃"
        case .card: return "卡片"
        case .plain: return "无卡片"
        case .hidden: return "隐藏"
        }
    }
}

/// 孤岛 `CommentPanelSize`（2 个 case，E1 精确）。
enum CayCommentPanelSize: String, CaseIterable, Codable {
    case half, full

    var title: String { self == .half ? "半屏" : "全屏" }
}

/// 孤岛 `CommentTarget`：段评 / 作者说 / 本章说 三种入口。
enum CayCommentTarget: Identifiable, Equatable {
    case paragraph(index: Int, quote: String)
    case chapter
    case authorNote

    var id: String {
        switch self {
        case .paragraph(let index, _): return "p-\(index)"
        case .chapter: return "chapter"
        case .authorNote: return "author"
        }
    }
}

// MARK: - 孤岛 ReaderStyle 的评论/阅读相关字段（名字逐字来自 E1 反射元数据）

struct CayStyle: Codable, Equatable {
    // 阅读排版
    var fontSize: Double = 18
    var lineSpacing: Double = 1.7
    var pageMode: CayPageMode = .scroll
    // 孤岛 ReaderStyle 的页眉 / 页脚字段
    var headerEnabled: Bool = true
    var footerEnabled: Bool = true
    var statusFontSize: Double = 11
    var horizontalInset: Double = 20
    var paragraphSpacing: Double = 14
    var letterSpacing: Double = 0
    var firstLineIndent: Bool = true

    // 以下是孤岛 ReaderStyle 中与阅读/评论有关的 29 个字段
    var hotStyle: CayHotStyle = .card
    var hotLines: Int = 3
    var commentFontSize: Double = 15
    var commentWeight: String = "regular"
    var replyFontSize: Double = 14
    var hotFontSize: Double = 14
    var hotShowsAvatar: Bool = true
    var commentShowsAvatar: Bool = true
    var commentShowsBadge: Bool = true
    var commentSwipeClose: Bool = true
    var paragraphPanelSize: CayCommentPanelSize = .half
    var hotPanelSize: CayCommentPanelSize = .half
    var chapterPanelSize: CayCommentPanelSize = .full
    var authorPanelSize: CayCommentPanelSize = .half
    var replyShowsAvatar: Bool = true
    var replyAvatarSize: Double = 24
    var inlineReplies: Int = 3
    var chapterStyle: CayChapterStyle = .card
    var chapterPreviewCount: Int = 3
    var chapterPreviewLines: Int = 3
    var chapterShowsLikes: Bool = true
    var chapterShowsAvatar: Bool = true
    var authorNoteStyle: CayChapterStyle = .card

    // 孤岛 ReadingTheme 的配色字段（十六进制字符串）
    var isDark: Bool = false
    var background: String = "#FFFFFF"
    var text: String = "#1C1C1E"
    var secondary: String = "#8E8E93"
    var card: String = "#F5F5F7"
    var bubble: String = "#8E8E93"
    var accent: String = "#0A84FF"

    static let `default` = CayStyle()
}

/// 孤岛主题色解析（ReadingTheme 的 background/text/secondary/card 都是颜色串）。
struct CayTheme {
    let style: CayStyle

    var background: Color { Color(cayHex: style.background) ?? .white }
    var text: Color { Color(cayHex: style.text) ?? .primary }
    var secondary: Color { Color(cayHex: style.secondary) ?? .secondary }
    var card: Color { Color(cayHex: style.card) ?? Color(.secondarySystemBackground) }
    var bubble: Color { Color(cayHex: style.bubble) ?? .secondary }
    var accent: Color { Color(cayHex: style.accent) ?? .accentColor }
    var isDark: Bool { style.isDark }
}

extension Color {
    /// 项目已有 `Color.init(hex:)`（Core/CustomReaderThemeStore.swift），这里用独立名字避免重复声明。
    init?(cayHex: String) {
        var text = cayHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        if text.count == 3 { text = text.map { "\($0)\($0)" }.joined() }
        guard text.count == 6 || text.count == 8,
              let value = UInt64(text, radix: 16) else { return nil }
        let red, green, blue, alpha: Double
        if text.count == 8 {
            red = Double((value >> 24) & 0xFF) / 255
            green = Double((value >> 16) & 0xFF) / 255
            blue = Double((value >> 8) & 0xFF) / 255
            alpha = Double(value & 0xFF) / 255
        } else {
            red = Double((value >> 16) & 0xFF) / 255
            green = Double((value >> 8) & 0xFF) / 255
            blue = Double(value & 0xFF) / 255
            alpha = 1
        }
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

/// 样式持久化（UserDefaults），改动即时通知界面。
@MainActor
final class CayStyleStore: ObservableObject {
    static let shared = CayStyleStore()
    @Published var style: CayStyle {
        didSet { persist() }
    }

    private let key = "cay.reader.style"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(CayStyle.self, from: data) {
            style = decoded
        } else {
            style = CayStyle.default
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(style) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

extension CayCommentWeightCompat {
    static func swiftUIFont(_ weight: String) -> Font.Weight {
        switch weight {
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        default: return .regular
        }
    }
}

enum CayCommentWeightCompat {}
