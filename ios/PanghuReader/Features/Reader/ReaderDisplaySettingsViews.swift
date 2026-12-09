import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 阅读页「外观」：所有会改变阅读界面显示的内容都集中在这里。
struct ReaderDisplayPanel: View {
    @Binding var fontSize: Double
    @Binding var lineHeight: Double
    @Binding var paragraphSpacing: Double
    @Binding var letterSpacing: Double
    @Binding var firstLineIndent: Double
    @Binding var textAlignment: String
    @Binding var themeRaw: String
    @Binding var turnMode: String
    @Binding var leftPadding: Double
    @Binding var rightPadding: Double
    @Binding var topPadding: Double
    @Binding var bottomPadding: Double
    @Binding var titleScale: Double
    @Binding var fontName: String
    @Binding var convertMode: String
    @Binding var showPageHUD: Bool
    @Binding var pageHUDAlign: String
    @Binding var showPercentHUD: Bool
    @Binding var percentHUDAlign: String
    @Binding var loadingStyle: String
    @Binding var loadingSize: Double
    @Binding var loadingSpeed: Double
    let onApply: () -> Void
    var showsTypographyExtras = true

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var customBackgrounds = ReaderBackgroundStore.shared
    @AppStorage("reader.customBackground") private var customBackground = false
    @State private var photoItem: PhotosPickerItem?
    /// 自定义背景上传失败时弹提示（TH-M5）。
    @State private var backgroundError = false
    /// 1.9.97：用户导入的字体（第 16 条），打开面板时读一遍目录。
    @State private var customFonts: [CustomFontStore.FontInfo] = []
    @State private var showFontPicker = false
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

    private let backgrounds: [ReaderTheme] = [.paper, .paper1, .paper2, .mist, .leaf, .white, .green, .gray, .lilac, .dark, .parchment, .flax, .landscape, .inkwash, .blackboard, .kraft, .jade, .linen, .plum]
    private let turnModes: [(id: String, title: String, icon: String)] = [
        ("cover", "覆盖", "rectangle.on.rectangle"),
        ("slide", "滑动", "rectangle.portrait.and.arrow.forward"),
        ("fade", "淡入", "rectangle.dashed"),
        ("curl", "仿真", "book.pages"),
        ("scroll", "滚动", "arrow.up.and.down"),
        ("none", "无动", "rectangle"),
    ]

