import SwiftUI
import UIKit

/// 1.9.141 拆阅读器阶段 2：背景 / 亮度条 / 标题行 / HUD / 顶底栏 / 翻页快照
/// 从 ReaderView 的 private var 计算属性改为独立 struct。计算属性不是类型
/// 边界（类型内联进 body），独立 struct 才是——body 的 ZStack 只剩一排
/// struct 名。逻辑零改动：原计算属性的视图代码原样搬移，状态仍归
/// ReaderView 所有，这里只收值 / 个别 Binding / 闭包回调；@AppStorage
/// 同 key 自声明，读写同一份 defaults。

/// 原 themeBackground。背景预热/玻璃取样的 .task 内容仍在 ReaderView
/// （onBackgroundTask 回调），这里只保留 task 的挂载与 id。
@MainActor
struct ReaderBackgroundView: View {
    let nightModeActive: Bool
    let customImage: UIImage?
    let palette: ReaderPalette
    let isKraftTheme: Bool
    let isLandscapeTheme: Bool
    let backgroundImageName: String?
    let effectiveBackground: Color
    let backgroundID: String
    let taskID: String
    let onBackgroundTask: () -> Void

    var body: some View {
        Group {
        // 1.9.129：夜间模式跟随时整页纯黑底，不铺用户自定义背景图、
        // 也不铺成品主题纹理图；开关一关，下面原有分支立即恢复。
        if nightModeActive {
            ReaderTheme.dark.background.ignoresSafeArea()
        } else if let image = customImage {
            GeometryReader { geometry in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .overlay(Color.black.opacity(palette.scrimOpacity))
            }
            .ignoresSafeArea()
        } else if isKraftTheme, let name = backgroundImageName {
            // 牛皮纸原图仅 375×667（@3x 下 125×222pt），拉伸满铺需放大 3 倍以上会发糊（TH-M7）：
            // 改用纯色打底 + 原图原生尺寸平铺，不再拉伸；原图是均匀斑驳纸纹，平铺接缝不明显。
            GeometryReader { geometry in
                ZStack {
                    effectiveBackground
                    Image(name)
                        .resizable(resizingMode: .tile)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .ignoresSafeArea()
        } else if let name = backgroundImageName {
            // 背景图拉伸满铺：整图铺满全屏，不裁切、不留白（纹理图拉伸无感）。
            // 横屏时 9:16 竖图横向拉伸约 285% 会严重变形，改 aspectFill 裁切；
            // 山水图是风景照片（750×1334），竖屏拉伸约 22% 也看得出变形，同样裁切。
            GeometryReader { geometry in
                if isLandscapeTheme || geometry.size.width > geometry.size.height {
                    Image(name)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else {
                    Image(name)
                        .resizable()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .ignoresSafeArea()
        } else {
            effectiveBackground.ignoresSafeArea()
        }
        }
        .id(backgroundID)
        .task(id: taskID) {
            onBackgroundTask()
        }
    }
}

/// 原 brightnessStrip。亮度是 @AppStorage，同 key 自声明。
@MainActor
struct ReaderBrightnessStrip: View {
    let palette: ReaderPalette
    @AppStorage("reader.screen.brightness") private var readerBrightness = ReaderSettingsDefaults.readerBrightness

    var body: some View {
        let height: CGFloat = 168
        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                Capsule()
                    .fill(palette.text.opacity(0.10))
                    .frame(width: 4, height: height)
                Capsule()
                    .fill(palette.text.opacity(0.45))
                    .frame(width: 4, height: max(8, height * CGFloat(readerBrightness)))
                Circle()
                    .fill(palette.text.opacity(0.8))
                    .frame(width: 13, height: 13)
                    .offset(y: -max(8, height * CGFloat(readerBrightness)) + 6)
            }
            .frame(width: 30, height: height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    let ratio = Double(1 - min(max(0, value.location.y / height), 1))
                    readerBrightness = ratio
                    UIScreen.main.brightness = CGFloat(min(1, max(0.01, ratio)))
                }
            )
            Image(systemName: "sun.max.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.text.opacity(0.5))
                .padding(.top, 8)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 3)
        .frame(width: 34)
    }
}

/// 左上角标题行：无框返回箭头 + 章节名（大标题/小章节名二选一）同一行。
/// - 箭头只保留 chevron 本体（无圆形底、无描边，参考起点读书）；视觉槽位 18 宽，
///   13pt chevron 字形约 8pt 宽，居中后箭头与标题的视觉空档约 5pt，标题文字左边缘
///   因此在 leftPadding + 18；点按热区仍是 22×30（视觉宽度与热区分离，见 overlay 箭头）。
/// - 箭头字号 13pt semibold，视觉高度与小章节名（caption）一致；大标题状态下不随大标题放大，
///   仍与标题行居中对齐。箭头用 overlay 挂在标题左侧，不撑高容器，
///   所以大小标题的顶部位置与此前各自浮层时不变，切换时左上角仍是同一点；
///   箭头同时参与标题的两套动画（跨章淡入淡出、大小切换交叉淡化），与标题同步。
/// - 两种模式共用（滚动模式此前没有这个箭头，本版补齐）；菜单打开时整行隐藏，走 topBar。
/// - 1.9.129：大标题回来了（主人定稿：第 1 页大标题、其他页小标题），
///   与箭头同高、放在箭头旁边。
@MainActor
struct ReaderChapterTitleRow: View {
    let hasTitle: Bool
    let bigVisible: Bool
    let smallVisible: Bool
    let titleText: String
    let displayedTitleOpacity: Double
    let palette: ReaderPalette
    let themeBackgroundColor: Color
    let isScrollMode: Bool
    let titleMarker: DpMarker?
    let titleFont: Font
    var cssStyle: ReaderCSSStyle = ReaderCSSStyle()
    let onOpenDpPanel: (DpMarker) -> Void
    let onLastDpTap: () -> Void

    @Environment(\.dismiss) private var dismiss
    /// 1.9.142：关闭走封面缩小动画（BookOpeningView 注入），没注入回落 dismiss。
    @Environment(\.readerOnClose) private var readerOnClose
    @AppStorage("reader.showChapterHUD") private var showChapterHUD = ReaderSettingsDefaults.showChapterHUD
    @AppStorage("reader.leftPadding") private var leftPadding = ReaderSettingsDefaults.leftPadding

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            // 箭头占位：18 宽（视觉槽位）；无标题时撑到 30 高，让单独的箭头仍落在左上槽位里。
            Color.clear
                .frame(width: 18, height: hasTitle ? 1 : 30)
                .allowsHitTesting(false)
            if bigVisible {
                bigTitle
                    // 问题 2-3：跨章卷页时标题先淡出、落点后再淡入；只作用在标题文字上，
                    // 控制条动画（showChrome）也互不叠乘；返回箭头走同一套淡入淡出（见 overlay）。
                    .opacity(displayedTitleOpacity)
                    // 问题 2-2：大→小不再只换字体，旧标题淡出、新标题淡入（交叉淡化）。
                    .id("title-big")
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else if showChapterHUD, smallVisible {
                smallTitle
                    .opacity(displayedTitleOpacity)
                    .id("title-small")
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: bigVisible)
        .overlay(alignment: .leading) {
            // 箭头与标题走同一套动画：跨章时随 displayedTitleOpacity 一起淡出淡入。
            // 视觉槽位 18（chevron 居中，左右各留约 5pt），热区仍是 22×30：
            // Image 先框 18 宽，再框 22 宽左对齐，视觉宽度与热区分离。
            // 透明度只挂在 chevron 的 Image 上，不挂在 Button 上，22×30 热区全程可点。
            Button { if let readerOnClose { readerOnClose() } else { dismiss() } } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.text.opacity(0.8))
                    .opacity(displayedTitleOpacity)
                    .frame(width: 18, height: 30)
                    .frame(width: 22, height: 30, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id(bigVisible ? "arrow-big" : "arrow-small")
            .transition(.opacity.combined(with: .scale(scale: 0.98)))
        }
        .padding(.leading, leftPadding)
    }

    /// 小章节名（第 2 页起）：只显章节名，不挂标题段（-1）气泡——
    /// 气泡只在第 1 页 bigTitle 旁（滚动模式在流内标题占位处）。
    /// 1.9.94 大标题取消时气泡曾移到小标题旁，1.9.129 大标题恢复后
    /// 未撤，导致卷页每页小标题旁恒显气泡，本次删除。
    /// DPBubbleFrameKey 的 -1 上报随之只在第 1 页有：消费方
    /// （ReaderView）defaultValue 为空字典、只遍历 values 做命中
    /// 兜底，不强制取 [-1]，缺失无崩溃依赖。
    /// isScrollMode 参数保留（调用方 API 不变），本行不再使用。
    private var smallTitle: some View {
        Text(titleText)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(cssStyle.swiftUIColor("color") ?? palette.text.opacity(0.62))
            // 左侧的 +18（箭头占位）已由 chapterTitleRow 统一提供，这里不再叠加。
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .shadow(color: themeBackgroundColor.opacity(0.6), radius: 2)
            .allowsHitTesting(false)
            .padding(.trailing, 10)
    }

    /// 大章节名：与 chapterHUD 完全相同的定位（外层 frame 对齐 + safeAreaPadding(.top, 2)
    /// 在 body 的浮层块里统一加，vertical 同样是 2），只是字体保持大版。
    /// 左侧的 +18（返回箭头占位）已由 chapterTitleRow 统一提供，这里不再叠加；
    /// 所以第一页大标题的左上角与后续页小章节名的左上角是同一个点。
    /// 标题文字本身不拦截手势（翻页/呼出控制条照常），只有段评气泡按钮可点。
    private var cssTitleFont: Font {
        if let size = cssStyle.length("font-size", baseFontSize: 19,
                                      viewport: UIScreen.main.bounds.size) {
            let weight: Font.Weight = cssStyle["font-weight"]?.lowercased() == "normal"
                ? .regular : .bold
            if let family = cssStyle["font-family"]?.split(separator: ",").first {
                let name = family.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                let mapped = name.lowercased() == "serif" ? "Songti SC" : name
                return .custom(mapped, size: size).weight(weight)
            }
            return .system(size: size, weight: weight)
        }
        return titleFont.weight(.bold)
    }

    private var bigTitle: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(titleText)
                .font(cssTitleFont)
                .lineLimit(cssStyle.number("line-clamp").map { Int($0) } ?? 1)
                .foregroundStyle(cssStyle.swiftUIColor("color") ?? palette.titleText)
                .opacity(cssStyle.number("opacity") ?? 1)
                .shadow(color: themeBackgroundColor.opacity(0.6), radius: 2)
                .allowsHitTesting(false)
            if let titleMarker {
                Button {
                    onOpenDpPanel(titleMarker)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "text.bubble")
                        Text(BubbleStyleConfig.current().label(count: titleMarker.count)) // 数字模式与段落气泡同口径
                    }
                    .font(.caption2)
                    .foregroundStyle(palette.text.opacity(0.65))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(palette.text.opacity(0.08), in: Capsule())
                    // 需求 4：与段落气泡同走 theme.text 管线，补一道描边。
                    .overlay(Capsule().strokeBorder(palette.text.opacity(0.35)))
                }
                .buttonStyle(.plain)
                .background(
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: DPBubbleFrameKey.self,
                            value: [-1: geometry.frame(in: .named("reader"))]
                        )
                    }
                )
                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in onLastDpTap() })
            }
        }
        .padding(.trailing, 10)
        .padding(.vertical, 2)
    }
}

