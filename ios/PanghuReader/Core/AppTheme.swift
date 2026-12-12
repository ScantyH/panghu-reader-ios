import SwiftUI

/// App 全局主题（1.9.110，第 15 条后半：阅读器主题编辑扩展到整个 App）。
/// - 同一套选中状态：`reader.theme`（19 套成品 rawValue 或 "custom:<id>"），
///   阅读器和 App 外观不再各管各；`app.appearance`（跟随系统/浅色/深色）
///   退役——深色与否由所选主题的 isDark 决定，App 根部 preferredColorScheme
///   跟主题走。
/// - 调色板复用 ReaderPalette.make：强调色、卡片底色、sheet 底色的派生口径
///   与阅读器完全一致（scrimOpacity 恒 0：自定义背景图与亮度遮罩只影响
///   阅读器，不进 App）；自定义主题的标题/热评卡/气泡/页脚四色是阅读器
///   专属，App 卡片用派生的 artFill，不直接拿用户自选的热评卡色当全
///   App 卡片底（自选色可能很艳）。
/// - 分发：PanghuReaderApp 根部注入 `.environment(\.appPalette, …)`；
///   各页读 `@Environment(\.appPalette)`，背景 base、卡片 cardFill；
///   强调色经根部 `.tint(accent)`（Color.accentColor 的调用方自动跟）。
struct AppPalette: Equatable {
    let base: Color
    let text: Color
    let secondaryText: Color
    let accent: Color
    let onAccent: Color
    let cardFill: Color
    let sheetFill: Color
    let glassTint: Color
    let isDark: Bool

    var signature: String {
        [
            base.quantizedSignature, text.quantizedSignature,
            accent.quantizedSignature, cardFill.quantizedSignature,
            sheetFill.quantizedSignature, isDark ? "dark" : "light",
        ].joined(separator: "|")
    }
}

enum AppTheme {
    /// 从 themeRaw 解析当前主题：自定义主题按 id 查表，被删/非法回落淡紫
    ///（与 ReaderView.theme 同口径；这里是低频计算，不记非法日志）。
    static func resolve(themeRaw: String, customThemes: [CustomReaderTheme]) -> AppPalette {
        if let id = CustomReaderThemeStore.id(from: themeRaw),
           let custom = customThemes.first(where: { $0.id == id }) {
            return make(base: custom.backgroundColor, text: custom.textColor,
                        isDark: custom.isDark, custom: custom)
        }
        let theme = ReaderTheme(rawValue: themeRaw) ?? .lilac
        return make(base: theme.background, text: theme.text, isDark: theme.isDark, custom: nil)
    }

    private static func make(base: Color, text: Color, isDark: Bool,
                             custom: CustomReaderTheme?) -> AppPalette {
        let reader = ReaderPalette.make(base: base, text: text, isDark: isDark,
                                        scrimOpacity: 0, custom: custom)
        return AppPalette(
            base: reader.base,
            text: reader.text,
            secondaryText: reader.secondaryText,
            accent: reader.accent,
            onAccent: reader.onAccent,
            cardFill: reader.artFill,
            sheetFill: reader.sheetFill,
            glassTint: reader.glassTint,
            isDark: reader.isDark
        )
    }

    /// 当前选中主题的显示名（主题管理入口与我的页共用）。
    static func displayName(themeRaw: String, customThemes: [CustomReaderTheme]) -> String {
        if let id = CustomReaderThemeStore.id(from: themeRaw),
           let custom = customThemes.first(where: { $0.id == id }) {
            return custom.name
        }
        return ReaderTheme(rawValue: themeRaw)?.name ?? ReaderTheme.lilac.name
    }
}

private struct AppPaletteKey: EnvironmentKey {
    static let defaultValue: AppPalette = AppTheme.resolve(
        themeRaw: ReaderTheme.lilac.rawValue, customThemes: [])
}

extension EnvironmentValues {
    var appPalette: AppPalette {
        get { self[AppPaletteKey.self] }
        set { self[AppPaletteKey.self] = newValue }
    }
}

extension View {
    /// App 全局主题的 List 底色：隐藏系统底、铺主题底色；
    /// 行底色调用方在 Section/行上另挂 .listRowBackground(palette.cardFill)。
    func appThemedList(palette: AppPalette) -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(palette.base.ignoresSafeArea())
    }
}