    private var justified: Binding<Bool> {
        Binding(
            get: { textAlignment == "justify" },
            set: { textAlignment = $0 ? "justify" : "leading" }
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(.clear)
                .glassEffect(.regular, in: .rect(cornerRadius: 0))
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    section("快速排版") { quickLayout }
                    section("阅读背景") { backgroundPicker }
                    section("字体与文字") { textControls }
                    if showsTypographyExtras {
                        section("标题") { titleControls }
                        section("简繁") { convertPicker }
                        section("阅读状态显示") { hudControls }
                    }
                    section("加载动画") { loadingControls }
                    section("翻页动画") { turnPicker }
                    section("正文边距") { marginControls }
                    section("一键预设") { presets }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 34)
            }
        }
        .onAppear { customFonts = CustomFontStore.customFonts() }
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

    private var header: some View {
        ZStack {
            Text("外观")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
            HStack {
                Spacer()
                Button("完成") { onApply(); dismiss() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
        }
        .padding(.top, 18)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            content()
                .padding(16)
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
        }
    }

    private var quickLayout: some View {
        VStack(spacing: 14) {
            HStack {
                Button { fontSize = max(10, fontSize - 1) } label: {
                    Image(systemName: "textformat.size.smaller")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 54, height: 54)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                Spacer()
                VStack(spacing: 2) {
                    Text("字号").font(.caption2).foregroundStyle(.secondary)
                    Text("\(Int(fontSize))").font(.system(size: 23, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(.primary)
                Spacer()
                Button { fontSize = min(40, fontSize + 1) } label: {
                    Image(systemName: "textformat.size.larger")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 54, height: 54)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(.primary)

            Divider().overlay(Color.primary.opacity(0.08))

            HStack {
                Text("行距").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 6) {
                    quickPreset("紧凑", value: 1.5)
                    quickPreset("标准", value: 1.9)
                    quickPreset("宽松", value: 2.2)
                }
            }

            Divider().overlay(Color.primary.opacity(0.08))

            // 两端对齐在滚动与翻页模式下都生效（TH-M9，TH-H3 已修好渲染映射）：
            // 滚动模式用 UILabel 的 .justified，翻页模式走分页器的 alignment，
            // 不再禁用、文案也不再暗示只在翻页模式有效。
            Toggle(isOn: justified) {
                Text("两端对齐")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .tint(Color(red: 0.32, green: 0.78, blue: 0.38))
        }
    }

    private func quickPreset(_ title: String, value: Double) -> some View {
        let active = abs(lineHeight - value) < 0.12
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) { lineHeight = value }
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var backgroundPicker: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(backgrounds) { theme in
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                themeRaw = theme.rawValue
                                customBackground = false
                            }
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(theme.background)
                                    // TH-L8：缩略图定宽 52×68，不再由布局推导；
                                    // 与正文同一拉伸策略：竖屏主题图拉伸满铺，
                                    // 山水与正文一样用 aspectFill 裁切（TH-H4/TH-H5 定策）。
                                    .frame(width: 52, height: 68)
                                    .overlay {
                                        if let imageName = theme.backgroundImage {
                                            if theme == .landscape {
                                                Image(imageName)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(width: 52, height: 68)
                                                    .clipped()
                                            } else {
                                                Image(imageName)
                                                    .resizable()
                                                    .frame(width: 52, height: 68)
                                            }
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10)))
                                if themeRaw == theme.rawValue {
                                    Image(systemName: "checkmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(theme.text)
                                        .padding(6)
                                }
                                Text(theme.name)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .foregroundStyle(theme.text)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                    .padding(6)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    customBackground = true
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        if let image = customBackgrounds.image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 62, height: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        } else {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.primary.opacity(0.06))
                                .frame(width: 62, height: 46)
                                .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                        }
                        Text("自定义")
                            .font(.system(size: 9))
                            .foregroundStyle(.primary)
                            .padding(4)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(customBackground ? Color.accentColor : Color.clear, lineWidth: 2))
                }
                .buttonStyle(.plain)
                // 无图时禁用（TH-M4）：没上传过图点它会亮起选中态、实际仍显示主题背景，
                // 且错误状态会持久化；上传请走旁边的「从相册上传」。
                .disabled(customBackgrounds.image == nil)
                .opacity(customBackgrounds.image == nil ? 0.55 : 1)

                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label("从相册上传", systemImage: "photo.badge.plus")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                // customBackground 为真但无图，是修前误点占位留下的脏状态，也允许移除以清除。
                if customBackgrounds.image != nil || customBackground {
                    Button("移除", role: .destructive) {
                        customBackgrounds.remove()
                        customBackground = false
                    }
                    .font(.caption)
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
                .foregroundStyle(.secondary)
                // 1.9.97：导入字体文件（第 16 条）——ttf / otf / ttc，
                // 导进来立刻切到它；删掉正用的字体时换回宋体。
                HStack {
                    Text("导入字体")
                    Spacer()
                    Button("选择文件…") { showFontPicker = true }
                        .font(.subheadline)
                }
                .foregroundStyle(.secondary)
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
                Text("首行缩进").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(firstLineIndent)) 字").font(.caption).foregroundStyle(.secondary)
            }
            Slider(value: $firstLineIndent, in: 0...2, step: 1)
                .tint(.accentColor)
        }
    }

    private var titleControls: some View {
        VStack(spacing: 8) {
            HStack {
                Text("标题字号倍数")
                Spacer()
                Text(String(format: "%.2f×", titleScale)).foregroundStyle(.secondary)
            }
            .font(.subheadline)
            Slider(value: $titleScale, in: 1.0...1.8, step: 0.05)
                .tint(.accentColor)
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

    // 1.9.96：标题进正文流，浮层章节名开关与位置选择已删（标题在正文流里，
    // 顶栏也有小字章节名）；这里只留页码与百分比 HUD。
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
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text(display).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range)
                .tint(.accentColor)
        }
    }

    private var turnPicker: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                ForEach(turnModes, id: \.id) { mode in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { turnMode = mode.id }
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: mode.icon).font(.system(size: 19, weight: .medium))
                            Text(mode.title).font(.system(size: 10))
                        }
                        .foregroundStyle(turnMode == mode.id ? Color.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 58)
                        .background(turnMode == mode.id ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("当前模式按整屏翻页；左右滑动或点击左右三分之一区域翻页，点击中间区域打开菜单。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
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
                loadingStyle = "pulse"
                loadingSize = 1
                loadingSpeed = 1
                customBackground = false
                onApply()
                dismiss()
            }
            .font(.subheadline)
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
            .foregroundStyle(.primary)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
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
    @AppStorage("reader.preloadCount") private var preloadCount = 5
    /// 1.9.95（第 10 条）：底部菜单可配——与 ReaderView 的底栏同一组
    /// 设置项（reader.menu.*），默认全开；进度显示 book 全书 / chapter 本章 / hidden 隐藏。
    @AppStorage("reader.menu.prevChapter") private var menuShowPrevChapter = true
    @AppStorage("reader.menu.toc") private var menuShowTOC = true
    @AppStorage("reader.menu.appearance") private var menuShowAppearance = true
    @AppStorage("reader.menu.settings") private var menuShowSettings = true
    @AppStorage("reader.menu.nextChapter") private var menuShowNextChapter = true
    @AppStorage("reader.menu.progressMode") private var menuProgressMode = "book"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("屏幕方向", selection: $screenOrientation) {
                        ForEach(ReaderOrientation.allCases) { option in
                            Text(option.title).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.menu)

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
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("屏幕")
                } footer: {
                    Text("屏幕方向、小横条与状态栏只在本阅读界面生效；打开「显示亮度调节」后可在阅读时拖左侧亮度条。")
                }

                Section {
                    // TH-L13：预加载数在这里可直接调，与“我的—网络缓存”
                    // 用同一设置项（reader.preloadCount，0...20）。
                    Stepper(value: $preloadCount, in: 0...20) {
                        Text("自动预加载后 \(preloadCount) 章")
                    }
                    Text(preloadCount == 0 ? "已关闭自动预加载" : "网络与本地小说都会向后预加载 \(preloadCount) 章，并额外预加载上一章")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    LabeledContent("段评", value: "预加载标记与本章说")
                } header: {
                    Text("预加载")
                }

                Section {
                    Toggle("上一章", isOn: $menuShowPrevChapter)
                    Toggle("目录", isOn: $menuShowTOC)
                    Toggle("外观", isOn: $menuShowAppearance)
                    Toggle("设置", isOn: $menuShowSettings)
                    Toggle("下一章", isOn: $menuShowNextChapter)
                    Picker("进度显示", selection: $menuProgressMode) {
                        Text("全书").tag("book")
                        Text("本章").tag("chapter")
                        Text("隐藏").tag("hidden")
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("底部菜单")
                } footer: {
                    Text("底栏按钮可单独隐藏；「外观」「设置」都隐藏后，可从顶栏 ··· 菜单里再打开。")
                }

                Section {
                    Text("字号、行距、段距、字体、标题、背景、翻页动画、正文边距、简繁和 HUD 都在「外观」中调整。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        onApply()
                        dismiss()
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .listRowBackground(Color.clear)
            .toolbarBackground(.hidden, for: .navigationBar)
            .background(Color.clear)
            .background {
                Rectangle()
                    .fill(.clear)
                    .glassEffect(.regular, in: .rect(cornerRadius: 0))
                    .ignoresSafeArea()
            }
        }
    }
}