/// 原 pageHUD / percentHUD（两处同形，文本与颜色由 ReaderView 算好传入）。
@MainActor
struct ReaderHUDView: View {
    let text: String
    let color: Color

    var body: some View {
        // footer.text 在文字处直消费（modifier 套外层被
        // Text 显式字体/颜色压掉）。
        ReaderCSSRegionText(text: text, region: .footer, part: "text",
                            extra: ["text": text], baseFontSize: 11,
                            fallbackFont: .caption2.monospacedDigit(),
                            fallbackColor: color.opacity(0.55))
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
            // 六期 CSS-4 footer 区域（页眉页脚）消费，空 CSS 透传。
            .readerCSSRegion(.footer, part: "body",
                             extra: ["text": text])
    }
}

/// 原 topBar。菜单项的显隐判断在 ReaderView 算好以 Bool 传入，
/// 动作走回调 / 个别 Binding，关闭走注入的 onClose（封面缩小动画）。
@MainActor
struct ReaderTopBar: View {
    let bookName: String
    let subtitle: String
    let palette: ReaderPalette
    let showDpEntry: Bool
    let showDiscussEntry: Bool
    let ttsSpeaking: Bool
    let showCacheEntry: Bool
    let supportsSourceLines: Bool
    let sourceLines: [SourceLine]
    let showWebEntry: Bool
    @Binding var showSearch: Bool
    @Binding var showAppearance: Bool
    @Binding var showSettings: Bool
    @Binding var showDpSheet: Bool
    @Binding var showDiscussSheet: Bool
    @Binding var showNotes: Bool
    @Binding var showTTS: Bool
    let lineTitle: (SourceLine) -> String
    let onBookmark: () -> Void
    var isBookmarked: Bool = false
    let onStartTTS: () -> Void
    let onCache: () -> Void
    let onFindSources: () -> Void
    let onToggleConvert: () -> Void
    let onRefreshLinesManual: () -> Void
    let onSwitchLine: (SourceLine) -> Void
    let onOpenWeb: () -> Void
    /// 等待期返回（取消等待真停重试后退出）；nil 走默认关闭。
    var onBack: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    /// 1.9.142：关闭走封面缩小动画（BookOpeningView 注入），没注入回落 dismiss。
    @Environment(\.readerOnClose) private var readerOnClose
    @AppStorage("reader.convert") private var convertMode = ReaderSettingsDefaults.convertMode
    /// 1.9.144 A：三点改自绘面板（系统 Menu 原生皮与面板不是一套，
    /// 线路子菜单还叠两层）；点三点弹 scaffold 同皮 sheet 分组。
    @State private var showMore = false
    @State private var linesExpanded = false

