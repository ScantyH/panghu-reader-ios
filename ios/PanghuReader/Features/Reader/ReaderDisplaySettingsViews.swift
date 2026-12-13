import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// themeRaw（成品 rawValue 或 "custom:<id>"）→ 调色板（1.9.133 第 12 条）：
/// 成品走 ReaderTheme.tintBaseColor/text/isDark，自定义走 store 的六色，
/// 找不到（被删的自定义主题）回落淡紫。外观面板与设置页共用，
/// 调用点不用各自拼；scrimOpacity 0，面板底就是 sheetFill 本身。
@MainActor
private func panghuPalette(forThemeRaw themeRaw: String, customThemes: CustomReaderThemeStore) -> ReaderPalette {
    let theme = ReaderTheme(rawValue: themeRaw) ?? .lilac
    let custom: CustomReaderTheme? = {
        guard let id = CustomReaderThemeStore.id(from: themeRaw) else { return nil }
        return customThemes.theme(id: id)
    }()
    return ReaderPalette.make(
        base: custom?.backgroundColor ?? theme.tintBaseColor,
        text: custom?.textColor ?? theme.text,
        isDark: custom?.isDark ?? theme.isDark,
        scrimOpacity: 0,
        custom: custom
    )
}

/// 阅读页「外观」：所有会改变阅读界面显示的内容都集中在这里。
struct ReaderDisplayPanel: View {
    // 1.9.133（第 2 条）：真草稿——对外仍是 24 个 @Binding（调用点零改动，
    // ReaderView 与 ReaderAppearancePage 的传参原样编译），对内全部改走
    // 同名 @State 草稿：init 时从传入值初始化，改了先不生效，点「保存」
    // 才一次性写回（save()），再调 onApply()，然后 dismiss。
    // 内部代码一律读写草稿，不直接碰 source*；写回只在 save() 里。
    // 注意：customBackground（@AppStorage，面板内部）同样走草稿，
    // 只有选图的存盘/删图本身是立即的文件操作，不进草稿。
    @Binding private var sourceFontSize: Double
    @Binding private var sourceLineHeight: Double
    @Binding private var sourceParagraphSpacing: Double
    @Binding private var sourceLetterSpacing: Double
    @Binding private var sourceFirstLineIndent: Double
    @Binding private var sourceTextAlignment: String
    @Binding private var sourceThemeRaw: String
    @Binding private var sourceTurnMode: String
    @Binding private var sourceLeftPadding: Double
    @Binding private var sourceRightPadding: Double
    @Binding private var sourceTopPadding: Double
    @Binding private var sourceBottomPadding: Double
    @Binding private var sourceTitleScale: Double
    @Binding private var sourceFontName: String
    @Binding private var sourceConvertMode: String
    @Binding private var sourceShowPageHUD: Bool
    @Binding private var sourcePageHUDAlign: String
    @Binding private var sourceShowPercentHUD: Bool
    @Binding private var sourcePercentHUDAlign: String
    /// 1.9.129：章节名 HUD 开关与位置（1.9.95 的做法恢复）——绑
    /// reader.showChapterHUD / reader.chapterHUDAlign，与 ReaderView
    /// 的 @AppStorage 同一份 key；位置取值 leading/center/trailing，
    /// 与页码/百分比 HUD 的三档一致。
    @Binding private var sourceShowChapterHUD: Bool
    @Binding private var sourceChapterHUDAlign: String
    @Binding private var sourceLoadingStyle: String
    @Binding private var sourceLoadingSize: Double
    @Binding private var sourceLoadingSpeed: Double
    let onApply: () -> Void
    var showsTypographyExtras = true
    /// 独立页（ReaderAppearancePage）传 false，藏掉内容区自绘 header，
    /// 标题与「保存」走导航栏；阅读器内面板默认 true。
    var showsHeader = true
    /// 独立页工具栏「保存」的触发器：面板出现时把 save 闭包交出去，
    /// 页面点保存时同步调它再 dismiss；阅读器内面板不用它。
    var saveAction: Binding<(() -> Void)?> = .constant(nil)

    @State private var fontSize: Double
    @State private var lineHeight: Double
    @State private var paragraphSpacing: Double
    @State private var letterSpacing: Double
    @State private var firstLineIndent: Double
    @State private var textAlignment: String
    @State private var themeRaw: String
    @State private var turnMode: String
    @State private var leftPadding: Double
    @State private var rightPadding: Double
    @State private var topPadding: Double
    @State private var bottomPadding: Double
    @State private var titleScale: Double
    @State private var fontName: String
    @State private var convertMode: String
    @State private var showPageHUD: Bool
    @State private var pageHUDAlign: String
    @State private var showPercentHUD: Bool
    @State private var percentHUDAlign: String
    @State private var showChapterHUD: Bool
    @State private var chapterHUDAlign: String
    @State private var loadingStyle: String
    @State private var loadingSize: Double
    @State private var loadingSpeed: Double

    init(
        fontSize: Binding<Double>,
        lineHeight: Binding<Double>,
        paragraphSpacing: Binding<Double>,
        letterSpacing: Binding<Double>,
        firstLineIndent: Binding<Double>,
        textAlignment: Binding<String>,
        themeRaw: Binding<String>,
        turnMode: Binding<String>,
        leftPadding: Binding<Double>,
        rightPadding: Binding<Double>,
        topPadding: Binding<Double>,
        bottomPadding: Binding<Double>,
        titleScale: Binding<Double>,
        fontName: Binding<String>,
        convertMode: Binding<String>,
        showPageHUD: Binding<Bool>,
        pageHUDAlign: Binding<String>,
        showPercentHUD: Binding<Bool>,
        percentHUDAlign: Binding<String>,
        showChapterHUD: Binding<Bool>,
        chapterHUDAlign: Binding<String>,
        loadingStyle: Binding<String>,
        loadingSize: Binding<Double>,
        loadingSpeed: Binding<Double>,
        onApply: @escaping () -> Void,
        showsTypographyExtras: Bool = true,
        showsHeader: Bool = true,
        saveAction: Binding<(() -> Void)?> = .constant(nil)
    ) {
        _sourceFontSize = fontSize
        _fontSize = State(initialValue: fontSize.wrappedValue)
        _sourceLineHeight = lineHeight
        _lineHeight = State(initialValue: lineHeight.wrappedValue)
        _sourceParagraphSpacing = paragraphSpacing
        _paragraphSpacing = State(initialValue: paragraphSpacing.wrappedValue)
        _sourceLetterSpacing = letterSpacing
        _letterSpacing = State(initialValue: letterSpacing.wrappedValue)
        _sourceFirstLineIndent = firstLineIndent
        _firstLineIndent = State(initialValue: firstLineIndent.wrappedValue)
        _sourceTextAlignment = textAlignment
        _textAlignment = State(initialValue: textAlignment.wrappedValue)
        _sourceThemeRaw = themeRaw
        _themeRaw = State(initialValue: themeRaw.wrappedValue)
        _sourceTurnMode = turnMode
        _turnMode = State(initialValue: turnMode.wrappedValue)
        _sourceLeftPadding = leftPadding
        _leftPadding = State(initialValue: leftPadding.wrappedValue)
        _sourceRightPadding = rightPadding
        _rightPadding = State(initialValue: rightPadding.wrappedValue)
        _sourceTopPadding = topPadding
        _topPadding = State(initialValue: topPadding.wrappedValue)
        _sourceBottomPadding = bottomPadding
        _bottomPadding = State(initialValue: bottomPadding.wrappedValue)
        _sourceTitleScale = titleScale
        _titleScale = State(initialValue: titleScale.wrappedValue)
        _sourceFontName = fontName
        _fontName = State(initialValue: fontName.wrappedValue)
        _sourceConvertMode = convertMode
        _convertMode = State(initialValue: convertMode.wrappedValue)
        _sourceShowPageHUD = showPageHUD
        _showPageHUD = State(initialValue: showPageHUD.wrappedValue)
        _sourcePageHUDAlign = pageHUDAlign
        _pageHUDAlign = State(initialValue: pageHUDAlign.wrappedValue)
        _sourceShowPercentHUD = showPercentHUD
        _showPercentHUD = State(initialValue: showPercentHUD.wrappedValue)
        _sourcePercentHUDAlign = percentHUDAlign
        _percentHUDAlign = State(initialValue: percentHUDAlign.wrappedValue)
        _sourceShowChapterHUD = showChapterHUD
        _showChapterHUD = State(initialValue: showChapterHUD.wrappedValue)
        _sourceChapterHUDAlign = chapterHUDAlign
        _chapterHUDAlign = State(initialValue: chapterHUDAlign.wrappedValue)
        _sourceLoadingStyle = loadingStyle
        _loadingStyle = State(initialValue: loadingStyle.wrappedValue)
        _sourceLoadingSize = loadingSize
        _loadingSize = State(initialValue: loadingSize.wrappedValue)
        _sourceLoadingSpeed = loadingSpeed
        _loadingSpeed = State(initialValue: loadingSpeed.wrappedValue)
        self.onApply = onApply
        self.showsTypographyExtras = showsTypographyExtras
        self.showsHeader = showsHeader
        self.saveAction = saveAction
        _storedCustomBackground = AppStorage(wrappedValue: false, "reader.customBackground")
        _customBackground = State(initialValue: UserDefaults.standard.bool(forKey: "reader.customBackground"))
        // 菜单落位：段评气泡/热评模板同样走草稿，点保存才写盘。
        let bubble = BubbleStyleConfig.current()
        _bubbleStyle = State(initialValue: bubble.style)
        _bubbleNumberMode = State(initialValue: bubble.numberMode)
        _bubbleHeatMode = State(initialValue: bubble.heatMode)
        _bubbleHeatThreshold = State(initialValue: bubble.heatThreshold)
        _bubbleFollowTheme = State(initialValue: bubble.followTheme)
        _hotPreset = State(initialValue:
            UserDefaults.standard.string(forKey: "reader.hotTemplate.preset") ?? "default")
        _hotTemplate = State(initialValue: HotCardTemplateStore.current())
    }

