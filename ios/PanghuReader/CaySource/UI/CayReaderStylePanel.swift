import SwiftUI
import UIKit

/// 孤岛 `ReadingTheme` 预设配色（纸白 / 淡紫 / 米黄 / 护眼 / 夜间 / 黑）。
struct CayThemePreset: Identifiable, Equatable {
    let id: String
    let name: String
    let isDark: Bool
    let background: String
    let text: String
    let secondary: String
    let card: String
    let bubble: String
    let accent: String

    static let all: [CayThemePreset] = [
        CayThemePreset(id: "paper", name: "纸白", isDark: false,
                       background: "#FAF8F3", text: "#2B2B2B", secondary: "#8A8A8E",
                       card: "#F0EDE6", bubble: "#9A9A9E", accent: "#C2573F"),
        CayThemePreset(id: "lilac", name: "淡紫", isDark: false,
                       background: "#F3EDF7", text: "#1C1C1E", secondary: "#8E8E93",
                       card: "#FFFFFF", bubble: "#9B8FB0", accent: "#7E57C2"),
        CayThemePreset(id: "sepia", name: "米黄", isDark: false,
                       background: "#F5EFD9", text: "#3B2F1E", secondary: "#8B7B5E",
                       card: "#EFE6CC", bubble: "#A08B62", accent: "#B0722B"),
        CayThemePreset(id: "green", name: "护眼", isDark: false,
                       background: "#CCE8CF", text: "#243024", secondary: "#5E7A60",
                       card: "#C0E0C3", bubble: "#6E8C70", accent: "#2E7D32"),
        CayThemePreset(id: "night", name: "夜间", isDark: true,
                       background: "#111111", text: "#D8D8D8", secondary: "#8E8E93",
                       card: "#1E1E1E", bubble: "#7C7C82", accent: "#7AB8FF"),
        CayThemePreset(id: "black", name: "黑", isDark: true,
                       background: "#000000", text: "#BDBDBD", secondary: "#6E6E73",
                       card: "#141414", bubble: "#6E6E73", accent: "#8AB4F8")
    ]

    func apply(to style: inout CayStyle) {
        style.isDark = isDark
        style.background = background
        style.text = text
        style.secondary = secondary
        style.card = card
        style.bubble = bubble
        style.accent = accent
    }

    func matches(_ style: CayStyle) -> Bool {
        style.background.lowercased() == background.lowercased()
    }
}

/// 阅读设置弹出面板（孤岛底部弹出式设置面板）：字号/行距/边距/段距/主题/页眉页脚/段评样式。
struct CayReaderStylePanel: View {
    @ObservedObject private var styleStore = CayStyleStore.shared
    let onClose: () -> Void
    let onMore: () -> Void