    var body: some View {
        HStack(spacing: 12) {
            // 六期 readerTop 区域：返回按钮在布局外（孤岛口径），
            // 标题/书签/三点进插槽；无自定义文档时 fallback 原生不变。
            Button {
                if let onBack { onBack() }
                else if let readerOnClose { readerOnClose() }
                else { dismiss() }
            } label: {
                // header.back 在图标处直消费（外层 modifier 的
                // font/color 被 Image 显式字体与 HStack 前景压掉）。
                let backValues = ReaderCSSRegionValues.values(
                    region: .header, part: "back",
                    extra: ["icon": "back", "dark": palette.isDark ? "1" : "0"],
                    baseFontSize: 20, dark: palette.isDark)
                Image(systemName: "chevron.left")
                    .font(backValues.font ?? .system(size: 20, weight: .semibold))
                    .foregroundStyle(backValues.foreground ?? palette.text)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .opacity(backValues.isHidden ? 0 : 1)
            }
            LayoutAreaHost(
                area: .readerTop,
                slots: [
                    LayoutSlot("title") { titleStack },
                    LayoutSlot("bookmark") { bookmarkButton },
                    LayoutSlot("more") { moreButton },
                ],
                context: topLayoutContext,
                nightOverride: palette.isDark
            ) {
                HStack(spacing: 12) {
                    titleStack
                    Spacer()
                    bookmarkButton
                    moreButton
                }
            }
        }
        .foregroundStyle(palette.text)
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .panghuGlass(cornerRadius: 24, tint: palette.glassTint)
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(palette.text.opacity(0.08)))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .padding(.horizontal, 10)
        .padding(.top, 6)
        // 六期 CSS-4 header 区域（阅读顶栏）消费，空 CSS 透传。
        .readerCSSRegion(.header, part: "body")
    }

    private var topLayoutContext: LayoutContext {
        var context = LayoutContext(area: .readerTop)
        context.book = ["name": .string(bookName)]
        context.chapter = ["title": .string(subtitle)]
        return context
    }

    private var titleStack: some View {
        // header.title/.subtitle 在文字处直消费。
        VStack(alignment: .leading, spacing: 2) {
            ReaderCSSRegionText(
                text: bookName, region: .header, part: "title",
                extra: ["text": bookName, "book": bookName,
                        "chapter": subtitle,
                        "dark": palette.isDark ? "1" : "0"],
                baseFontSize: 15,
                fallbackFont: .subheadline.weight(.semibold),
                fallbackColor: palette.text, fallbackLineLimit: 1)
            ReaderCSSRegionText(
                text: subtitle, region: .header, part: "subtitle",
                extra: ["text": subtitle, "book": bookName,
                        "chapter": subtitle,
                        "dark": palette.isDark ? "1" : "0"],
                baseFontSize: 12, fallbackFont: .caption,
                fallbackColor: palette.text.opacity(0.6),
                fallbackLineLimit: 1)
        }
    }

    private var bookmarkButton: some View {
        Button {
            onBookmark()
        } label: {
            let iconValues = ReaderCSSRegionValues.values(
                region: .header, part: "icon",
                extra: ["icon": "bookmark",
                        "bookmarked": isBookmarked ? "1" : "0",
                        "dark": palette.isDark ? "1" : "0"],
                baseFontSize: 19, dark: palette.isDark)
            Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                .font(iconValues.font ?? .system(size: 19, weight: .medium))
                .foregroundStyle(iconValues.foreground ?? palette.text)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
                .opacity(iconValues.isHidden ? 0 : 1)
        }
    }

    private var moreButton: some View {
        Button {
            showMore = true
        } label: {
            let iconValues = ReaderCSSRegionValues.values(
                region: .header, part: "icon",
                extra: ["icon": "more",
                        "dark": palette.isDark ? "1" : "0"],
                baseFontSize: 19, dark: palette.isDark)
            Image(systemName: "ellipsis.circle")
                .font(iconValues.font ?? .system(size: 20, weight: .medium))
                .foregroundStyle(iconValues.foreground ?? palette.text)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
                .opacity(iconValues.isHidden ? 0 : 1)
        }
        .sheet(isPresented: $showMore) {
            morePanel
                .readerSheet(palette: palette)
        }
    }

    /// 三点自绘面板：与外观/设置同一 scaffold 皮，分组卡片+图标行；
    /// 线路检测面板内展开，不再叠第二层系统菜单。
    private var morePanel: some View {
        ReaderSheetScaffold(
            title: "更多", palette: palette, actionTitle: "完成",
            action: { showMore = false }
        ) {
            ReaderSheetSection(title: "阅读", palette: palette) {
                VStack(spacing: 0) {
                    moreRow("正文查找", "magnifyingglass") { dismissThen { showSearch = true } }
                    if showDpEntry {
                        moreRow("段评", "text.bubble") { dismissThen { showDpSheet = true } }
                    }
                    if showDiscussEntry {
                        moreRow("热评 / 本章说", "text.bubble") { dismissThen { showDiscussSheet = true } }
                    }
                    moreRow("笔记", "note.text") { dismissThen { showNotes = true } }
                }
            }
            ReaderSheetSection(title: "听书", palette: palette) {
                VStack(spacing: 0) {
                    moreRow(ttsSpeaking ? "重新朗读本章" : "朗读本章", "speaker.wave.2") {
                        showMore = false
                        onStartTTS()
                    }
                    if ttsSpeaking {
                        moreRow("听书", "slider.horizontal.3") { dismissThen { showTTS = true } }
                    }
                }
            }
            ReaderSheetSection(title: "书源", palette: palette) {
                VStack(spacing: 0) {
                    if showCacheEntry {
                        moreRow("缓存后 20 章", "arrow.down.circle") {
                            showMore = false
                            onCache()
                        }
                    }
                    if supportsSourceLines {
                        moreRow("换源", "arrow.left.arrow.right") {
                            showMore = false
                            onFindSources()
                        }
                    }
                    moreRow(convertMode == "tw" ? "转回简体" : "繁体转换", "character.book.closed") {
                        showMore = false
                        onToggleConvert()
                    }
                    if supportsSourceLines {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { linesExpanded.toggle() }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .foregroundStyle(palette.accent)
                                    .frame(width: 24)
                                Text(sourceLines.isEmpty ? "检测书源线路" : "线路检测 · \(sourceLines.count) 条")
                                    .foregroundStyle(palette.text)
                                Spacer()
                                Image(systemName: linesExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.secondaryText)
                            }
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if linesExpanded {
                            if sourceLines.isEmpty {
                                moreRow("检测书源线路", "antenna.radiowaves.left.and.right") {
                                    onRefreshLinesManual()
                                }
                            } else {
                                ForEach(sourceLines) { line in
                                    Button {
                                        showMore = false
                                        onSwitchLine(line)
                                    } label: {
                                        HStack(spacing: 12) {
                                            Group {
                                                if line.ok {
                                                    Circle()
                                                        .fill(line.latency <= 100 ? Color.green : (line.latency <= 500 ? Color.yellow : Color.red))
                                                        .frame(width: 10, height: 10)
                                                } else {
                                                    Image(systemName: "xmark.circle.fill")
                                                        .foregroundStyle(Color.gray)
                                                }
                                            }
                                            .frame(width: 24)
                                            Text(line.ok ? lineTitle(line) : "\(line.name) · 连不上").foregroundStyle(line.ok ? palette.text : palette.secondaryText)
                                            Spacer()
                                        }
                                        .padding(.vertical, 11)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                moreRow("重新检测延迟", "arrow.clockwise") {
                                    onRefreshLinesManual()
                                }
                            }
                        }
                    }
                    if showWebEntry {
                        moreRow("在浏览器打开（换源等高级功能）", "safari") {
                            showMore = false
                            onOpenWeb()
                        }
                    }
                }
            }
        }
    }

    private func moreRow(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(palette.accent)
                    .frame(width: 24)
                Text(title).foregroundStyle(palette.text)
                Spacer()
            }
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 先关本面板再开目标 sheet，避免 sheet 叠 sheet 被系统吞掉。
    private func dismissThen(_ action: @escaping () -> Void) {
        showMore = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: action)
    }
}