    /// 保存：草稿一次性写回调用方（AppStorage），再调 onApply()；
    /// 阅读器内 onApply 是 applyAppearanceIfChanged（key 变了才重排），
    /// 独立页 onApply 是 {}。不 dismiss，调用方自己关。
    private func save() {
        sourceFontSize = fontSize
        sourceLineHeight = lineHeight
        sourceParagraphSpacing = paragraphSpacing
        sourceLetterSpacing = letterSpacing
        sourceFirstLineIndent = firstLineIndent
        sourceTextAlignment = textAlignment
        sourceThemeRaw = themeRaw
        sourceTurnMode = turnMode
        sourceLeftPadding = leftPadding
        sourceRightPadding = rightPadding
        sourceTopPadding = topPadding
        sourceBottomPadding = bottomPadding
        sourceTitleScale = titleScale
        sourceFontName = fontName
        sourceConvertMode = convertMode
        sourceShowPageHUD = showPageHUD
        sourcePageHUDAlign = pageHUDAlign
        sourceShowPercentHUD = showPercentHUD
        sourcePercentHUDAlign = percentHUDAlign
        sourceShowChapterHUD = showChapterHUD
        sourceChapterHUDAlign = chapterHUDAlign
        sourceLoadingStyle = loadingStyle
        sourceLoadingSize = loadingSize
        sourceLoadingSpeed = loadingSpeed
        storedCustomBackground = customBackground
        // 菜单落位：气泡/模板草稿写盘（与 ReaderView 同 key）。
        let defaults = UserDefaults.standard
        defaults.set(bubbleStyle, forKey: "reader.bubble.style")
        defaults.set(bubbleNumberMode, forKey: "reader.bubble.numberMode")
        defaults.set(bubbleHeatMode, forKey: "reader.bubble.heatMode")
        defaults.set(bubbleHeatThreshold, forKey: "reader.bubble.heatThreshold")
        defaults.set(bubbleFollowTheme, forKey: "reader.bubble.followTheme")
        defaults.set(hotPreset, forKey: "reader.hotTemplate.preset")
        if hotPreset == "custom" {
            defaults.set(HotCardTemplateStore.customJSON(for: hotTemplate),
                         forKey: "reader.hotTemplate.customJSON")
        }
        themeOverlays.syncBinding(changedTo: themeRaw, isAppSide: false)
        onApply()
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var customBackgrounds = ReaderBackgroundStore.shared
    /// 1.9.100（第 15 条第一刀）：自定义主题列表。
    @ObservedObject private var customThemes = CustomReaderThemeStore.shared
    @AppStorage("reader.customBackground") private var storedCustomBackground: Bool = ReaderSettingsDefaults.customBackground
    @State private var customBackground: Bool
    @State private var photoItem: PhotosPickerItem?
    /// 自定义背景上传失败时弹提示（TH-M5）。
    @State private var backgroundError = false
    /// 1.9.100：正在编辑的自定义主题 id；导入主题文件、删除确认的状态。
    @State private var editingThemeID: String?
    @State private var showThemeImport = false
    @State private var themeImportError: String?
    @State private var themeToDelete: CustomReaderTheme?
    /// 1.9.97：用户导入的字体（第 16 条），打开面板时读一遍目录。
    // 菜单落位：段评气泡/热评模板草稿（保存才写盘，见 save()）。
    @State private var bubbleStyle: String
    @State private var bubbleNumberMode: String
    @State private var bubbleHeatMode: String
    @State private var bubbleHeatThreshold: Int
    @State private var bubbleFollowTheme: Bool
    @State private var hotPreset: String
    @State private var hotTemplate: HotCardTemplate
    @State private var showHotTemplateImport = false
    @State private var hotTemplateImportError: String?
    @State private var hotTemplateExportURL: URL?
    @State private var customFonts: [CustomFontStore.FontInfo] = []
    @State private var showFontPicker = false
    @State private var showCSSEditor = false
    @ObservedObject private var themeOverlays = ReaderThemeOverlayStore.shared
    @State private var fontImportError: String?

    /// 系统自带字体候选（显示名，PostScript 名）：运行时按 UIFont 能否
    /// 实例化过滤，名字写错或本机没有的直接不出现，不会悄悄回落系统字体。
    private let systemFontOptions: [(title: String, name: String)] = [
        ("黑体", "STHeiti SC"),
        ("兰亭黑", "Lantinghei SC"),
        ("圆体", "Yuanti SC"),
        ("魏碑", "Weibei SC"),
        ("行楷", "Xingkai SC"),
        ("翩翩体", "HanziPen SC"),
        ("Georgia", "Georgia"),
        ("Times", "Times New Roman"),
    ]

    private var availableSystemFonts: [(title: String, name: String)] {
        systemFontOptions.filter { UIFont(name: $0.name, size: 12) != nil }
    }

    private let backgrounds: [ReaderTheme] = ReaderTheme.allCases
    /// 1.9.97 第一批 slide/fade/none；1.9.101 第二批 fold/vertical/ripple，
    /// 九种翻页方式齐了（模板 Cay 的 pageMode 九种同款）。
    private let turnModes: [(id: String, title: String, icon: String)] = [
        ("curl", "仿真", "book.pages"),
        ("slide", "滑动", "rectangle.portrait.and.arrow.forward"),
        ("cover", "覆盖", "rectangle.on.rectangle"),
        ("fold", "折叠", "rectangle.stack"),
        ("vertical", "上下", "arrow.up.and.down.square"),
        ("ripple", "涟漪", "water.waves"),
        ("fade", "淡入", "rectangle.dashed"),
        ("scroll", "滚动", "arrow.up.and.down"),
        ("none", "无动", "rectangle"),
    ]

    private var justified: Binding<Bool> {
        Binding(
            get: { textAlignment == "justify" },
            set: { textAlignment = $0 ? "justify" : "leading" }
        )
    }

    /// 当前草稿主题的调色板（1.9.133 第 12 条，B 方案）：面板底与卡片
    /// tint 都跟草稿主题走，换主题时面板当场预览，点保存才真正生效。
    private var palette: ReaderPalette {
        panghuPalette(forThemeRaw: themeRaw, customThemes: customThemes)
    }

    var body: some View {
        // 阶段 B：与设置面板共用 ReaderSheetScaffold（sheetFill 实底、
        // artFill 实色卡、accent 胶囊「保存」、Dynamic Type 上限）。
        // 原整面玻璃底 + glassTint 玻璃卡三层同色叠加，卡片与底糊成
        // 一片、背景缩略图被玻璃提亮漂白，一并撤掉。
        ReaderSheetScaffold(
            title: "外观",
            palette: palette,
            showsHeader: showsHeader,
            actionTitle: "保存",
            action: { save(); dismiss() }
        ) {
            ReaderSheetSection(title: "快速排版", palette: palette) { quickLayout }
            ReaderSheetSection(title: "阅读背景", palette: palette) { backgroundPicker }
            // 1.9.100（第 15 条第一刀）：自定义主题单独放“我的主题”区，
            // 不进上面 19 套成品列表；只改阅读器，不改书架/我的页。
            // sheet / fileImporter / alert 挂在这一层：面板根上已有字体
            // 选择的 sheet 与 alert，同一层再挂一份会被顶掉。
            ReaderSheetSection(title: "我的主题", palette: palette) { myThemesSection }
                .sheet(isPresented: Binding(
                    get: { editingThemeID != nil },
                    set: { if !$0 { editingThemeID = nil } }
                )) {
                    if let editingThemeID {
                        CustomThemeEditorView(themeID: editingThemeID, themeRaw: $themeRaw)
                    }
                }
                .fileImporter(isPresented: $showThemeImport, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
                    switch result {
                    case .success(let urls):
                        guard let url = urls.first else { return }
                        let accessGranted = url.startAccessingSecurityScopedResource()
                        defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }
                        guard let data = try? Data(contentsOf: url) else {
                            themeImportError = "文件读不出来"
                            return
                        }
                        switch customThemes.importData(data) {
                        case .success(let theme):
                            // 导入后直接打开编辑器：看一眼名字和颜色，确认它进来了。
                            editingThemeID = theme.id
                        case .failure(let error):
                            themeImportError = error.localizedDescription
                        }
                    case .failure:
                        break // 用户取消，不提示。
                    }
                }
                .alert("导入主题失败", isPresented: Binding(
                    get: { themeImportError != nil },
                    set: { if !$0 { themeImportError = nil } }
                )) {
                    Button("好", role: .cancel) {}
                } message: {
                    Text(themeImportError ?? "")
                }
            ReaderSheetSection(title: "主题 CSS", palette: palette) {
                Button {
                    showCSSEditor = true
                } label: {
                    HStack {
                        Label("CSS 叠加层（正文/标题/热评/本章说）", systemImage: "curlybraces")
                        Spacer()
                        Text(themeOverlays.overlay(for: themeRaw).isEmpty ? "未启用" : "已启用")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                Text("叠加在当前主题之上，清空恢复底座；改色不重排，改字号/行距等几何会自动后台重排缓存章。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .sheet(isPresented: $showCSSEditor) {
                ReaderCSSEditorView(themeRaw: themeRaw)
            }
            ReaderSheetSection(title: "字体与文字", palette: palette) { textControls }
            if showsTypographyExtras {
                ReaderSheetSection(title: "标题", palette: palette) { titleControls }
                ReaderSheetSection(title: "简繁", palette: palette) { convertPicker }
                ReaderSheetSection(title: "阅读状态显示", palette: palette) { hudControls }
            }
            ReaderSheetSection(
                title: "段评气泡", palette: palette,
                footer: "样式/数字模式改变气泡尺寸，保存后当前章与已缓存章按新尺寸重排；只改颜色（跟随主题/热度换色）不重排，原地换色。"
            ) { bubbleControls }
            ReaderSheetSection(
                title: "热评卡", palette: palette,
                footer: "模板参数改变卡片尺寸，保存后按新尺寸重排；只改颜色不重排。导入/导出为胖虎自定 JSON，与孤岛模板不互通。"
            ) { hotTemplateControls }
            ReaderSheetSection(title: "加载动画", palette: palette) { loadingControls }
            ReaderSheetSection(title: "翻页动画", palette: palette) { turnPicker }
            ReaderSheetSection(title: "正文边距", palette: palette) { marginControls }
            ReaderSheetSection(title: "一键预设", palette: palette) { presets }
        }
        .onAppear {
            customFonts = CustomFontStore.customFonts()
            // 独立页工具栏「保存」走这里交出去的闭包（同步写回 + onApply）。
            saveAction.wrappedValue = { self.save() }
        }
        .onDisappear { saveAction.wrappedValue = nil }
        .sheet(isPresented: $showFontPicker) {
            MultiDocumentPicker(
                contentTypes: [.font, .item],
                onPick: { urls in
                    showFontPicker = false
                    importFonts(urls)
                },
                onCancel: { showFontPicker = false }
            )
        }
        .alert("导入字体失败", isPresented: Binding(
            get: { fontImportError != nil },
            set: { if !$0 { fontImportError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(fontImportError ?? "")
        }
    }

    /// 导入选中的字体文件：成功一个就切到它（立刻看得到效果），失败的
    /// 只记一条错误弹提示，不中断其他文件。
    private func importFonts(_ urls: [URL]) {
        var firstImported: String?
        var failures: [String] = []
        for url in urls {
            switch CustomFontStore.importFont(from: url) {
            case .success(let info):
                if firstImported == nil { firstImported = info.name }
            case .failure(let error):
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        customFonts = CustomFontStore.customFonts()
        if let firstImported { fontName = firstImported }
        if let firstFailure = failures.first {
            fontImportError = failures.count > 1
                ? firstFailure + "\n（另有 \(failures.count - 1) 个文件失败）"
                : firstFailure
        }
    }

    private var quickLayout: some View {
        VStack(spacing: 14) {
            HStack {
                Button { fontSize = max(10, fontSize - 1) } label: {
                    Image(systemName: "textformat.size.smaller")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 54, height: 54)
                        .background(palette.sheetFill, in: Circle())
                        .overlay(Circle().strokeBorder(palette.text.opacity(0.08), lineWidth: 1))
                }
                .buttonStyle(.plain)
                Spacer()
                VStack(spacing: 2) {
                    Text("字号").font(.caption2).foregroundStyle(palette.secondaryText)
                    Text("\(Int(fontSize))").font(.system(size: 23, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(palette.text)
                Spacer()
                Button { fontSize = min(40, fontSize + 1) } label: {
                    Image(systemName: "textformat.size.larger")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 54, height: 54)
                        .background(palette.sheetFill, in: Circle())
                        .overlay(Circle().strokeBorder(palette.text.opacity(0.08), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(palette.text)

            Divider().overlay(palette.text.opacity(0.08))

            HStack {
                Text("行距").font(.subheadline).foregroundStyle(palette.secondaryText)
                Spacer()
                HStack(spacing: 6) {
                    quickPreset("紧凑", value: 1.5)
                    quickPreset("标准", value: 1.9)
                    quickPreset("宽松", value: 2.2)
                }
            }

            Divider().overlay(palette.text.opacity(0.08))

            // 两端对齐在滚动与翻页模式下都生效（TH-M9，TH-H3 已修好渲染映射）：
            // 滚动模式用 UILabel 的 .justified，翻页模式走分页器的 alignment，
            // 不再禁用、文案也不再暗示只在翻页模式有效。
            Toggle(isOn: justified) {
                Text("两端对齐")
                    .font(.subheadline)
                    .foregroundStyle(palette.secondaryText)
            }
            // 开关 tint 走 scaffold 的 palette.accent，与设置面板一致。
        }
    }

    private func quickPreset(_ title: String, value: Double) -> some View {
        let active = abs(lineHeight - value) < 0.12
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) { lineHeight = value }
        } label: {
            // 阶段 B：选中态一律 accent 描边 + 勾，不用灰度差。
            HStack(spacing: 3) {
                if active {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                }
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(active ? palette.accent : palette.text)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(active ? palette.accent.opacity(0.12) : palette.sheetFill, in: Capsule())
            .overlay {
                Capsule().strokeBorder(
                    active ? palette.accent : palette.text.opacity(0.08),
                    lineWidth: active ? 1.5 : 1
                )
            }
        }
        .buttonStyle(.plain)
    }

    private var backgroundPicker: some View {
        VStack(spacing: 12) {
            // 阶段 B：缩略图 46×60、横向滚动出血到卡片边缘（负 padding
            // 抵掉卡片 16 内边距，内容再补 16 对齐），第 6 张完整可见、
            // 第 7 张露一截并在右缘渐隐，明确可滚，不再被卡片切半截。
            // 缩略图本体不叠玻璃/opacity（原整面玻璃 + 玻璃卡把山水等
            // 浅图提亮漂白），原图原色显示；选中态 accent 描边 + 勾徽标。
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(backgrounds) { theme in
                        let selected = themeRaw == theme.rawValue && !customBackground
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                themeRaw = theme.rawValue
                                customBackground = false
                            }
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(theme.background)
                                    // TH-L8：缩略图定宽，不再由布局推导；
                                    // 与正文同一拉伸策略：竖屏主题图拉伸满铺，
                                    // 山水与正文一样用 aspectFill 裁切（TH-H4/TH-H5 定策）。
                                    .frame(width: 46, height: 60)
                                    .overlay {
                                        if let imageName = theme.backgroundImage {
                                            if theme == .landscape {
                                                Image(imageName)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(width: 46, height: 60)
                                                    .clipped()
                                            } else {
                                                Image(imageName)
                                                    .resizable()
                                                    .frame(width: 46, height: 60)
                                            }
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(
                                                selected ? palette.accent : palette.text.opacity(0.14),
                                                lineWidth: selected ? 2 : 1
                                            )
                                    }
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(palette.onAccent)
                                        .frame(width: 18, height: 18)
                                        .background(palette.accent, in: Circle())
                                        .padding(4)
                                }
                                Text(theme.name)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .foregroundStyle(theme.text)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(theme.background.opacity(0.78), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                                    .padding(4)
                            }
                            .frame(width: 46, height: 60)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 16)
                // 尾部留 28：滚到底时右缘渐隐只盖留白，不糊最后一张。
                .padding(.trailing, 28)
                .padding(.vertical, 2)
            }
            .padding(.horizontal, -16)
            // 右缘不再叠渐隐层：渐隐硬边会在最后一张缩略图上留一条竖杠。

            // 自定义格与上传/移除按钮同高同皮（sheetFill 底 + 描边），
            // 同一视觉层级；无图时不再整格 opacity 变灰像禁用态，
            // 只禁点按（allowsHitTesting），样子保持正常。
            HStack(spacing: 10) {
                Button {
                    customBackground = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        if let image = customBackgrounds.image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 62, height: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.sheetFill)
                                .frame(width: 62, height: 46)
                                .overlay {
                                    Image(systemName: "photo")
                                        .foregroundStyle(palette.secondaryText)
                                }
                        }
                        if customBackground {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(palette.onAccent)
                                .frame(width: 18, height: 18)
                                .background(palette.accent, in: Circle())
                                .padding(4)
                        }
                        Text("自定义")
                            .font(.caption2)
                            .foregroundStyle(palette.text)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(palette.sheetFill.opacity(0.85), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .padding(4)
                    }
                    .frame(width: 62, height: 46)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                customBackground ? palette.accent : palette.text.opacity(0.14),
                                lineWidth: customBackground ? 2 : 1
                            )
                    }
                }
                .buttonStyle(.plain)
                // 无图时禁点按（TH-M4）：没上传过图点它会亮起选中态、实际仍显示主题背景，
                // 且错误状态会持久化；上传请走旁边的「从相册上传」。
                .allowsHitTesting(customBackgrounds.image != nil)

                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label("从相册上传", systemImage: "photo.badge.plus")
                        .font(.caption)
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 14)
                        .frame(height: 46)
                        .background(palette.sheetFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.text.opacity(0.14), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                // customBackground 为真但无图，是修前误点占位留下的脏状态，也允许移除以清除。
                if customBackgrounds.image != nil || customBackground {
                    Button(role: .destructive) {
                        customBackgrounds.remove()
                        customBackground = false
                    } label: {
                        Text("移除")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 14)
                            .frame(height: 46)
                            .background(palette.sheetFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(palette.text.opacity(0.14), lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                // 读图失败（loadTransferable 为空）或存图失败（save 返回 false）都提示，
                // 不再静默丢图（TH-M5）。
                var ok = false
                if let data = try? await item.loadTransferable(type: Data.self) {
                    ok = customBackgrounds.save(data)
                }
                if ok {
                    // 只改 customBackground，不改 themeRaw（TH-M2），原主题得以保留。
                    customBackground = true
                } else {
                    backgroundError = true
                }
                photoItem = nil
            }
        }
        .alert("背景更换失败，请重试", isPresented: $backgroundError) {
            Button("好", role: .cancel) {}
        }
    }

    /// 1.9.100：“我的主题”区——复制 / 应用 / 编辑 / 删除 / 导入都在这里；
    /// 导出在编辑器里（按单个主题出文件）。
    private var myThemesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if customThemes.themes.isEmpty {
                Text("还没有自定义主题：从成品主题复制一套，就能逐项改颜色。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            } else {
                ForEach(customThemes.themes) { theme in
                    customThemeRow(theme)
                }
            }
            HStack(spacing: 10) {
                Menu {
                    ForEach(backgrounds) { source in
                        Button("复制「\(source.name)」") {
                            let created = customThemes.duplicate(source)
                            editingThemeID = created.id
                        }
                    }
                } label: {
                    Label("从成品主题复制", systemImage: "plus.square.on.square")
                        .font(.subheadline)
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(palette.sheetFill, in: Capsule())
                        .overlay { Capsule().strokeBorder(palette.text.opacity(0.14), lineWidth: 1) }
                }
                Button {
                    showThemeImport = true
                } label: {
                    Label("导入…", systemImage: "square.and.arrow.down")
                        .font(.subheadline)
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(palette.sheetFill, in: Capsule())
                        .overlay { Capsule().strokeBorder(palette.text.opacity(0.14), lineWidth: 1) }
                }
            }
        }
        // 删除确认挂在这一层：与 section 层的导入失败 alert 不在同一 view，
        // 同一 view 挂两个 alert 只有后挂的生效。
        .alert("删除这个主题？", isPresented: Binding(
            get: { themeToDelete != nil },
            set: { if !$0 { themeToDelete = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let theme = themeToDelete {
                    deleteCustomTheme(theme)
                }
                themeToDelete = nil
            }
            Button("取消", role: .cancel) { themeToDelete = nil }
        } message: {
            Text("删除后，正在用这个主题的地方会回到它复制来源的成品主题。")
        }
    }

    private func customThemeRow(_ theme: CustomReaderTheme) -> some View {
        let isActive = themeRaw == CustomReaderThemeStore.themeRaw(for: theme.id)
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.backgroundColor)
                    .frame(width: 34, height: 34)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.text.opacity(0.14)))
                Text("文")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.textColor)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    themeRaw = CustomReaderThemeStore.themeRaw(for: theme.id)
                    customBackground = false
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(theme.name)
                        .font(.subheadline)
                        .foregroundStyle(palette.text)
                    Text("来自「\(ReaderTheme(rawValue: theme.sourceTheme)?.name ?? "成品主题")」\(isActive ? " · 使用中" : "")")
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            if isActive {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.accent)
            }
            Button("编辑") { editingThemeID = theme.id }
                .font(.subheadline)
            Button(role: .destructive) { themeToDelete = theme } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.sheetFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isActive ? palette.accent : palette.text.opacity(0.08),
                    lineWidth: isActive ? 1.5 : 1
                )
        }
    }

    /// 删自定义主题：正用着它时先把 themeRaw 切回来源成品主题
    ///（来源没了才回落淡紫），不留指向已删主题的脏 themeRaw。
    private func deleteCustomTheme(_ theme: CustomReaderTheme) {
        if themeRaw == CustomReaderThemeStore.themeRaw(for: theme.id) {
            themeRaw = ReaderTheme(rawValue: theme.sourceTheme)?.rawValue ?? ReaderTheme.lilac.rawValue
        }
        if editingThemeID == theme.id { editingThemeID = nil }
        customThemes.delete(id: theme.id)
    }

    private var textControls: some View {
        VStack(spacing: 18) {
            if showsTypographyExtras {
                HStack {
                    Text("字体")
                    Spacer()
                    Picker("字体", selection: $fontName) {
                        Text("系统默认").tag("")
                        Text("宋体").tag("Songti SC")
                        Text("楷体").tag("Kaiti SC")
                        Text("苹方").tag("PingFang SC")
                        ForEach(availableSystemFonts, id: \.name) { font in
                            Text(font.title).tag(font.name)
                        }
                        ForEach(customFonts, id: \.name) { font in
                            Text(font.display).tag(font.name)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
                // 1.9.97：导入字体文件（第 16 条）——ttf / otf / ttc，
                // 导进来立刻切到它；删掉正用的字体时换回宋体。
                HStack {
                    Text("导入字体")
                    Spacer()
                    Button("选择文件…") { showFontPicker = true }
                        .font(.subheadline)
                }
                .foregroundStyle(palette.secondaryText)
                ForEach(customFonts, id: \.name) { font in
                    HStack {
                        Text(font.display).font(.subheadline)
                        Spacer()
                        Button(role: .destructive) {
                            CustomFontStore.deleteFont(named: font.name)
                            if fontName == font.name { fontName = "Songti SC" }
                            customFonts = CustomFontStore.customFonts()
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            sliderRow("字号", value: $fontSize, range: 10...40, display: "\(Int(fontSize))")
            sliderRow("字间距", value: $letterSpacing, range: 0...2, display: String(format: "%.2f", letterSpacing))
            sliderRow("行间距", value: Binding(
                get: { max(0, fontSize * (lineHeight - 1)) },
                set: { lineHeight = 1 + $0 / max(1, fontSize) }
            ), range: 0...30, display: "\(Int(fontSize * max(0, lineHeight - 1)))")
            sliderRow("段距", value: Binding(
                get: { paragraphSpacing * 2 },
                set: { paragraphSpacing = $0 / 2 }
            ), range: 0...4, display: String(format: "%.1f", paragraphSpacing * 2))
            HStack {
                Text("首行缩进").font(.subheadline).foregroundStyle(palette.secondaryText)
                Spacer()
                Text("\(Int(firstLineIndent)) 字").font(.caption).foregroundStyle(palette.secondaryText)
            }
            Slider(value: $firstLineIndent, in: 0...2, step: 1)
                .tint(palette.accent)
        }
    }

    private var titleControls: some View {
        VStack(spacing: 8) {
            HStack {
                Text("标题字号倍数")
                Spacer()
                Text(String(format: "%.2f×", titleScale)).foregroundStyle(palette.secondaryText)
            }
            .font(.subheadline)
            Slider(value: $titleScale, in: 1.0...1.8, step: 0.05)
                .tint(palette.accent)

            Divider().overlay(palette.text.opacity(0.08))

            // 1.9.129：章节名显示开关与位置（1.9.95 恢复）——第 1 页大标题、
            // 其他页小章节名；关掉则只剩返回箭头，位置三档与页码 HUD 一致。
            Toggle("章节名显示", isOn: $showChapterHUD)
                .font(.subheadline)
            Picker("章节名位置", selection: $chapterHUDAlign) {
                Text("左").tag("leading")
                Text("中").tag("center")
                Text("右").tag("trailing")
            }
            .pickerStyle(.segmented)
            .disabled(!showChapterHUD)
        }
    }

    private var convertPicker: some View {
        Picker("简繁", selection: $convertMode) {
            Text("不转换").tag("")
            Text("繁體").tag("tw")
            Text("简体").tag("cn")
        }
        .pickerStyle(.segmented)
    }

    // 1.9.129：章节名开关与位置已恢复，放在上面「标题」区（titleControls）；
    // 这里只留页码与百分比 HUD。
    private var hudControls: some View {
        VStack(spacing: 12) {
            Toggle("显示本章页码", isOn: $showPageHUD)
            Picker("页码位置", selection: $pageHUDAlign) {
                Text("左").tag("leading")
                Text("中").tag("center")
                Text("右").tag("trailing")
            }
            .pickerStyle(.segmented)
            .disabled(!showPageHUD)

            Toggle("显示全书百分比", isOn: $showPercentHUD)
            Picker("百分比位置", selection: $percentHUDAlign) {
                Text("左").tag("leading")
                Text("中").tag("center")
                Text("右").tag("trailing")
            }
            .pickerStyle(.segmented)
            .disabled(!showPercentHUD)
        }
        .font(.subheadline)
    }

    /// 1.9.95（第 9 条）：加载动画可配——样式/大小/速度；默认脉冲、
    /// 1 倍大小、1 倍速度，就是原来的紫色三点脉冲。大小与速度只影响
    /// 脉冲本身，不参与排版，不触发重排。
    private var loadingControls: some View {
        VStack(spacing: 12) {
            Picker("样式", selection: $loadingStyle) {
                Text("三点脉冲").tag("pulse")
                Text("不显示").tag("none")
            }
            .pickerStyle(.segmented)
            sliderRow("大小", value: $loadingSize, range: 0.5...2, display: String(format: "×%.1f", loadingSize))
            sliderRow("速度", value: $loadingSpeed, range: 0.25...3, display: String(format: "×%.2f", loadingSpeed))
        }
        .font(.subheadline)
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, display: String) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).font(.subheadline).foregroundStyle(palette.secondaryText)
                Spacer()
                Text(display).font(.caption).foregroundStyle(palette.secondaryText).monospacedDigit()
            }
            Slider(value: value, in: range)
                .tint(palette.accent)
        }
    }

    private var turnPicker: some View {
        VStack(spacing: 12) {
            // 1.9.101：九种方式一排六个太挤，改三列网格（3×3）。
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(turnModes, id: \.id) { mode in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { turnMode = mode.id }
                    } label: {
                        // 阶段 B：选中态 accent 描边 + 勾，不用灰度差。
                        VStack(spacing: 6) {
                            Image(systemName: mode.icon).font(.system(size: 19, weight: .medium))
                            Text(mode.title).font(.system(size: 10))
                        }
                        .foregroundStyle(turnMode == mode.id ? palette.accent : palette.secondaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 58)
                        .background(
                            turnMode == mode.id ? palette.accent.opacity(0.12) : palette.sheetFill,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    turnMode == mode.id ? palette.accent : palette.text.opacity(0.08),
                                    lineWidth: turnMode == mode.id ? 1.5 : 1
                                )
                        }
                        .overlay(alignment: .topTrailing) {
                            if turnMode == mode.id {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(palette.onAccent)
                                    .frame(width: 16, height: 16)
                                    .background(palette.accent, in: Circle())
                                    .padding(5)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(turnModeHint)
                .font(.caption2)
                .foregroundStyle(palette.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 翻页方式提示：vertical 用上下滑，滚动是连续滚动，其余按整屏翻页。
    private var turnModeHint: String {
        switch turnMode {
        case "vertical":
            return "当前模式按整屏翻页；上下滑动或点击左右三分之一区域翻页，点击中间区域打开菜单。"
        case "scroll":
            return "当前模式为连续滚动；上下滑动浏览，点击左右三分之一区域跳到上一章/下一章，点击中间区域打开菜单。"
        default:
            return "当前模式按整屏翻页；左右滑动或点击左右三分之一区域翻页，点击中间区域打开菜单。"
        }
    }

    private var marginControls: some View {
        VStack(spacing: 18) {
            sliderRow("左边距", value: $leftPadding, range: 0...100, display: "\(Int(leftPadding))")
            sliderRow("右边距", value: $rightPadding, range: 0...100, display: "\(Int(rightPadding))")
            sliderRow("上边距", value: $topPadding, range: 0...100, display: "\(Int(topPadding))")
            sliderRow("下边距", value: $bottomPadding, range: 0...100, display: "\(Int(bottomPadding))")
        }
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: 10) {
            presetButton("紧凑排版") {
                fontSize = 17
                lineHeight = 1.6
                paragraphSpacing = 0.55
                firstLineIndent = 2
                letterSpacing = 0
            }
            presetButton("标准排版") {
                fontSize = 19
                lineHeight = 1.9
                paragraphSpacing = 0.85
                firstLineIndent = 2
                letterSpacing = 0
            }
            presetButton("大字排版") {
                fontSize = 23
                lineHeight = 2.1
                paragraphSpacing = 1.0
                firstLineIndent = 2
                letterSpacing = 0.2
            }
            // TH-L14：只重置外观类值，不动屏幕设置（方向/亮度/常亮在「设置」里），
            // 所以文案改为“恢复默认外观”，不再让人以为恢复全部；执行后关闭面板。
            Button("恢复默认外观", role: .destructive) {
                fontSize = 19
                lineHeight = 1.9
                paragraphSpacing = 0.85
                firstLineIndent = 2
                letterSpacing = 0
                leftPadding = 8
                rightPadding = 8
                topPadding = 0
                bottomPadding = 0
                titleScale = 1.3
                fontName = "Songti SC"
                textAlignment = "leading"
                themeRaw = "lilac"
                turnMode = "curl"
                convertMode = ""
                showPageHUD = true
                pageHUDAlign = "leading"
                showPercentHUD = true
                percentHUDAlign = "trailing"
                showChapterHUD = true
                chapterHUDAlign = "leading"
                loadingStyle = "pulse"
                loadingSize = 1
                loadingSpeed = 1
                customBackground = false
                save()
                dismiss()
            }
            .font(.subheadline)
            .foregroundStyle(.red)
            .padding(.top, 4)
            .opacity(showsTypographyExtras ? 1 : 0)
            .disabled(!showsTypographyExtras)
        }
    }

    private func presetButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2)
            }
            .font(.subheadline)
            .foregroundStyle(palette.text)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 菜单落位：段评气泡 / 热评卡

    private var draftBubbleConfig: BubbleStyleConfig {
        BubbleStyleConfig(
            style: bubbleStyle, numberMode: bubbleNumberMode,
            heatMode: bubbleHeatMode, heatThreshold: bubbleHeatThreshold,
            followTheme: bubbleFollowTheme)
    }

    private var bubbleControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("预览")
                    .foregroundStyle(palette.secondaryText)
                DpBubbleLabel(count: 8, palette: palette, config: draftBubbleConfig)
                DpBubbleLabel(count: 88, palette: palette, config: draftBubbleConfig)
                DpBubbleLabel(count: 8888, palette: palette, config: draftBubbleConfig)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("样式")
                Picker("样式", selection: $bubbleStyle) {
                    ForEach(BubbleStyleConfig.styleOptions, id: \.id) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("数字显示")
                Picker("数字显示", selection: $bubbleNumberMode) {
                    ForEach(BubbleStyleConfig.numberModeOptions, id: \.id) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("热度阈值")
                Picker("热度阈值", selection: $bubbleHeatMode) {
                    ForEach(BubbleStyleConfig.heatModeOptions, id: \.id) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                if bubbleHeatMode != "off" {
                    Stepper("达到 \(bubbleHeatThreshold) 条时\(bubbleHeatMode == "color" ? "换色" : "换样式")",
                            value: $bubbleHeatThreshold, in: 10...500, step: 10)
                }
            }
            Toggle("颜色跟随主题", isOn: $bubbleFollowTheme)
        }
        .font(.subheadline)
    }

    /// 改任一模板参数即转为自定模板（预设值物化进草稿再改）。
    private func hotTemplateBinding<Value>(
        _ keyPath: WritableKeyPath<HotCardTemplate, Value>
    ) -> Binding<Value> {
        Binding(
            get: { hotTemplate[keyPath: keyPath] },
            set: { newValue in
                hotTemplate[keyPath: keyPath] = newValue
                hotPreset = "custom"
                if hotTemplate.name == "默认" || HotCardTemplateStore.presets.contains(where: { $0.template.name == hotTemplate.name }) {
                    hotTemplate.name = "自定"
                }
            }
        )
    }

    private func hotColorBinding(
        _ keyPath: WritableKeyPath<HotCardTemplate, String>, fallback: Color
    ) -> Binding<Color> {
        Binding(
            get: { Color(hex: hotTemplate[keyPath: keyPath]) ?? fallback },
            set: { newValue in
                hotTemplate[keyPath: keyPath] = newValue.hexString
                hotPreset = "custom"
            }
        )
    }

    private var hotTemplateControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 预览：按草稿模板画一张热评卡样子
            HStack(alignment: .center, spacing: 8) {
                if hotTemplate.showAvatar {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .frame(width: 24, height: 24)
                        .foregroundStyle(palette.text.opacity(0.3))
                }
                if hotTemplate.showLabel, !hotTemplate.label.isEmpty {
                    Text(hotTemplate.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.accent.opacity(0.16), in: Capsule())
                }
                if hotTemplate.showUser {
                    Text("书友")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                }
                Text("这一段写得真好，伏笔回收了。")
                    .font(.callout)
                    .foregroundStyle(hotTemplate.textColor(palette: palette))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, hotTemplate.paddingH)
            .padding(.vertical, hotTemplate.paddingV)
            .background(
                hotTemplate.backgroundColor(palette: palette),
                in: RoundedRectangle(cornerRadius: hotTemplate.cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: hotTemplate.cornerRadius, style: .continuous)
                    .strokeBorder(hotTemplate.borderColor(palette: palette),
                                  lineWidth: hotTemplate.borderWidth)
            )

            VStack(alignment: .leading, spacing: 8) {
                Text("模板")
                Picker("模板", selection: Binding(
                    get: { hotPreset },
                    set: { newValue in
                        hotPreset = newValue
                        if let preset = HotCardTemplateStore.presets.first(where: { $0.id == newValue }) {
                            hotTemplate = preset.template
                        }
                    }
                )) {
                    ForEach(HotCardTemplateStore.presets, id: \.id) { preset in
                        Text(preset.template.name).tag(preset.id)
                    }
                    Text("自定").tag("custom")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            HStack {
                Text("标签文字")
                Spacer()
                TextField("热评", text: hotTemplateBinding(\.label))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    .disabled(!hotTemplate.showLabel)
            }
            Toggle("显示头像", isOn: hotTemplateBinding(\.showAvatar))
            Toggle("显示标签", isOn: hotTemplateBinding(\.showLabel))
            Toggle("显示用户名", isOn: hotTemplateBinding(\.showUser))

            VStack(alignment: .leading, spacing: 6) {
                Text("圆角 \(Int(hotTemplate.cornerRadius))")
                Slider(value: hotTemplateBinding(\.cornerRadius), in: 0...32, step: 1)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("边框 \(String(format: "%.1f", hotTemplate.borderWidth))")
                Slider(value: hotTemplateBinding(\.borderWidth), in: 0...4, step: 0.5)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("左右内边距 \(Int(hotTemplate.paddingH))")
                Slider(value: hotTemplateBinding(\.paddingH), in: 4...28, step: 1)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("上下内边距 \(Int(hotTemplate.paddingV))")
                Slider(value: hotTemplateBinding(\.paddingV), in: 2...24, step: 1)
            }

            Toggle("背景跟随主题", isOn: Binding(
                get: { hotTemplate.backgroundHex.isEmpty },
                set: { follow in
                    hotTemplate.backgroundHex = follow ? "" : palette.hotCardFill.hexString
                    hotPreset = "custom"
                }
            ))
            if !hotTemplate.backgroundHex.isEmpty {
                ColorPicker("背景颜色",
                            selection: hotColorBinding(\.backgroundHex, fallback: palette.hotCardFill),
                            supportsOpacity: false)
            }
            Toggle("文字跟随主题", isOn: Binding(
                get: { hotTemplate.textHex.isEmpty },
                set: { follow in
                    hotTemplate.textHex = follow ? "" : palette.text.hexString
                    hotPreset = "custom"
                }
            ))
            if !hotTemplate.textHex.isEmpty {
                ColorPicker("文字颜色",
                            selection: hotColorBinding(\.textHex, fallback: palette.text),
                            supportsOpacity: false)
            }
            Toggle("边框跟随主题", isOn: Binding(
                get: { hotTemplate.borderHex.isEmpty },
                set: { follow in
                    hotTemplate.borderHex = follow ? "" : palette.accent.hexString
                    hotPreset = "custom"
                }
            ))
            if !hotTemplate.borderHex.isEmpty {
                ColorPicker("边框颜色",
                            selection: hotColorBinding(\.borderHex, fallback: palette.accent),
                            supportsOpacity: false)
            }

            HStack(spacing: 12) {
                Button {
                    showHotTemplateImport = true
                } label: {
                    Label("导入模板", systemImage: "square.and.arrow.down")
                }
                if let hotTemplateExportURL {
                    ShareLink(item: hotTemplateExportURL) {
                        Label("导出模板", systemImage: "square.and.arrow.up")
                    }
                }
                Spacer()
            }
            .font(.subheadline)
        }
        .font(.subheadline)
        .task(id: hotTemplate) {
            // 草稿每次改动重出一份导出文件，分享出去的永远是当前值。
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("panghu-hot-template.json")
            if let data = hotTemplate.exportData(),
               (try? data.write(to: url, options: .atomic)) != nil {
                hotTemplateExportURL = url
            } else {
                hotTemplateExportURL = nil
            }
        }
        .fileImporter(isPresented: $showHotTemplateImport,
                      allowedContentTypes: [.json],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let accessGranted = url.startAccessingSecurityScopedResource()
                defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    hotTemplateImportError = "文件读不出来"
                    return
                }
                switch HotCardTemplate.importData(data) {
                case .success(let template):
                    hotTemplate = template
                    hotPreset = "custom"
                case .failure(let error):
                    hotTemplateImportError = error.localizedDescription
                }
            case .failure:
                break // 用户取消，不提示。
            }
        }
        .alert("导入模板失败", isPresented: Binding(
            get: { hotTemplateImportError != nil },
            set: { if !$0 { hotTemplateImportError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(hotTemplateImportError ?? "")
        }
    }

}


/// 阅读页「设置」：屏幕行为等非阅读界面样式的内容。
struct ReaderScreenPanel: View {
    @Binding var screenOrientation: String
    @Binding var keepScreenAwake: Bool
    @Binding var hideHomeIndicator: Bool
    @Binding var hideStatusBar: Bool
    @Binding var showBrightnessControl: Bool
    @Binding var followSystemBrightness: Bool
    @Binding var brightness: Double
    let onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    /// 1.9.133（第 12 条）：设置页底色跟当前阅读主题走（与外观面板同款），
    /// 只读 reader.theme，不改它。
    @AppStorage("reader.theme") private var screenThemeRaw = ReaderSettingsDefaults.themeRaw
    /// 当前阅读主题的调色板（底色 sheetFill 用）。
    private var palette: ReaderPalette {
        panghuPalette(forThemeRaw: screenThemeRaw, customThemes: CustomReaderThemeStore.shared)
    }
    @AppStorage("reader.preloadCount") private var preloadCount = ReaderSettingsDefaults.preloadCount
    /// 1.9.114：预载触发阈值——读到本章该比例时触发预载管线补位，
    /// 默认 75%，50% / 75% / 90% 三档；与 ReaderView 同一设置项
    ///（reader.preloadThreshold）。
    @AppStorage("reader.preloadThreshold") private var preloadThreshold = ReaderSettingsDefaults.preloadThreshold
    /// 1.9.95（第 10 条）：底部菜单可配——与 ReaderView 的底栏同一组
    /// 设置项（reader.menu.*），默认全开；进度显示 book 全书 / chapter 本章 / hidden 隐藏。
    @AppStorage("reader.menu.prevChapter") private var menuShowPrevChapter = ReaderSettingsDefaults.menuShowPrevChapter
    @AppStorage("reader.menu.toc") private var menuShowTOC = ReaderSettingsDefaults.menuShowTOC
    @AppStorage("reader.menu.appearance") private var menuShowAppearance = ReaderSettingsDefaults.menuShowAppearance
    @AppStorage("reader.menu.settings") private var menuShowSettings = ReaderSettingsDefaults.menuShowSettings
    @AppStorage("reader.menu.nextChapter") private var menuShowNextChapter = ReaderSettingsDefaults.menuShowNextChapter
    @AppStorage("reader.menu.progressMode") private var menuProgressMode = ReaderSettingsDefaults.menuProgressMode
    /// 评论交付总开关：默认开=整章等齐一次上屏（冷章上限
    /// 5 秒）；关=正文先上屏、评论齐了只重排一次。
    /// 总开关只管「等不等齐」，不管拉不拉：拉取/显示/等待的组别
    /// 由下面四个独立开关决定，关掉的组即使总开关开也不等它。
    @AppStorage("reader.commentsWaitAll") private var commentsWaitAll = ReaderSettingsDefaults.commentsWaitAll
    /// 四组互动独立开关（孤岛四组口径，默认全开）：关=该组不拉、
    /// 不显示、不等待。ReaderView 集成方读这四个键门控各组的
    /// 拉取/显示/等待，与 commentsWaitAll 总开关叠加：
    /// 总开关开时只等仍开着的组齐，四组全关则无评论可等、正文直接显示。
    @AppStorage("reader.interaction.markers") private var interactionMarkers = ReaderSettingsDefaults.interactionMarkers
    @AppStorage("reader.interaction.hot") private var interactionHot = ReaderSettingsDefaults.interactionHot
    @AppStorage("reader.interaction.chapter") private var interactionChapter = ReaderSettingsDefaults.interactionChapter
    @AppStorage("reader.interaction.author") private var interactionAuthor = ReaderSettingsDefaults.interactionAuthor
    /// 二期 无缝接章/保留已读：与 ReaderView 同 key，默认开。
    @AppStorage("reader.seamless") private var seamlessReading = ReaderSettingsDefaults.seamlessReading
    @AppStorage("reader.keepReadSections") private var keepReadSections = ReaderSettingsDefaults.keepReadSections
    /// 菜单落位（操作）：与 ReaderView / ReaderSheets 同 key。
    @AppStorage("reader.tap.leftAction") private var tapLeftAction = ReaderSettingsDefaults.tapLeftAction
    @AppStorage("reader.tap.centerAction") private var tapCenterAction = ReaderSettingsDefaults.tapCenterAction
    @AppStorage("reader.tap.rightAction") private var tapRightAction = ReaderSettingsDefaults.tapRightAction
    @AppStorage("reader.gesture.swipeUpExit") private var swipeUpExit = ReaderSettingsDefaults.swipeUpExit
    @AppStorage("reader.panel.heightMode") private var panelHeightMode = ReaderSettingsDefaults.panelHeightMode
    @AppStorage("reader.panel.swipeLeftCloseComments") private var swipeLeftCloseComments = ReaderSettingsDefaults.panelSwipeLeftCloseComments
    /// 独立页（我的→阅读设置）传 false，标题走导航栏。
    var showsHeader = true

    var body: some View {
        // 阶段 B：弃系统 Form（白卡 + 黑开关，与外观两套皮），改与
        // 外观面板共用 ReaderSheetScaffold + ReaderSheetSection 卡片：
        // sheetFill 底、artFill 卡、accent 胶囊「完成」、开关/滑杆/
        // 分段控件 tint 统一 palette.accent、Dynamic Type 上限 xxxLarge。
        // 所有绑定与 AppStorage key 不变，只换容器与行排版。
        ReaderSheetScaffold(
            title: "设置",
            palette: palette,
            showsHeader: showsHeader,
            actionTitle: "完成",
            action: { onApply(); dismiss() }
        ) {
            ReaderSheetSection(
                title: "屏幕",
                palette: palette,
                footer: "屏幕方向、小横条与状态栏只在本阅读界面生效；打开「显示亮度调节」后可在阅读时拖左侧亮度条。"
            ) {
                VStack(spacing: 14) {
                    HStack {
                        Text("屏幕方向")
                        Spacer()
                        Picker("屏幕方向", selection: $screenOrientation) {
                            ForEach(ReaderOrientation.allCases) { option in
                                Text(option.title).tag(option.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }

                    Toggle("阅读时不自动锁屏", isOn: $keepScreenAwake)
                    Toggle("阅读时隐藏小横条", isOn: $hideHomeIndicator)
                    Toggle("隐藏状态栏", isOn: $hideStatusBar)
                    Toggle("显示亮度调节", isOn: $showBrightnessControl)
                    Toggle("跟随系统亮度", isOn: $followSystemBrightness)
                        .disabled(!showBrightnessControl)

                    if showBrightnessControl, !followSystemBrightness {
                        HStack(spacing: 10) {
                            Image(systemName: "sun.min")
                            Slider(value: $brightness, in: 0.05...1)
                            Image(systemName: "sun.max.fill")
                        }
                        .foregroundStyle(palette.secondaryText)
                    }
                }
                .font(.subheadline)
            }

            ReaderSheetSection(title: "预加载", palette: palette) {
                VStack(alignment: .leading, spacing: 14) {
                    // 预载口径与实际封顶一致：日常向后最多 2 章
                    // （下一章优先），另加上一章常驻；手动
                    // 「缓存后 20 章」不受此封顶。
                    DragStepperRow(title: "自动预加载后", value: preloadCount, valueSuffix: " 章") { steps in
                        preloadCount = min(ReaderDeliveryDefaults.preloadCountCap,
                                           max(0, preloadCount + steps))
                    }
                    Text(preloadCount == 0 ? "已关闭自动预加载（上下章仍按需装配）" : "向后预加载 \(preloadCount) 章整包（正文+段评+热评+本章说+排版），并额外常驻上一章；读到 75% 前备齐下一章")
                        .font(.footnote)
                        .foregroundStyle(palette.secondaryText)
                    // 1.9.114：预载触发阈值——读到本章该比例时触发预载
                    // 管线补位；只影响触发时机，不影响预载章数和顺序；
                    // 开章预载与「缓存后 20 章」不受阈值影响。
                    VStack(alignment: .leading, spacing: 8) {
                        Text("读到本章多少时开始预载")
                        Picker("读到本章多少时开始预载", selection: $preloadThreshold) {
                            Text("50%").tag(0.5)
                            Text("75%").tag(0.75)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .disabled(preloadCount == 0)
                        .onAppear {
                            // 存量 90%/超封顶值回写到实际执行值，
                            // 文案与行为一致（最迟 75% 备齐下一章）。
                            if preloadThreshold > ReaderDeliveryDefaults.preloadThresholdCap {
                                preloadThreshold = ReaderDeliveryDefaults.preloadThresholdCap
                            }
                            if preloadCount > ReaderDeliveryDefaults.preloadCountCap {
                                preloadCount = ReaderDeliveryDefaults.preloadCountCap
                            }
                        }
                    }
                    HStack {
                        Text("段评")
                        Spacer()
                        Text("预加载标记与本章说")
                            .foregroundStyle(palette.secondaryText)
                    }
                }
                .font(.subheadline)
            }

            ReaderSheetSection(
                title: "评论",
                palette: palette,
                footer: "「评论齐了再显示」默认开：冷章正文与仍开着的评论组并行等齐一次上屏、只分页一次，单项失败留空不拖其他组，冷章绝对上限 5 秒超时正文先上、缺组后台补齐只重排一次（补齐上限 5 秒、慢组留空），正常等齐上屏后不再重排；已缓存章零等待同帧显示、后台刷新。关=正文先上屏，评论齐了只重排一次。下面四组各自独立：关掉的组不拉、不显示、也不等待（关气泡开热评时只取段评标记作热评入参，不拉气泡展示数据）；作者说后端暂无接口，开关保留但不发请求、不显示。"
            ) {
                VStack(spacing: 14) {
                    Toggle("评论齐了再显示", isOn: $commentsWaitAll)
                    Toggle("段评气泡", isOn: $interactionMarkers)
                    Toggle("神评热评", isOn: $interactionHot)
                    Toggle("本章说", isOn: $interactionChapter)
                    Toggle("作者说（后端暂无接口）", isOn: $interactionAuthor)
                }
                .font(.subheadline)
            }


            ReaderSheetSection(
                title: "无缝接章",
                palette: palette,
                footer: "滚动模式下章节首尾相接不断流，下一章提前装配好直接续读；保留已读时读过的章节留在流里可回滚回看。关无缝接章回退逐章换章；分页模式暂不受影响。"
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle("无缝接章", isOn: $seamlessReading)
                    Toggle("保留已读章节", isOn: $keepReadSections)
                        .disabled(!seamlessReading)
                }
                .font(.subheadline)
            }

            ReaderSheetSection(
                title: "操作",
                palette: palette,
                footer: "点击区域仍分左/中/右三区（30/40/30），点中段评气泡永远先开段评。上滑退出仅在分页模式生效（滚动浏览与上下翻页时上滑是翻页/浏览，不退出），退出走封面缩回动画。面板高度决定目录/外观/设置/评论等面板打开时落在哪档；左滑关评论面板只作用于段评/热评/本章说。"
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    tapActionRow("点击左侧", selection: $tapLeftAction)
                    tapActionRow("点击中间", selection: $tapCenterAction)
                    tapActionRow("点击右侧", selection: $tapRightAction)
                    Toggle("上滑退出阅读", isOn: $swipeUpExit)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("面板打开高度")
                        Picker("面板打开高度", selection: $panelHeightMode) {
                            Text("中").tag("medium")
                            Text("大").tag("large")
                            Text("记住上次").tag("remember")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    Toggle("左滑关闭评论面板", isOn: $swipeLeftCloseComments)
                }
                .font(.subheadline)
            }

            ReaderSheetSection(
                title: "底部菜单",
                palette: palette,
                footer: "底栏按钮可单独隐藏；「外观」「设置」都隐藏后，可从顶栏 ··· 菜单里再打开。"
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle("上一章", isOn: $menuShowPrevChapter)
                    Toggle("目录", isOn: $menuShowTOC)
                    Toggle("外观", isOn: $menuShowAppearance)
                    Toggle("设置", isOn: $menuShowSettings)
                    Toggle("下一章", isOn: $menuShowNextChapter)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("进度显示")
                        Picker("进度显示", selection: $menuProgressMode) {
                            Text("全书").tag("book")
                            Text("本章").tag("chapter")
                            Text("隐藏").tag("hidden")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                }
                .font(.subheadline)
            }

            ReaderSheetSection(palette: palette) {
                Text("字号、行距、段距、字体、标题、背景、翻页动画、正文边距、简繁和 HUD 都在「外观」中调整。")
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    private func tapActionRow(_ title: String, selection: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: selection) {
                Text("上一页").tag("prev")
                Text("下一页").tag("next")
                Text("菜单").tag("menu")
                Text("无").tag("none")
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }
}

/// 阅读设置独立页（菜单落位）：复用 ReaderScreenPanel 同一份 AppStorage，
/// 供「我的」页设置搜索直达（点击区域/上滑退出/面板高度等）。
struct ReaderSettingsPage: View {
    @AppStorage("reader.screen.orientation") private var screenOrientation = ReaderSettingsDefaults.screenOrientationRaw
    @AppStorage("reader.screen.keepAwake") private var keepScreenAwake = ReaderSettingsDefaults.screenKeepAwake
    @AppStorage("reader.screen.hideHomeIndicator") private var hideHomeIndicator = ReaderSettingsDefaults.screenHideHomeIndicator
    @AppStorage("reader.screen.hideStatusBar") private var hideStatusBar = ReaderSettingsDefaults.screenHideStatusBar
    @AppStorage("reader.screen.showBrightness") private var showBrightnessControl = ReaderSettingsDefaults.screenShowBrightnessControl
    @AppStorage("reader.screen.followSystemBrightness") private var followSystemBrightness = ReaderSettingsDefaults.screenFollowSystemBrightness
    @AppStorage("reader.screen.brightness") private var readerBrightness = ReaderSettingsDefaults.readerBrightness

    var body: some View {
        ReaderScreenPanel(
            screenOrientation: $screenOrientation,
            keepScreenAwake: $keepScreenAwake,
            hideHomeIndicator: $hideHomeIndicator,
            hideStatusBar: $hideStatusBar,
            showBrightnessControl: $showBrightnessControl,
            followSystemBrightness: $followSystemBrightness,
            brightness: $readerBrightness,
            onApply: {},
            showsHeader: false
        )
        .navigationTitle("阅读设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 1.9.100（第 15 条第一刀）：自定义主题编辑器——改名 + 六个颜色 +
/// 深色开关 + 导出 / 删除。改颜色实时写回 store，阅读器当场换色
///（palette.signature 变了就重排）；字号/行距/字体不在这里，复用外观面板现有设置。
/// 1.9.110：internal，供 App 外观主题管理页（AppThemePickerView）复用。
struct CustomThemeEditorView: View {
    let themeID: String
    @Binding var themeRaw: String

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = CustomReaderThemeStore.shared
    @State private var nameDraft = ""
    @State private var exportURL: URL?
    @State private var showDeleteConfirm = false

    private var theme: CustomReaderTheme? { store.theme(id: themeID) }

    var body: some View {
        NavigationStack {
            if let theme {
                Form {
                    Section {
                        TextField("主题名字", text: $nameDraft, onCommit: {
                            store.rename(id: themeID, to: nameDraft)
                        })
                        .onAppear { if nameDraft.isEmpty { nameDraft = theme.name } }
                        .onDisappear { store.rename(id: themeID, to: nameDraft) }
                        Toggle("深色主题", isOn: Binding(
                            get: { theme.isDark },
                            set: { newValue in
                                var updated = theme
                                updated.isDark = newValue
                                store.update(updated)
                            }
                        ))
                    } header: {
                        Text("名字")
                    } footer: {
                        Text("深色决定夜间配色档：浅色字、玻璃不透明度与强调色明暗都按它走。")
                    }

                    Section {
                        colorPicker("正文颜色", hex: \.text, color: \.textColor)
                        colorPicker("标题颜色", hex: \.title, color: \.titleColor)
                        colorPicker("背景颜色", hex: \.background, color: \.backgroundColor)
                        colorPicker("热评卡颜色", hex: \.hotCard, color: \.hotCardColor)
                        colorPicker("段评气泡颜色", hex: \.bubble, color: \.bubbleColor)
                        colorPicker("页脚 / 进度颜色", hex: \.footer, color: \.footerColor)
                    } header: {
                        Text("颜色")
                    } footer: {
                        Text("只改阅读器里的这六处；字号、行距、字体在外观面板里改。背景图主题没有纹理，背景颜色就是纯色底。")
                    }

                    Section {
                        if let exportURL {
                            ShareLink(item: exportURL) {
                                Label("导出主题文件", systemImage: "square.and.arrow.up")
                            }
                        }
                        Text("导出成 .panghu-theme.json，别人导入后直接出现在“我的主题”里。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } header: {
                        Text("导出")
                    }

                    Section {
                        Button("删除这个主题", role: .destructive) {
                            showDeleteConfirm = true
                        }
                    }
                }
                .navigationTitle("编辑主题")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
                .task(id: theme) {
                    // 主题每次改动都重新出一份导出文件，分享出去的永远是最新值。
                    exportURL = store.exportFile(for: theme)
                }
                .alert("删除这个主题？", isPresented: $showDeleteConfirm) {
                    Button("删除", role: .destructive) {
                        if themeRaw == CustomReaderThemeStore.themeRaw(for: theme.id) {
                            themeRaw = ReaderTheme(rawValue: theme.sourceTheme)?.rawValue
                                ?? ReaderTheme.lilac.rawValue
                        }
                        store.delete(id: theme.id)
                        dismiss()
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("删除后，正在用这个主题的地方会回到它复制来源的成品主题。")
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "paintpalette")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("这个主题已被删除")
                        .font(.headline)
                    Button("关闭") { dismiss() }
                        .buttonStyle(.bordered)
                }
                .navigationTitle("编辑主题")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func colorPicker(
        _ title: String,
        hex: WritableKeyPath<CustomReaderTheme, String>,
        color: KeyPath<CustomReaderTheme, Color>
    ) -> some View {
        ColorPicker(title, selection: Binding(
            get: { theme?[keyPath: color] ?? .clear },
            set: { newValue in
                guard var updated = theme else { return }
                updated[keyPath: hex] = newValue.hexString
                store.update(updated)
            }
        ), supportsOpacity: false)
    }
}

/// 阅读外观独立页（1.9.129）：复用 ReaderDisplayPanel，绑定同一份 AppStorage，
/// 供我的页（MeView，显示 Section 主题条目正下方）使用。
/// 1.9.133（第 2 条）：面板内是真草稿——改了先不生效，点导航栏「保存」
/// 才写盘；内容区自绘 header 藏掉，标题进导航栏箭头行居中。
/// 在阅读器外改完，下次进阅读器即生效，onApply 是 {}，不需要重排当前阅读器。
/// 注意：这里的 themeRaw 仍是阅读器的 reader.theme，不与 App 主题
/// （app.theme）串；App 主题只在 AppThemePickerView 里改。
struct ReaderAppearancePage: View {
    @Environment(\.dismiss) private var dismiss
    /// 面板出现时交出来的 save 闭包（见 ReaderDisplayPanel.saveAction），
    /// 工具栏「保存」点它写盘，再 dismiss。
    @State private var panelSave: (() -> Void)?
    @AppStorage("reader.fontSize") private var fontSize = ReaderSettingsDefaults.fontSize
    @AppStorage("reader.lineHeight") private var lineHeight = ReaderSettingsDefaults.lineHeight
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = ReaderSettingsDefaults.paragraphSpacing
    @AppStorage("reader.letterSpacing") private var letterSpacing = ReaderSettingsDefaults.letterSpacing
    @AppStorage("reader.firstLineIndent") private var firstLineIndent = ReaderSettingsDefaults.firstLineIndent
    @AppStorage("reader.textAlignment") private var textAlignment = ReaderSettingsDefaults.textAlignment
    @AppStorage("reader.theme") private var themeRaw = ReaderSettingsDefaults.themeRaw
    @AppStorage("reader.turnMode") private var turnMode = ReaderSettingsDefaults.turnMode
    @AppStorage("reader.leftPadding") private var leftPadding = ReaderSettingsDefaults.leftPadding
    @AppStorage("reader.rightPadding") private var rightPadding = ReaderSettingsDefaults.rightPadding
    @AppStorage("reader.topPadding") private var topPadding = ReaderSettingsDefaults.topPadding
    @AppStorage("reader.bottomPadding") private var bottomPadding = ReaderSettingsDefaults.bottomPadding
    @AppStorage("reader.titleScale") private var titleScale = ReaderSettingsDefaults.titleScale
    @AppStorage("reader.fontName") private var fontName = ReaderSettingsDefaults.fontName
    @AppStorage("reader.convert") private var convertMode = ReaderSettingsDefaults.convertMode
    @AppStorage("reader.showPageHUD") private var showPageHUD = ReaderSettingsDefaults.showPageHUD
    @AppStorage("reader.pageHUDAlign") private var pageHUDAlign = ReaderSettingsDefaults.pageHUDAlign
    @AppStorage("reader.showPercentHUD") private var showPercentHUD = ReaderSettingsDefaults.showPercentHUD
    @AppStorage("reader.percentHUDAlign") private var percentHUDAlign = ReaderSettingsDefaults.percentHUDAlign
    /// 1.9.129：章节名 HUD 开关与位置（1.9.95 恢复），与 ReaderView 同一份 key。
    @AppStorage("reader.showChapterHUD") private var showChapterHUD = ReaderSettingsDefaults.showChapterHUD
    @AppStorage("reader.chapterHUDAlign") private var chapterHUDAlign = ReaderSettingsDefaults.chapterHUDAlign
    @AppStorage("reader.loadingStyle") private var loadingStyle = ReaderSettingsDefaults.loadingStyle
    @AppStorage("reader.loadingSize") private var loadingSize = ReaderSettingsDefaults.loadingSize
    @AppStorage("reader.loadingSpeed") private var loadingSpeed = ReaderSettingsDefaults.loadingSpeed

    var body: some View {
        ReaderDisplayPanel(
            fontSize: $fontSize,
            lineHeight: $lineHeight,
            paragraphSpacing: $paragraphSpacing,
            letterSpacing: $letterSpacing,
            firstLineIndent: $firstLineIndent,
            textAlignment: $textAlignment,
            themeRaw: $themeRaw,
            turnMode: $turnMode,
            leftPadding: $leftPadding,
            rightPadding: $rightPadding,
            topPadding: $topPadding,
            bottomPadding: $bottomPadding,
            titleScale: $titleScale,
            fontName: $fontName,
            convertMode: $convertMode,
            showPageHUD: $showPageHUD,
            pageHUDAlign: $pageHUDAlign,
            showPercentHUD: $showPercentHUD,
            percentHUDAlign: $percentHUDAlign,
            showChapterHUD: $showChapterHUD,
            chapterHUDAlign: $chapterHUDAlign,
            loadingStyle: $loadingStyle,
            loadingSize: $loadingSize,
            loadingSpeed: $loadingSpeed,
            onApply: {},
            showsHeader: false,
            saveAction: $panelSave
        )
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("保存") {
                    panelSave?()
                    dismiss()
                }
            }
        }
    }
}
