import SwiftUI

/// 孤岛 `ReaderStyle` 的评论/排版相关设置面板（字段名与孤岛一致）。
@MainActor
struct CayReaderSettingsView: View {
    @ObservedObject private var styleStore = CayStyleStore.shared
    @Environment(\.dismiss) private var dismiss
    private var theme: CayTheme { CayTheme(style: styleStore.style) }

    var body: some View {
        NavigationStack {
            Form {
                Section("排版") {
                    VStack(alignment: .leading) {
                        Text("字号 \(Int(styleStore.style.fontSize))")
                        Slider(value: $styleStore.style.fontSize, in: 14...28, step: 1)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "行距 %.2f", styleStore.style.lineSpacing))
                        Slider(value: $styleStore.style.lineSpacing, in: 1.2...2.4, step: 0.05)
                    }
                    VStack(alignment: .leading) {
                        Text("左右边距 \(Int(styleStore.style.horizontalInset))")
                        Slider(value: $styleStore.style.horizontalInset, in: 12...32, step: 2)
                    }
                    VStack(alignment: .leading) {
                        Text("段落间距 \(Int(styleStore.style.paragraphSpacing))")
                        Slider(value: $styleStore.style.paragraphSpacing, in: 4...26, step: 2)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "字距 %.2f", styleStore.style.letterSpacing))
                        Slider(value: $styleStore.style.letterSpacing, in: -0.5...3, step: 0.25)
                    }
                    Toggle("首行缩进", isOn: $styleStore.style.firstLineIndent)
                    Toggle("显示页眉", isOn: $styleStore.style.headerEnabled)
                    Toggle("显示页脚", isOn: $styleStore.style.footerEnabled)
                }
                Section("段评") {
                    VStack(alignment: .leading) {
                        Text("评论字号 \(Int(styleStore.style.commentFontSize))")
                        Slider(value: $styleStore.style.commentFontSize, in: 12...20, step: 1)
                    }
                    Toggle("显示头像", isOn: $styleStore.style.commentShowsAvatar)
                    Toggle("显示称号", isOn: $styleStore.style.commentShowsBadge)
                    Toggle("下滑关闭面板", isOn: $styleStore.style.commentSwipeClose)
                    Picker("段评面板", selection: $styleStore.style.paragraphPanelSize) {
                        ForEach(CayCommentPanelSize.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    Stepper("内联回复条数 \(styleStore.style.inlineReplies)",
                            value: $styleStore.style.inlineReplies, in: 0...10)
                }
                Section("热评") {
                    Picker("样式", selection: $styleStore.style.hotStyle) {
                        ForEach(CayHotStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Stepper("最多行数 \(styleStore.style.hotLines)",
                            value: $styleStore.style.hotLines, in: 1...8)
                    VStack(alignment: .leading) {
                        Text("热评字号 \(Int(styleStore.style.hotFontSize))")
                        Slider(value: $styleStore.style.hotFontSize, in: 11...18, step: 1)
                    }
                    Toggle("显示头像", isOn: $styleStore.style.hotShowsAvatar)
                }
                Section("本章说 / 作者说") {
                    Picker("本章说样式", selection: $styleStore.style.chapterStyle) {
                        ForEach(CayChapterStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Stepper("章末预览条数 \(styleStore.style.chapterPreviewCount)",
                            value: $styleStore.style.chapterPreviewCount, in: 0...10)
                    Picker("作者说样式", selection: $styleStore.style.authorNoteStyle) {
                        ForEach(CayChapterStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("本章说面板", selection: $styleStore.style.chapterPanelSize) {
                        ForEach(CayCommentPanelSize.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Section("楼中楼") {
                    VStack(alignment: .leading) {
                        Text("回复字号 \(Int(styleStore.style.replyFontSize))")
                        Slider(value: $styleStore.style.replyFontSize, in: 11...18, step: 1)
                    }
                    VStack(alignment: .leading) {
                        Text("头像大小 \(Int(styleStore.style.replyAvatarSize))")
                        Slider(value: $styleStore.style.replyAvatarSize, in: 16...40, step: 2)
                    }
                    Toggle("显示头像", isOn: $styleStore.style.replyShowsAvatar)
                }
                Section("主题色") {
                    Toggle("深色", isOn: $styleStore.style.isDark)
                    Button("应用日间配色") { applyPalette(dark: false) }
                    Button("应用夜间配色") { applyPalette(dark: true) }
                }
            }
            .navigationTitle("阅读设置")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }

    private func applyPalette(dark: Bool) {
        styleStore.style.isDark = dark
        styleStore.style.background = dark ? "#111111" : "#FFFFFF"
        styleStore.style.text = dark ? "#E5E5E5" : "#1C1C1E"
        styleStore.style.secondary = dark ? "#8E8E93" : "#8E8E93"
        styleStore.style.card = dark ? "#1E1E1E" : "#F5F5F7"
        styleStore.style.bubble = dark ? "#A1A1AA" : "#8E8E93"
    }
}