/// 原 bottomBar + BottomMenuItem + visibleBottomMenuItems + bottomMenuButton。
/// 菜单开关与进度模式是 @AppStorage，同 key 自声明；上一章/下一章的
/// 即时反馈逻辑仍在 ReaderView（回调），这里只发动作。
@MainActor
struct ReaderBottomBar: View {
    let pageText: String
    let progressValue: Double
    let progressPercentText: String
    let palette: ReaderPalette
    let index: Int
    let chapterCount: Int
    @Binding var showTOC: Bool
    @Binding var showAppearance: Bool
    @Binding var showSettings: Bool
    let onPrevChapter: () -> Void
    let onNextChapter: () -> Void

    @AppStorage("reader.menu.prevChapter") private var menuShowPrevChapter = ReaderSettingsDefaults.menuShowPrevChapter
    @AppStorage("reader.menu.toc") private var menuShowTOC = ReaderSettingsDefaults.menuShowTOC
    @AppStorage("reader.menu.appearance") private var menuShowAppearance = ReaderSettingsDefaults.menuShowAppearance
    @AppStorage("reader.menu.settings") private var menuShowSettings = ReaderSettingsDefaults.menuShowSettings
    @AppStorage("reader.menu.nextChapter") private var menuShowNextChapter = ReaderSettingsDefaults.menuShowNextChapter
    @AppStorage("reader.menu.progressMode") private var menuProgressMode = ReaderSettingsDefaults.menuProgressMode