    private var style: CayStyle { styleStore.style }
    private var theme: CayTheme { CayTheme(style: style) }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { onClose() }
            VStack(spacing: 0) {
                Capsule()
                    .fill(theme.secondary.opacity(0.35))
                    .frame(width: 36, height: 5)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                HStack {
                    Text("阅读设置")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.text)
                    Spacer()
                    Button("完成") { onClose() }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.accent)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        brightnessRow
                        fontSizeRow
                        spacingRow
                        themeRow
                        toggleRow
                        commentStyleRow
                        Button {
                            onMore()
                        } label: {
                            Text("更多设置（热评 / 本章说 / 作者说 / 楼中楼）")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 26)
                }
                .frame(maxHeight: min(480, UIScreen.main.bounds.height * 0.62))
            }
            .frame(maxWidth: .infinity)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous)
                    .fill(theme.background)
                    .ignoresSafeArea(edges: .bottom)
            )
        }
    }

    private var brightnessRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.min")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
            Slider(value: Binding(
                get: { Double(UIScreen.main.brightness) },
                set: { UIScreen.main.brightness = CGFloat(min(1, max(0.05, $0))) }
            ), in: 0.05...1.0)
            .tint(theme.accent)
            Image(systemName: "sun.max.fill")
                .font(.system(size: 15))
                .foregroundStyle(theme.secondary)
        }
    }

    private var fontSizeRow: some View {
        HStack(spacing: 12) {
            Text("字号")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
            Button {
                styleStore.style.fontSize = max(12, styleStore.style.fontSize - 1)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 40, height: 34)
                    .background(theme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(theme.text)
            }
            .buttonStyle(.plain)
            Text("\(Int(style.fontSize))")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.text)
                .frame(minWidth: 30)
            Button {
                styleStore.style.fontSize = min(32, styleStore.style.fontSize + 1)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 40, height: 34)
                    .background(theme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(theme.text)
            }
            .buttonStyle(.plain)
            Spacer()
            themeToggleButton
        }
    }

    private var themeToggleButton: some View {
        Button {
            let presets = CayThemePreset.all
            guard let index = presets.firstIndex(where: { $0.matches(style) }) else { return }
            let next = presets[(index + 1) % presets.count]
            var updated = style
            next.apply(to: &updated)
            styleStore.style = updated
        } label: {
            Text(style.isDark ? "夜间" : "日间")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(theme.card, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var spacingRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text("行距").font(.system(size: 13)).foregroundStyle(theme.secondary).frame(width: 32, alignment: .leading)
                Slider(value: $styleStore.style.lineSpacing, in: 1.2...2.4, step: 0.05)
                    .tint(theme.accent)
                Text(String(format: "%.2f", style.lineSpacing))
                    .font(.system(size: 12)).foregroundStyle(theme.secondary).frame(width: 34)
            }
            HStack(spacing: 10) {
                Text("边距").font(.system(size: 13)).foregroundStyle(theme.secondary).frame(width: 32, alignment: .leading)
                Slider(value: $styleStore.style.horizontalInset, in: 12...32, step: 2)
                    .tint(theme.accent)
                Text("\(Int(style.horizontalInset))")
                    .font(.system(size: 12)).foregroundStyle(theme.secondary).frame(width: 34)
            }
            HStack(spacing: 10) {
                Text("段距").font(.system(size: 13)).foregroundStyle(theme.secondary).frame(width: 32, alignment: .leading)
                Slider(value: $styleStore.style.paragraphSpacing, in: 4...26, step: 2)
                    .tint(theme.accent)
                Text("\(Int(style.paragraphSpacing))")
                    .font(.system(size: 12)).foregroundStyle(theme.secondary).frame(width: 34)
            }
            HStack(spacing: 10) {
                Text("字距").font(.system(size: 13)).foregroundStyle(theme.secondary).frame(width: 32, alignment: .leading)
                Slider(value: $styleStore.style.letterSpacing, in: -0.5...3, step: 0.25)
                    .tint(theme.accent)
                Text(String(format: "%.2f", style.letterSpacing))
                    .font(.system(size: 12)).foregroundStyle(theme.secondary).frame(width: 34)
            }
        }
    }

    private var themeRow: some View {
        HStack(spacing: 12) {
            ForEach(CayThemePreset.all) { preset in
                Button {
                    var updated = style
                    preset.apply(to: &updated)
                    styleStore.style = updated
                } label: {
                    VStack(spacing: 4) {
                        Circle()
                            .fill(Color(cayHex: preset.background) ?? .white)
                            .frame(width: 36, height: 36)
                            .overlay(Text("A")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color(cayHex: preset.text) ?? .primary))
                            .overlay(
                                Circle().stroke(preset.matches(style) ? theme.accent : Color.gray.opacity(0.3),
                                                lineWidth: preset.matches(style) ? 2 : 1)
                            )
                        Text(preset.name)
                            .font(.system(size: 10))
                            .foregroundStyle(theme.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var toggleRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Toggle("页眉", isOn: $styleStore.style.headerEnabled)
                Toggle("页脚", isOn: $styleStore.style.footerEnabled)
                Spacer(minLength: 0)
            }
            Toggle("首行缩进", isOn: $styleStore.style.firstLineIndent)
        }
        .labelStyle(.titleOnly)
        .font(.system(size: 13))
        .toggleStyle(SwitchToggleStyle(tint: theme.accent))
        .foregroundStyle(theme.text)
    }

    private var commentStyleRow: some View {
        HStack(spacing: 14) {
            Text("热评")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
            Picker("热评", selection: $styleStore.style.hotStyle) {
                ForEach(CayHotStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .tint(theme.accent)
            Spacer()
            Text("本章说")
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
            Picker("本章说", selection: $styleStore.style.chapterStyle) {
                ForEach(CayChapterStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .tint(theme.accent)
        }
    }
}
