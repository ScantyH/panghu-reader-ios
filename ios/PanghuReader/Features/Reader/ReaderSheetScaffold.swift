import SwiftUI

/// 阶段 B（弹窗统一）：阅读器内面板共用容器——外观（ReaderDisplayPanel）
/// 与设置（ReaderScreenPanel）同一套皮，不再各写一套。
/// - 底：palette.sheetFill 实色，不再叠整面 PanghuGlassBackground 玻璃；
///   玻璃层会把底色和卡内缩略图一起提亮漂白（牛皮纸下尤其明显）。
/// - 标题栏：左空 / 中标题 / 右 accent 胶囊按钮，两面板同款。
/// - tint 统一 palette.accent：开关、滑杆、分段控件、菜单按钮同色，
///   不再一处绿、一处黑、一处灰褐。
/// - Dynamic Type 上限 xxxLarge：大字号下控件不再膨胀变形。
/// 新 struct 一律 internal（跨文件引用，勿加 private——1.9.142 教训）。
struct ReaderSheetScaffold<Content: View>: View {
    let title: String
    let palette: ReaderPalette
    /// 独立页（ReaderAppearancePage）传 false，藏掉自绘标题栏，
    /// 标题与「保存」走导航栏；阅读器内面板默认 true。
    var showsHeader: Bool = true
    let actionTitle: String
    let action: () -> Void
    let content: Content

    init(
        title: String,
        palette: ReaderPalette,
        showsHeader: Bool = true,
        actionTitle: String,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.palette = palette
        self.showsHeader = showsHeader
        self.actionTitle = actionTitle
        self.action = action
        self.content = content()
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                if showsHeader { header }
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            // 藏了自绘标题栏时顶上补 18pt，不贴导航栏；
            // 显示标题栏时由 header 自带 top padding。
            .padding(.top, showsHeader ? 0 : 18)
            .padding(.bottom, 34)
        }
        .background { palette.sheetFill.ignoresSafeArea() }
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var header: some View {
        ZStack {
            Text(title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(palette.text)
            HStack {
                Spacer()
                Button(action: action) {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.onAccent)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(palette.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 18)
    }
}

/// 面板内分组卡片：标题 + artFill 实色卡 + 可选脚注。
/// artFill 是底色向文字色混 6%（深色 10%）的实色，与 sheetFill 底
/// 拉开一档，再加 1px text 描边，分组边界一眼可见；不再用同色系
/// glassTint 玻璃卡与底糊成一片，卡内缩略图也不被玻璃漂白。
struct ReaderSheetSection<Content: View>: View {
    var title: String? = nil
    let palette: ReaderPalette
    var footer: String? = nil
    let content: Content

    init(
        title: String? = nil,
        palette: ReaderPalette,
        footer: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.palette = palette
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.leading, 4)
            }
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(palette.artFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .strokeBorder(palette.text.opacity(palette.isDark ? 0.14 : 0.08), lineWidth: 1)
                }
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
                    .padding(.leading, 4)
            }
        }
    }
}