    /// 1.9.95（第 10 条）：底部菜单项——每项单独开关，默认全开；
    /// 隐藏后剩余按钮仍等距分布（ForEach 里只在项与项之间放 Spacer）。
    /// rawValue 即 CSS ctx.item 值（[item=toc] 等），勿改名。
    private enum BottomMenuItem: String, CaseIterable {
        case prevChapter, toc, appearance, settings, nextChapter
    }

    private var visibleBottomMenuItems: [BottomMenuItem] {
        BottomMenuItem.allCases.filter { item in
            switch item {
            case .prevChapter: return menuShowPrevChapter
            case .toc: return menuShowTOC
            case .appearance: return menuShowAppearance
            case .settings: return menuShowSettings
            case .nextChapter: return menuShowNextChapter
            }
        }
    }

    @ViewBuilder
    private func bottomMenuButton(for item: BottomMenuItem) -> some View {
        switch item {
        case .prevChapter:
            // 1.9.133 13b：底部菜单「上一章」也落上一章最后一页。
            // 1.9.135：点按即时反馈——同步置轻量态（loadingTarget + loading，
            // 旧章轻 dim 0.9），不等 loadChapter 的 Task 排到主线程；
            // 同步作废当次排版预热（prewarmGeneration +1），换章优先。
            Button {
                onPrevChapter()
            } label: {
                Label("上一章", systemImage: "chevron.left")
            }
            .disabled(index <= 0)
        case .toc:
            Button { showTOC = true } label: {
                Label("目录", systemImage: "list.bullet")
            }
        case .appearance:
            Button { showAppearance = true } label: {
                Label("外观", systemImage: "textformat.size")
            }
        case .settings:
            Button { showSettings = true } label: {
                Label("设置", systemImage: "gearshape")
            }
        case .nextChapter:
            // 1.9.135：点按即时反馈——同步置轻量态（loadingTarget + loading，
            // 旧章轻 dim 0.9），不等 loadChapter 的 Task 排到主线程；
            // 同步作废当次排版预热（prewarmGeneration +1），换章优先。
            Button {
                onNextChapter()
            } label: {
                Label("下一章", systemImage: "chevron.right")
            }
            .disabled(index + 1 >= chapterCount)
        }
    }

