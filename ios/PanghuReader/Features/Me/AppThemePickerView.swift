import SwiftUI
import UniformTypeIdentifiers

/// 外观主题管理页（1.9.110，第 15 条后半；1.9.129 与阅读器解耦）：
/// 19 套成品 + 我的主题，App 只读 app.theme——只管书架、发现、我的、
/// 设置、播放页等 App 页面，不包括阅读器（阅读器自己读 reader.theme）。
/// 深色主题把 App 页面切到深色；夜间模式见下面的“夜间模式”区。
/// 入口：我的页「显示」区。
/// 复制 / 编辑 / 删除 / 导入与阅读器外观面板的“我的主题”区同款
///（CustomThemeEditorView 直接复用，编辑器里带导出；导入导出走
/// 1.9.100 的 panghu-theme JSON 格式，不另起一套）。
/// 自定义背景图只影响阅读器，这里选主题会关掉它（与阅读器面板同口径）。
struct AppThemePickerView: View {
    @AppStorage("app.theme") private var themeRaw = ReaderTheme.lilac.rawValue
    @AppStorage("app.appearance") private var appearance = "system"
    @AppStorage("app.nightModeForReader") private var nightModeForReader = false
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("reader.customBackground") private var customBackground = false
    @StateObject private var customThemes = CustomReaderThemeStore.shared
    @Environment(\.appPalette) private var palette
    @State private var editingThemeID: String?
    @State private var themeToDelete: CustomReaderTheme?
    @State private var showThemeImport = false
    @State private var showCSSEditor = false
    @ObservedObject private var themeOverlays = ReaderThemeOverlayStore.shared
    @State private var themeImportError: String?

    private let themes = ReaderTheme.allCases

    /// 夜间是否正作用在 App 页面上：dark 档恒生效；system 档跟系统深色走。
    /// 生效时成品主题网格置灰禁用，app.theme 选中值保留，关夜间即恢复。
    private var isNightActive: Bool {
        appearance == "dark" || (appearance == "system" && colorScheme == .dark)
    }

    var body: some View {
        List {
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 12)], spacing: 14) {
                    ForEach(themes) { theme in
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                themeRaw = theme.rawValue
                                customBackground = false
                                themeOverlays.syncBinding(changedTo: theme.rawValue, isAppSide: true)
                            }
                        } label: {
                            VStack(spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(theme.background)
                                        .frame(height: 64)
                                        .overlay {
                                            if let imageName = theme.backgroundImage {
                                                Image(imageName)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(height: 64)
                                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            }
                                        }
                                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10)))
                                    if themeRaw == theme.rawValue {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(theme.text)
                                            .padding(6)
                                    }
                                }
                                HStack(spacing: 3) {
                                    Text(theme.name)
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                    if theme.isDark {
                                        Image(systemName: "moon.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
                .disabled(isNightActive)
            } header: {
                Text("成品主题")
            } footer: {
                if isNightActive {
                    Text("夜间模式生效中，App 页面用夜间黑背景；关掉夜间模式后恢复你选的主题。")
                }
            }
            .listRowBackground(palette.cardFill)

            // 1.9.133：夜间模式恢复三档（跟随系统 / 白天 / 夜间）：
            // 夜间生效时 App 页面用成品主题「夜间」的黑背景；“阅读器跟随
            // 夜间模式”开了，阅读器也切夜间黑色，关了阅读器保持自己的主题。
            Section {
                Picker("夜间模式", selection: $appearance) {
                    Text("跟随系统").tag("system")
                    Text("白天").tag("light")
                    Text("夜间").tag("dark")
                }
                .pickerStyle(.segmented)
                if appearance == "dark" {
                    Toggle("阅读器跟随夜间模式", isOn: $nightModeForReader)
                }
            } header: {
                Text("夜间模式")
            } footer: {
                Text("夜间模式下 App 页面用夜间黑背景，选中的主题保留，关掉夜间模式后恢复；跟随系统时按系统明暗切换。")
            }
            .listRowBackground(palette.cardFill)

            Section("我的主题") {
                if customThemes.themes.isEmpty {
                    Text("还没有自定义主题：从成品主题复制一套，就能逐项改颜色。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(customThemes.themes) { theme in
                        customThemeRow(theme)
                    }
                }
                HStack(spacing: 10) {
                    Menu {
                        ForEach(themes) { source in
                            Button("复制「\(source.name)」") {
                                let created = customThemes.duplicate(source)
                                editingThemeID = created.id
                            }
                        }
                    } label: {
                        Label("从成品主题复制", systemImage: "plus.square.on.square")
                            .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        showThemeImport = true
                    } label: {
                        Label("导入…", systemImage: "square.and.arrow.down")
                            .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .listRowBackground(palette.cardFill)
            // 删除确认挂在这一层：与 List 层的导入失败 alert 不在同一 view，
            // 同一 view 挂两个 alert 只有后挂的生效（阅读器面板同款做法）。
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

            Section {
                Button {
                    showCSSEditor = true
                } label: {
                    Label("主题 CSS（叠加层）", systemImage: "curlybraces")
                }
                Text(themeOverlays.overlay(for: themeRaw).isEmpty
                     ? "当前主题没有 CSS，完全用底座主题；点进去给正文/标题/热评/本章说加样式。"
                     : "当前主题已叠加 CSS（日夜/绑定在编辑器里调），清空即恢复底座。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("CSS 叠加")
            }
            .listRowBackground(palette.cardFill)

            Section {
                Text("主题只管书架、发现、我的、设置和播放页等 App 页面，不包括阅读器；深色主题会把 App 页面切到深色。自定义背景图只影响阅读器。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .listRowBackground(palette.cardFill)
        }
        .appThemedList(palette: palette)
        .navigationTitle("外观主题")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showCSSEditor) {
            ReaderCSSEditorView(themeRaw: themeRaw)
        }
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
    }

    private func customThemeRow(_ theme: CustomReaderTheme) -> some View {
        let isActive = themeRaw == CustomReaderThemeStore.themeRaw(for: theme.id)
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.backgroundColor)
                    .frame(width: 34, height: 34)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                Text("文")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.textColor)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    themeRaw = CustomReaderThemeStore.themeRaw(for: theme.id)
                    customBackground = false
                    themeOverlays.syncBinding(
                        changedTo: CustomReaderThemeStore.themeRaw(for: theme.id),
                        isAppSide: true)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(theme.name)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                    Text("来自「\(ReaderTheme(rawValue: theme.sourceTheme)?.name ?? "成品主题")」\(isActive ? " · 使用中" : "")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            Button("编辑") { editingThemeID = theme.id }
                .font(.subheadline)
            Button(role: .destructive) { themeToDelete = theme } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
        }
    }

    /// 删自定义主题：正用着它时先把 themeRaw 切回来源成品主题
    ///（来源没了才回落淡紫），不留指向已删主题的脏 themeRaw。
    private func deleteCustomTheme(_ theme: CustomReaderTheme) {
        if themeRaw == CustomReaderThemeStore.themeRaw(for: theme.id) {
            themeRaw = ReaderTheme(rawValue: theme.sourceTheme)?.rawValue ?? ReaderTheme.lilac.rawValue
        }
        if editingThemeID == theme.id { editingThemeID = nil }
        themeOverlays.deleteOverlay(for: CustomReaderThemeStore.themeRaw(for: theme.id))
        customThemes.delete(id: theme.id)
    }
}
