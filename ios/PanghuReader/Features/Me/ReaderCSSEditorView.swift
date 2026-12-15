import SwiftUI
import UniformTypeIdentifiers

/// 四期 CSS 编辑器 + 五期区域/高级面（胖虎皮）：每区域编辑 + 日/夜切换 + 示例填入
/// （非空先确认）+ 错误/警告提示 + 测试文本预览 + 清空/恢复。
/// CSS 是可选叠加层：清空即回到 19 主题/精选背景/自定义主题底座；
/// 解析出错只提示并回退底座，绝不白屏。底栏与三点菜单不动，
/// 入口在外观主题页与阅读器外观面板。
struct ReaderCSSEditorView: View {
    /// 正在编辑的主题（成品 rawValue 或 custom:<id>）。
    let themeRaw: String
    var themeName: String = ""

    /// 五期语法速记（独立常量，避免正文大表达式类型检查超时）。
    private static let syntaxHelp = "::match(/正则/flags) { color:…; text-background:…; font-weight: bold; } 片段高亮（字号跟正文）\n::before/::after { content: \"文字\" / url(asset:名称) / url(data:…) / url(https:…) }\ncontent: \"替换文字\" 段落/标题/标签替换，{{text}} 为原文\n:regex(/正则/)、:if(count>=100)、:js(ctx.count>10) 条件\n@js { return { hot: ctx.count>=500 } } 后 js(hot ? '#e5484d' : '#333')\ncolor: http(\"https://…\", 300) 联网样式（ttl 秒，首次空、到数刷新）\n-cay-bubble: url(asset:bubble.svg) 图片气泡，SVG 可用 {{count}}/{{color}}\n分区域：.menu .item、.header .title 后代选择器（祖先写本区名或本区子选择器），[part=item] 按子选择器条件，ctx.region/ctx.part 为当前区域/子选择器"
    @ObservedObject private var overlays = ReaderThemeOverlayStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var appPalette
    @State private var region: ReaderCSSRegion = .content
    @State private var night = false
    @State private var draft = ""
    @State private var confirmSample = false
    @State private var confirmClear = false
    @State private var confirmRestore = false
    @State private var exportURL: URL?
    @State private var showImport = false
    @State private var importNote: String?
    @State private var importError: String?

    private var overlay: ReaderThemeOverlay { overlays.overlay(for: themeRaw) }
    private var sheet: ReaderCSSSheet {
        ReaderCSSSheet.parse(draft, region: region)
    }
    /// 未接线子选择器警告：选择器末段类名不在本区注册表、
    /// 也不是整体别名（card/main/body/本区名）时提示，
    /// 写了不生效不再静默。
    private var unwiredWarnings: [String] {
        let known = Set(region.partNames)
            .union(["card", "main", "body", region.rawValue])
        var found: [String] = []
        for rule in sheet.rules {
            for selector in rule.selectors {
                let last = selector
                    .split(whereSeparator: { $0 == " " || $0 == ">" })
                    .last.map(String.init) ?? selector
                var rest = Substring(last)
                while let dot = rest.firstIndex(of: ".") {
                    let name = rest[rest.index(after: dot)...]
                        .prefix(while: {
                            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
                        })
                    if !name.isEmpty, !known.contains(String(name)),
                       !found.contains(String(name)) {
                        found.append(String(name))
                    }
                    rest = rest[rest.index(after: dot)...]
                }
            }
        }
        return found.map { ".\($0) 在本区未接线，写了不生效" }
    }
    private var previewStyle: ReaderCSSStyle {
        sheet.resolve(part: nil,
                      context: ReaderCSSContext(
                          text: overlays.testBody, count: 520, index: 0, total: 3,
                          dark: night,
                          width: Double(UIScreen.main.bounds.width),
                          height: Double(UIScreen.main.bounds.height),
                          pageMode: UserDefaults.standard.string(
                              forKey: "reader.turnMode") ?? "curl",
                          region: region.rawValue, part: ""),
                      baseFontSize: 19)
    }