    var body: some View {
        // 六期 readerBottom 区域：进度行/菜单行进插槽，菜单底栏与
        // 三点形态不动；无自定义文档时 fallback 原生不变。
        LayoutAreaHost(
            area: .readerBottom,
            slots: [
                LayoutSlot("progress") { progressRow },
                LayoutSlot("menu") { menuRow },
            ],
            context: bottomLayoutContext,
            nightOverride: palette.isDark
        ) {
            VStack(spacing: 8) {
                progressRow
                menuRow
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .panghuGlass(cornerRadius: 26, tint: palette.glassTint)
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(palette.text.opacity(0.08)))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
        // 六期 CSS-4 menu 区域（阅读底栏菜单）消费，空 CSS 透传；
        // 菜单形态（底栏+三点）不动。
        .readerCSSRegion(.menu, part: "body",
                         extra: ["index": String(index),
                                 "total": String(chapterCount),
                                 "count": String(chapterCount)])
    }

    private var bottomLayoutContext: LayoutContext {
        var context = LayoutContext(area: .readerBottom)
        context.chapter = [
            "index": .number(Double(index)),
            "count": .number(Double(chapterCount)),
        ]
        context.params = [
            "pageText": .string(pageText),
            "progress": .number(progressValue),
            "progressPercent": .string(progressPercentText),
        ]
        return context
    }

    private var progressRow: some View {
            // 优化4 menu 子选择器：进度行 .progress，空 CSS 透传。
            HStack(spacing: 12) {
                // 1.9.95（第 6 条）：滚动模式显示字符位置（13/1618），
                // 卷页模式保持页码/总页数。
                ReaderCSSRegionText(
                    text: pageText, region: .menu, part: "progress",
                    extra: ["text": pageText, "pageText": pageText,
                            "dark": palette.isDark ? "1" : "0"],
                    baseFontSize: 12,
                    fallbackFont: .caption.monospacedDigit(),
                    fallbackColor: palette.footerText.opacity(0.6))
                // 1.9.95（第 10 条）：进度显示 hidden 时整段进度隐藏；
                // chapter 模式进度条按本章走，book 模式按全书走。
                if menuProgressMode != "hidden" {
                    ReadingProgressBar(value: progressValue)
                        .frame(maxWidth: .infinity)
                    ReaderCSSRegionText(
                        text: progressPercentText, region: .menu,
                        part: "progress",
                        extra: ["text": progressPercentText,
                                "progressPercent": progressPercentText,
                                "dark": palette.isDark ? "1" : "0"],
                        baseFontSize: 12,
                        fallbackFont: .caption.monospacedDigit(),
                        fallbackColor: palette.footerText.opacity(0.6))
                }
            }
            .readerCSSRegion(.menu, part: "progress",
                             extra: ["text": pageText,
                                     "pageText": pageText,
                                     "progress": String(progressValue),
                                     "progressPercent": progressPercentText,
                                     "index": String(index),
                                     "total": String(chapterCount),
                                     "count": String(chapterCount)])
    }

    private var menuRow: some View {
            // menu.row 字体/颜色直取值（HStack 显式 font/
            // foreground 会压外层 modifier）；容器 modifier
            // 只留背景/内边距等。
            let rowValues = ReaderCSSRegionValues.values(
                region: .menu, part: "row",
                extra: ["dark": palette.isDark ? "1" : "0"],
                baseFontSize: 13, dark: palette.isDark)
            return HStack {
                ForEach(Array(visibleBottomMenuItems.enumerated()), id: \.offset) { i, item in
                    if i > 0 { Spacer() }
                    bottomMenuButton(for: item)
                        // 优化4 menu 子选择器：每项 .item，
                        // [item=prevChapter/toc/appearance/
                        // settings/nextChapter] 分开写。
                        .readerCSSRegion(.menu, part: "item",
                                         extra: ["item": item.rawValue,
                                                 "itemIndex": String(i),
                                                 "index": String(index),
                                                 "total": String(chapterCount),
                                                 "count": String(chapterCount)])
                }
            }
            .font(rowValues.font ?? .system(size: 13, weight: .medium))
            .labelStyle(.vstack)
            .foregroundStyle(rowValues.foreground ?? palette.text)
            // 优化4 menu 子选择器：菜单行 .row，空 CSS 透传。
            .readerCSSRegion(.menu, part: "row",
                             extra: ["index": String(index),
                                     "total": String(chapterCount),
                                     "count": String(chapterCount)])
    }
}