    var body: some View {
        NavigationStack {
            List {
                regionSection
                previewSection
                editorSection
                syntaxSection
                packSection
            }
            .appThemedList(palette: appPalette)
            .navigationTitle("主题 CSS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { save(); dismiss() }
                }
            }
            .onAppear { loadDraft() }
            .onChange(of: region) { _, _ in loadDraft() }
            .onChange(of: night) { _, _ in loadDraft() }
            .confirmationDialog("覆盖当前 CSS？", isPresented: $confirmSample,
                                titleVisibility: .visible) {
                Button("填入示例并覆盖", role: .destructive) { draft = region.sample }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("清空这一区 CSS？", isPresented: $confirmClear,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    draft = ""
                    save()
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("清空全部区域日夜 CSS？", isPresented: $confirmRestore,
                                titleVisibility: .visible) {
                Button("恢复默认", role: .destructive) {
                    var next = overlay
                    next.dayCSS = [:]
                    next.nightCSS = [:]
                    next.separateNight = false
                    overlays.update(next, for: themeRaw)
                    draft = ""
                    exportURL = nil
                }
                Button("取消", role: .cancel) {}
            }
            .fileImporter(isPresented: $showImport,
                          allowedContentTypes: [.json, .data],
                          allowsMultipleSelection: false) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    importError = "文件读不出来"
                    return
                }
                switch ReaderThemePack.importData(data) {
                case .success(let imported):
                    importNote = imported.note.isEmpty
                        ? "主题包已导入，切换到该主题即可生效。"
                        : imported.note
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .alert("导入完成", isPresented: Binding(
                get: { importNote != nil },
                set: { if !$0 { importNote = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(importNote ?? "")
            }
            .alert("导入失败", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
        }
    }

    @ViewBuilder private var regionSection: some View {
    Section {
        // 五期区域增至 11 个（阅读四区 + 书架/详情/发现/
        // 菜单/顶栏/底栏/评论），分段放不下改菜单选择。
        Picker("区域", selection: $region) {
            ForEach(ReaderCSSRegion.allCases) { item in
                Text(item.displayName).tag(item)
            }
        }
        .pickerStyle(.menu)
        // 优化4：当前区子选择器与上下文键（注册表只读展示，
        // 与实际接线一致；分区域写法见语法速记）。
        VStack(alignment: .leading, spacing: 2) {
            Text("子选择器：" + region.parts.map {
                ".\($0.name) \($0.displayName)"
            }.joined(separator: " · "))
            Text("上下文键：" + region.contextKeys.joined(separator: " / "))
            Text("分区域写法：.\(region.rawValue) .子选择器、[part=子选择器名]、ctx.region / ctx.part")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        Picker("日夜", selection: $night) {
            Text("日间").tag(false)
            Text("夜间").tag(true)
        }
        .pickerStyle(.segmented)
        Toggle("夜间单独样式", isOn: Binding(
            get: { overlay.separateNight },
            set: { value in
                var next = overlay
                next.separateNight = value
                overlays.update(next, for: themeRaw)
            }))
        Toggle("绑定应用与阅读主题", isOn: Binding(
            get: { overlay.bound },
            set: { value in
                var next = overlay
                next.bound = value
                overlays.update(next, for: themeRaw)
                if value {
                    overlays.syncBinding(changedTo: themeRaw, isAppSide: false)
                }
            }))
    } header: {
        Text(themeName.isEmpty ? "CSS 叠加层" : "「\(themeName)」CSS 叠加层")
    } footer: {
        Text("CSS 叠加在成品/自定义主题之上，清空即恢复底座；夜间单独样式开时夜间用夜间 CSS，关时用日间 CSS 里的 @dark 块。绑定后应用与阅读主题切换同步。")
    }
    .listRowBackground(appPalette.cardFill)
    }

    @ViewBuilder private var previewSection: some View {
    Section("预览（测试文本）") {
        TextField("测试标题", text: $overlays.testTitle)
            .font(.headline)
            .onSubmit { overlays.saveTestText() }
        Text(previewAttributed)
            .lineSpacing(previewLineSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(previewStyle.swiftUIColor("background-color")
                        ?? Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 10))
        TextField("测试正文", text: $overlays.testBody, axis: .vertical)
            .font(.caption)
            .lineLimit(2...4)
            .onSubmit { overlays.saveTestText() }
    }
    .listRowBackground(appPalette.cardFill)
    }

    @ViewBuilder private var editorSection: some View {
    Section("\(region.displayName) CSS\(night ? "（夜间）" : "")") {
        TextEditor(text: $draft)
            .font(.system(size: 13, design: .monospaced))
            .frame(minHeight: 180)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
        ForEach(sheet.errors, id: \.self) { error in
            Label(error, systemImage: "xmark.octagon.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
        ForEach(sheet.warnings, id: \.self) { warning in
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        ForEach(unwiredWarnings, id: \.self) { warning in
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        if !sheet.scripts.isEmpty {
            Label("@js 脚本块 \(sheet.scripts.count) 个（沙箱求值，失败回退底座）",
                  systemImage: "curlybraces")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if sheet.errors.isEmpty && sheet.warnings.isEmpty && unwiredWarnings.isEmpty && !draft.isEmpty {
            Label("解析通过", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        }
        HStack(spacing: 10) {
            Button("保存") { save() }
                .buttonStyle(.borderedProminent)
            Button("填入示例") {
                if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draft = region.sample
                } else {
                    confirmSample = true
                }
            }
            .buttonStyle(.bordered)
            Button("清空", role: .destructive) { confirmClear = true }
                .buttonStyle(.bordered)
        }
    }
    .listRowBackground(appPalette.cardFill)
    }

    @ViewBuilder private var syntaxSection: some View {
    Section("五期语法速记") {
        Text(Self.syntaxHelp)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
    .listRowBackground(appPalette.cardFill)
    }

    @ViewBuilder private var packSection: some View {
    Section {
        // 主题包
        if let exportURL {
            ShareLink(item: exportURL) {
                Label("导出主题包", systemImage: "square.and.arrow.up")
            }
        } else {
            Button {
                exportURL = ReaderThemePack.exportFile(
                    themeRaw: themeRaw,
                    name: themeName.isEmpty ? "胖虎主题" : themeName)
            } label: {
                Label("生成主题包", systemImage: "shippingbox")
            }
        }
        Button {
            showImport = true
        } label: {
            Label("导入主题包…", systemImage: "square.and.arrow.down")
        }
        Button("恢复默认（清空全部 CSS）", role: .destructive) {
            confirmRestore = true
        }
    } header: {
        Text("主题包")
    } footer: {
        Text("胖虎主题包含含六色/成品底座、日夜 CSS、引用素材与字体、自定义背景原图；导入孤岛 .cay 只映射文档明示的阅读区 CSS 子集，布局/Dock 等未覆盖字段会提示忽略，不保证完整互通。")
    }
    .listRowBackground(appPalette.cardFill)
    }


    /// 预览富文本：content 替换、::before/::after、::match 高亮
    /// 与阅读器同口径（载荷挂在 previewStyle 里）。
    private var previewAttributed: AttributedString {
        let size = previewFontSize
        let font = UIFont.systemFont(ofSize: size)
        let color = previewStyle.color("color") ?? .label
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color,
        ]
        let output = NSMutableAttributedString()
        let before = previewStyle.beforeStyle
        if !before.contentParts.isEmpty && !before.isHidden {
            output.append(ReaderCSSAttributed.attributedContent(
                parts: before.contentParts, style: before,
                baseAttributes: attrs, baseFont: font, count: 520))
        }
        if !previewStyle.contentParts.isEmpty {
            output.append(ReaderCSSAttributed.attributedContent(
                parts: previewStyle.contentParts, style: previewStyle,
                baseAttributes: attrs, baseFont: font, count: 520))
        } else {
            let text = region == .title ? overlays.testTitle : overlays.testBody
            let start = output.length
            output.append(NSAttributedString(string: text, attributes: attrs))
            ReaderCSSAttributed.applyMatch(
                previewStyle.matchRules, to: output,
                range: NSRange(location: start,
                               length: output.length - start),
                baseFont: font)
        }
        let after = previewStyle.afterStyle
        if !after.contentParts.isEmpty && !after.isHidden {
            output.append(ReaderCSSAttributed.attributedContent(
                parts: after.contentParts, style: after,
                baseAttributes: attrs, baseFont: font, count: 520))
        }
        return AttributedString(output)
    }

    private var previewFontSize: CGFloat {
        let size = previewStyle.length("font-size", baseFontSize: 19,
                                       viewport: UIScreen.main.bounds.size) ?? 19
        return CGFloat(min(48, max(8, size)))
    }

    private var previewLineSpacing: CGFloat {
        guard let value = previewStyle["line-height"], let multiple = Double(value)
        else { return 6 }
        return max(0, previewFontSize * CGFloat(multiple - 1))
    }

    private func loadDraft() {
        let map = night ? overlay.nightCSS : overlay.dayCSS
        draft = map[region.rawValue] ?? ""
        exportURL = nil
    }

    private func save() {
        overlays.setCSS(draft, region: region, night: night, for: themeRaw)
        overlays.saveTestText()
        exportURL = nil
    }
}
