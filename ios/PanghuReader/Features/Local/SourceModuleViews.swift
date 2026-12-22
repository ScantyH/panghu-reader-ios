import AVKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 五期书源模块 UI：管理 / 编辑 / 自定义页面 / 详情板块渲染 / 动作按钮。
/// 胖虎皮：appPalette 底色 + cardFill 卡片 + accent 强调；每个界面独立
/// struct，不往详情页 body 里堆 modifier 长链（防栈溢出老规矩）。

// MARK: - 通用小件

struct SourceModuleExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

enum SourceModuleUI {
    static func safeURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    static func writeExportFile(data: Data, name: String) -> SourceModuleExportFile? {
        let safeName = name.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(safeName.hasSuffix(".cay") ? safeName : safeName + ".cay")
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return SourceModuleExportFile(url: url)
    }
}

/// 导出分享 sheet（与替换规则同款形态）。
struct SourceModuleExportSheet: View {
    let file: SourceModuleExportFile

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("模块文件已生成（.cay）").font(.headline)
            ShareLink(item: file.url) {
                Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(28)
        .presentationDetents([.medium])
    }
}

// MARK: - 模块管理

struct SourceModuleManagerView: View {
    @Environment(\.appPalette) private var palette
    @ObservedObject private var store = SourceModuleStore.shared
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    @State private var message: String?
    @State private var showImport = false
    @State private var exportFile: SourceModuleExportFile?
    @State private var confirmingClearAll = false
    @State private var openedPage: SourceModulePageRef?
    @State private var runningActionKey: String?

    var body: some View {
        List {
            if let error = store.lastTransformError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                .listRowBackground(palette.cardFill)
            }
            Section {
                if store.modules.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("还没有书源模块").font(.headline)
                        Text("模块独立于书源、只挂本地书源：可后处理详情/正文/目录/搜索/发现结果，"
                             + "在详情页加板块、自定义页面和动作按钮。新建一个，或导入 .cay 文件。")
                            .font(.footnote)
                            .foregroundStyle(palette.secondaryText)
                    }
                    .padding(.vertical, 6)
                }
                // 身份用 scopeKey：同 id 不同 sourceId 的模块可共存。
                ForEach(Array(store.modules.enumerated()),
                        id: \.element.scopeKey) { _, module in
                    moduleRow(module)
                }
                .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { offsets in
                    let keys = offsets.map { store.modules[$0].scopeKey }
                    for key in keys { store.delete(scopeKey: key) }
                }
            } header: {
                Text("模块（\(store.modules.count)）")
            } footer: {
                Text("顺序即 transform 执行顺序与详情板块顺序；同 ID 导入替换保留位置与启用状态。"
                     + "改模块只升模块 revision，不动书源。")
            }
            .listRowBackground(palette.cardFill)
        }
        .appThemedList(palette: palette)
        .tint(palette.accent)
        .navigationTitle("书源模块")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { EditButton() }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    NavigationLink {
                        SourceModuleEditorView(module: nil)
                    } label: {
                        Label("新建模块", systemImage: "plus")
                    }
                    Button {
                        showImport = true
                    } label: {
                        Label("导入模块（粘贴/文件）", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        exportFile = SourceModuleUI.writeExportFile(
                            data: store.exportData(), name: "panghu-source-modules")
                    } label: {
                        Label("导出全部模块", systemImage: "square.and.arrow.up")
                    }
                    .disabled(store.modules.isEmpty)
                    Divider()
                    Button {
                        restoreBundled()
                    } label: {
                        Label("恢复书源自带模块", systemImage: "arrow.counterclockwise")
                    }
                    Button(role: .destructive) {
                        confirmingClearAll = true
                    } label: {
                        Label("清除全部模块", systemImage: "trash")
                    }
                    .disabled(store.modules.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showImport) {
            SourceModuleImportSheet { text in message = text }
        }
        .sheet(item: $exportFile) { file in
            SourceModuleExportSheet(file: file)
        }
        .navigationDestination(item: $openedPage) { ref in
            SourceModulePageView(ref: ref, allowDisabled: true)
        }
        .confirmationDialog("清除全部书源模块？", isPresented: $confirmingClearAll,
                            titleVisibility: .visible) {
            Button("全部清除", role: .destructive) {
                store.clearAllPrivateData()
                message = "已清除全部模块"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("模块定义会被删除，书源本身不受影响。操作不可恢复。")
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func scopeText(_ module: SourceModule) -> String {
        guard let sourceId = module.sourceId, !sourceId.isEmpty else {
            return "全部本地书源"
        }
        let name = sourceStore.sources.first { $0.id == sourceId }?.name
        return name.map { "只挂「\($0)」" } ?? "只挂 \(sourceId)"
    }

    private func moduleRow(_ module: SourceModule) -> some View {
        HStack(spacing: 12) {
            Image(systemName: module.displayIcon)
                .font(.system(size: 18))
                .foregroundStyle(palette.accent)
                .frame(width: 26)
            NavigationLink {
                SourceModuleEditorView(module: module)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(module.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text("\(scopeText(module)) · rev \(module.revision)"
                         + (module.pages.isEmpty ? "" : " · \(module.pages.count) 页")
                         + (module.actions.isEmpty ? "" : " · \(module.actions.count) 动作")
                         + (module.detailSections.isEmpty ? "" : " · \(module.detailSections.count) 板块"))
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Toggle("", isOn: Binding(
                get: { module.enabled },
                set: { store.setEnabled(scopeKey: module.scopeKey, enabled: $0) }
            ))
            .labelsHidden()
            .controlSize(.small)
            Menu {
                ForEach(module.pages.filter { !$0.requiresBook }) { page in
                    Button {
                        openedPage = SourceModulePageRef(moduleID: module.id, pageID: page.id)
                    } label: {
                        Label("打开页面：\(page.title)",
                              systemImage: page.icon.isEmpty ? "doc.text" : page.icon)
                    }
                }
                ForEach(module.actions.filter { !$0.requiresBook }) { action in
                    Button {
                        runAction(module: module, action: action)
                    } label: {
                        Label("动作：\(action.title)",
                              systemImage: action.icon.isEmpty ? "bolt" : action.icon)
                    }
                    .disabled(runningActionKey != nil)
                }
                if !module.pages.isEmpty || !module.actions.isEmpty { Divider() }
                Button {
                    exportFile = SourceModuleUI.writeExportFile(
                        data: store.exportData(modules: [module]),
                        name: module.id)
                } label: {
                    Label("导出这个模块", systemImage: "square.and.arrow.up")
                }
                Button(role: .destructive) {
                    store.delete(scopeKey: module.scopeKey)
                } label: {
                    Label("删除模块", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 28, height: 36)
            }
        }
        .padding(.vertical, 4)
    }

    private func restoreBundled() {
        let result = store.restoreBundledModules()
        if result.imported == 0 {
            message = "本地书源里没有自带模块（书源 JSON 的 modules 字段）"
        } else {
            message = "已从 \(result.sources) 个书源恢复 \(result.imported) 个自带模块"
        }
    }

    private func runAction(module: SourceModule, action: SourceModuleAction) {
        let key = module.scopeKey + "|" + action.id
        runningActionKey = key
        Task {
            defer { runningActionKey = nil }
            do {
                let outcome = try await SourceModuleEngine.runAction(
                    module: module, action: action, book: nil)
                if let page = outcome.openedPage { openedPage = page }
                if let text = outcome.message { message = text }
            } catch {
                message = "动作「\(action.title)」失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 导入（粘贴 / 文件，≤2MB，单对象或数组）

struct SourceModuleImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var palette
    let onDone: (String) -> Void

    @State private var text = ""
    @State private var error: String?
    @State private var showFileImporter = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 180)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("粘贴 .cay 内容（单对象或数组，≤2MB）")
                } footer: {
                    Text("同 ID（同源范围）导入会替换已有模块，保留它的位置与启用状态。")
                }
                Section {
                    Button {
                        if let pasted = UIPasteboard.general.string,
                           !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            text = pasted
                        } else {
                            error = "剪贴板里没有文本"
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("从文件导入（.cay / .json）", systemImage: "doc.badge.plus")
                    }
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("导入模块")
            .navigationBarTitleDisplayMode(.inline)
            .tint(palette.accent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") { importText() }
                        .disabled(text.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: importTypes,
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    try importData(data)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private var importTypes: [UTType] {
        var types: [UTType] = [.json, .plainText]
        if let cay = UTType(filenameExtension: "cay") { types.append(cay) }
        return types
    }

    private func importText() {
        do {
            try importData(Data(text.utf8))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importData(_ data: Data) throws {
        let modules = try SourceModuleStore.parseImport(data)
        let result = SourceModuleStore.shared.importModules(modules)
        dismiss()
        var parts: [String] = []
        if result.added > 0 { parts.append("新增 \(result.added) 个") }
        if result.replaced > 0 { parts.append("替换 \(result.replaced) 个") }
        onDone("模块导入完成：" + parts.joined(separator: "、"))
    }
}

// MARK: - 模块编辑器（基本信息 + 脚本 + transforms 表单，高级 JSON 全量编辑）

struct SourceModuleEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var palette
    @ObservedObject private var store = SourceModuleStore.shared
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    /// nil = 新建。
    let module: SourceModule?

    @State private var draft: SourceModule
    @State private var jsonText = ""
    @State private var message: String?
    @State private var exportFile: SourceModuleExportFile?

    // 测试运行
    @State private var testFunction = ""
    @State private var testOperation = "content"
    @State private var testContext = ""
    @State private var testResult: String?
    @State private var testRunning = false

    init(module: SourceModule?) {
        self.module = module
        _draft = State(initialValue: module ?? SourceModule(
            id: "", title: "", icon: "puzzlepiece.extension",
            script: """
            function fixContent(ctx) {
              return ctx.result;
            }
            """,
            transforms: ["content": "fixContent"]))
    }

    var body: some View {
        Form {
            basicSection
            scriptSection
            transformsSection
            structureSection
            jsonSection
            testSection
        }
        .scrollContentBackground(.hidden)
        .background(palette.base)
        .tint(palette.accent)
        .navigationTitle(module == nil ? "新建模块" : "编辑模块")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        validate(showOK: true)
                    } label: {
                        Label("校验", systemImage: "checkmark.seal")
                    }
                    Button {
                        exportFile = SourceModuleUI.writeExportFile(
                            data: store.exportData(modules: [draft]),
                            name: draft.id.isEmpty ? "module" : draft.id)
                    } label: {
                        Label("导出这个模块", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
            }
        }
        .sheet(item: $exportFile) { file in
            SourceModuleExportSheet(file: file)
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .onAppear {
            if jsonText.isEmpty { syncJSONFromDraft() }
            if testContext.isEmpty {
                testContext = SourceModuleEngine.sampleContext(operation: testOperation)
            }
            if testFunction.isEmpty {
                testFunction = availableFunctions.first ?? ""
            }
        }
    }

    private var basicSection: some View {
        Section("基本信息") {
            HStack {
                Text("ID").foregroundStyle(palette.secondaryText)
                TextField("必填，不含 /", text: $draft.id)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            HStack {
                Text("标题").foregroundStyle(palette.secondaryText)
                TextField("必填", text: $draft.title)
                    .multilineTextAlignment(.trailing)
            }
            HStack {
                Text("图标").foregroundStyle(palette.secondaryText)
                Image(systemName: draft.displayIcon)
                    .foregroundStyle(palette.accent)
                TextField("SF Symbol 名", text: Binding(
                    get: { draft.icon ?? "" },
                    set: { draft.icon = $0.isEmpty ? nil : $0 }
                ))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            }
            Picker("挂载范围", selection: Binding(
                get: { draft.sourceId ?? "" },
                set: { draft.sourceId = $0.isEmpty ? nil : $0 }
            )) {
                Text("全部本地书源").tag("")
                ForEach(sourceStore.sources) { source in
                    Text(source.name).tag(source.id)
                }
                if let sourceId = draft.sourceId, !sourceId.isEmpty,
                   !sourceStore.sources.contains(where: { $0.id == sourceId }) {
                    Text(sourceId).tag(sourceId)
                }
            }
            Toggle("启用", isOn: $draft.enabled)
            HStack {
                Text("版本").foregroundStyle(palette.secondaryText)
                TextField("可选，如 1.0", text: Binding(
                    get: { draft.version ?? "" },
                    set: { draft.version = $0.isEmpty ? nil : $0 }
                ))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
            }
            if let module {
                LabeledContent("Revision", value: "\(module.revision)（保存后 +1）")
                    .foregroundStyle(palette.secondaryText)
            }
        }
        .listRowBackground(palette.cardFill)
    }

    private var scriptSection: some View {
        Section {
            TextEditor(text: $draft.script)
                .font(.system(.footnote, design: .monospaced))
                .frame(minHeight: 160)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        } header: {
            Text("脚本（函数定义）")
        } footer: {
            Text("函数收到 ctx = { result, operation, module, book, cay }；"
                 + "ctx.cay 是只读快照（app.info / shelf.list/get/contains），"
                 + "cay.store 为模块私有存储，cay.http 可联网。")
        }
        .listRowBackground(palette.cardFill)
    }

    private var transformsSection: some View {
        Section {
            ForEach(SourceModuleOperation.allCases, id: \.rawValue) { operation in
                HStack {
                    Text(operation.displayName)
                        .font(.subheadline)
                    Spacer()
                    TextField("函数名，留空不处理", text: Binding(
                        get: { draft.transforms[operation.rawValue] ?? "" },
                        set: { value in
                            let trimmed = value.trimmingCharacters(in: .whitespaces)
                            if trimmed.isEmpty {
                                draft.transforms.removeValue(forKey: operation.rawValue)
                            } else {
                                draft.transforms[operation.rawValue] = trimmed
                            }
                        }
                    ))
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(.subheadline, design: .monospaced))
                }
            }
        } header: {
            Text("后处理 transforms")
        } footer: {
            Text("本地书源对应 operation 成功后按模块顺序运行；失败标模块名并回退原结果。")
        }
        .listRowBackground(palette.cardFill)
    }

    private var structureSection: some View {
        Section {
            LabeledContent("详情板块", value: "\(draft.detailSections.count) 个")
            LabeledContent("自定义页面", value: "\(draft.pages.count) 个")
            LabeledContent("动作", value: "\(draft.actions.count) 个")
        } header: {
            Text("结构")
        } footer: {
            Text("detailSections / pages / actions 在下方高级 JSON 里编辑，应用后回填表单。")
        }
        .listRowBackground(palette.cardFill)
    }

    private var jsonSection: some View {
        Section {
            TextEditor(text: $jsonText)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 200)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            HStack {
                Button("表单 → JSON") { syncJSONFromDraft() }
                Spacer()
                Button("应用 JSON 到表单") { applyJSON() }
            }
            .font(.subheadline)
        } header: {
            Text("高级 JSON（.cay 全量）")
        }
        .listRowBackground(palette.cardFill)
    }

    private var availableFunctions: [String] {
        var names: [String] = []
        for operation in SourceModuleOperation.allCases {
            if let name = draft.transformFunction(for: operation) { names.append(name) }
        }
        names += draft.actions.map(\.call)
        names += draft.pages.map(\.call).filter { !$0.isEmpty }
        names += draft.detailSections.map(\.call).filter { !$0.isEmpty }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    private var testSection: some View {
        Section {
            Picker("函数", selection: $testFunction) {
                ForEach(availableFunctions, id: \.self) { name in
                    Text(name).tag(name)
                }
                if !testFunction.isEmpty, !availableFunctions.contains(testFunction) {
                    Text(testFunction).tag(testFunction)
                }
            }
            Picker("示例 operation", selection: $testOperation) {
                ForEach(SourceModuleOperation.allCases, id: \.rawValue) { operation in
                    Text(operation.displayName).tag(operation.rawValue)
                }
            }
            .onChange(of: testOperation) { _, value in
                testContext = SourceModuleEngine.sampleContext(operation: value)
            }
            TextEditor(text: $testContext)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 120)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button {
                runTest()
            } label: {
                Label(testRunning ? "运行中…" : "测试运行（dryRun）",
                      systemImage: "play.circle")
            }
            .disabled(testRunning || testFunction.isEmpty)
            if let testResult {
                Text(testResult)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        } header: {
            Text("测试运行")
        } footer: {
            Text("用示例 ctx 真跑脚本看返回/错误；dryRun 不执行返回的指令对象（不写书架/剪贴板）。")
        }
        .listRowBackground(palette.cardFill)
    }

    // MARK: 行为

    private func syncJSONFromDraft() {
        let data = store.exportData(modules: [draft])
        jsonText = String(data: data, encoding: .utf8) ?? "{}"
    }

    private func applyJSON() {
        do {
            let modules = try SourceModuleStore.parseImport(Data(jsonText.utf8))
            guard modules.count == 1 else {
                message = "编辑器里只能应用单个模块对象（当前 \(modules.count) 个）"
                return
            }
            var incoming = modules[0]
            // 保留正在编辑模块的 revision 语义：保存时 store 会递增。
            incoming.revision = draft.revision
            draft = incoming
            if testFunction.isEmpty || !availableFunctions.contains(testFunction) {
                testFunction = availableFunctions.first ?? ""
            }
            message = "已应用 JSON 到表单，保存后生效"
        } catch {
            message = error.localizedDescription
        }
    }

    @discardableResult
    private func validate(showOK: Bool) -> Bool {
        var errors = draft.validationErrors()
        // 与库里其它模块的同源 id 冲突（编辑自身不算）。
        let clash = store.modules.contains {
            $0.scopeKey == draft.scopeKey && $0.scopeKey != module?.scopeKey
        }
        if clash {
            errors.append("已有同源同 ID 的模块：\(draft.id)，保存会替换它")
        }
        if errors.isEmpty {
            if showOK { message = "校验通过" }
            return true
        }
        message = errors.joined(separator: "\n")
        return false
    }

    private func save() {
        guard draft.validationErrors().isEmpty else {
            validate(showOK: false)
            return
        }
        // 改了 id/sourceId 等于换身份：删旧条目再写入，避免留一份旧的。
        if let module, module.scopeKey != draft.scopeKey {
            store.delete(scopeKey: module.scopeKey)
        }
        _ = store.upsert(draft)
        dismiss()
    }

    private func runTest() {
        let ctxObject: [String: Any]
        do {
            guard let data = testContext.data(using: .utf8),
                  let dict = (try JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                testResult = "示例 ctx 不是 JSON 对象"
                return
            }
            ctxObject = dict
        } catch {
            testResult = "示例 ctx JSON 不对：\(error.localizedDescription)"
            return
        }
        testRunning = true
        testResult = nil
        let module = draft
        let function = testFunction
        Task {
            defer { testRunning = false }
            do {
                testResult = try await SourceModuleEngine.dryRun(
                    module: module, function: function, sampleContext: ctxObject)
            } catch {
                testResult = "错误：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 自定义页面

struct SourceModulePageView: View {
    @Environment(\.appPalette) private var palette
    @ObservedObject private var store = SourceModuleStore.shared

    let ref: SourceModulePageRef
    /// 管理页预览时允许打开停用模块的页面。
    var allowDisabled: Bool = false

    @State private var sections: [ResolvedSourceModuleSection] = []
    @State private var loading = true
    @State private var error: String?
    @State private var message: String?
    @State private var openedPage: SourceModulePageRef?
    @State private var reloadToken = 0

    private var module: SourceModule? {
        store.module(id: ref.moduleID, sourceID: ref.book?.sourceID,
                     enabledOnly: !allowDisabled)
    }
    private var page: SourceModulePage? {
        module?.pages.first { $0.id == ref.pageID }
    }

    var body: some View {
        ScrollView {
            // 六期 modulePage 区域：板块/动作进插槽；无自定义文档
            // 时 fallback 原生逐字不变。
            LayoutAreaHost(
                area: .modulePage,
                slots: [
                    LayoutSlot("sections") { modulePageContent },
                    LayoutSlot("actions") { modulePageActions },
                ],
                context: modulePageLayoutContext
            ) {
                VStack(alignment: .leading, spacing: 16) {
                    modulePageContent
                    modulePageActions
                }
            }
            .padding(20)
        }
        .background(palette.base)
        .tint(palette.accent)
        .navigationTitle(page?.title ?? "模块页面")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    reloadToken += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新页面")
            }
        }
        .navigationDestination(item: $openedPage) { next in
            SourceModulePageView(ref: next, allowDisabled: allowDisabled)
        }
        .navigationDestination(for: SourceModulePageRef.self) { next in
            SourceModulePageView(ref: next, allowDisabled: allowDisabled)
        }
        .task(id: reloadToken) { await load() }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }


    private var modulePageLayoutContext: LayoutContext {
        var context = LayoutContext(area: .modulePage)
        if let book = ref.book {
            context.book = LayoutContext.bookObject(book)
            context.source = [
                "id": .string(book.sourceID),
                "name": .string(book.sourceName),
            ]
        }
        context.params = [
            "moduleID": .string(ref.moduleID),
            "pageID": .string(ref.pageID),
            "moduleTitle": .string(module?.title ?? ""),
            "pageTitle": .string(page?.title ?? ""),
        ]
        return context
    }

    @ViewBuilder
    private var modulePageContent: some View {
                if let module, let page {
                    if page.requiresBook, ref.book == nil {
                        EmptyStateView(
                            icon: "book.closed",
                            title: "这个页面需要一本书",
                            message: "从书籍详情页打开「\(page.title)」")
                    } else if loading {
                        ProgressView("加载中…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else if let error {
                        VStack(spacing: 12) {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                            Button("重试") { reloadToken += 1 }
                                .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    } else if sections.isEmpty {
                        EmptyStateView(
                            icon: "doc.text",
                            title: "页面是空的",
                            message: "模块「\(module.title)」没有返回板块")
                    } else {
                        ForEach(sections) { resolved in
                            SourceModuleSectionCard(resolved: resolved, book: ref.book)
                        }
                    }
                } else {
                    EmptyStateView(
                        icon: "puzzlepiece.extension",
                        title: "模块页面不存在",
                        message: "模块或页面可能已被停用或删除")
                }
    }

    @ViewBuilder
    private var modulePageActions: some View {
        if let module, let page {
            let actions = module.actions.filter {
                !$0.requiresBook || ref.book != nil
            }
            if !actions.isEmpty {
                SourceModuleActionsBar(
                    entries: actions.map { (module: module, action: $0) },
                    book: ref.book
                ) { outcome in
                    if let page = outcome.openedPage { openedPage = page }
                    if let text = outcome.message { message = text }
                    if outcome.refresh { reloadToken += 1 }
                }
            }
        }
    }

    private func load() async {
        guard let module, let page else {
            loading = false
            return
        }
        if page.requiresBook, ref.book == nil {
            loading = false
            return
        }
        loading = true
        error = nil
        do {
            // 自定义页面不触发 transforms，只跑页面自己的脚本/静态板块。
            sections = try await SourceModuleEngine.loadPage(
                module: module, page: page, book: ref.book)
        } catch {
            self.error = "模块「\(module.title)」页面加载失败：\(error.localizedDescription)"
            sections = []
        }
        loading = false
    }
}

// MARK: - 动作按钮条

struct SourceModuleActionsBar: View {
    @Environment(\.appPalette) private var palette
    let entries: [(module: SourceModule, action: SourceModuleAction)]
    let book: OfflineSearchBook?
    let onOutcome: (SourceModuleActionOutcome) -> Void

    @State private var confirming: (module: SourceModule, action: SourceModuleAction)?
    @State private var runningKey: String?
    @State private var errorMessage: String?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    Button {
                        if entry.action.confirmation.isEmpty {
                            run(entry.module, entry.action)
                        } else {
                            confirming = entry
                        }
                    } label: {
                        Label(entry.action.title,
                              systemImage: entry.action.icon.isEmpty
                                ? "bolt" : entry.action.icon)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(palette.cardFill, in: Capsule())
                            .foregroundStyle(palette.text)
                    }
                    .buttonStyle(.plain)
                    .disabled(runningKey != nil)
                }
            }
        }
        .confirmationDialog(
            confirming?.action.confirmation ?? "",
            isPresented: Binding(
                get: { confirming != nil },
                set: { if !$0 { confirming = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("确定") {
                if let entry = confirming { run(entry.module, entry.action) }
                confirming = nil
            }
            Button("取消", role: .cancel) { confirming = nil }
        }
        .alert("提示", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func run(_ module: SourceModule, _ action: SourceModuleAction) {
        runningKey = module.scopeKey + "|" + action.id
        Task {
            defer { runningKey = nil }
            do {
                let outcome = try await SourceModuleEngine.runAction(
                    module: module, action: action, book: book)
                onOutcome(outcome)
            } catch {
                errorMessage = "动作「\(action.title)」失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 板块渲染（详情页 / 自定义页面共用，胖虎皮）

struct SourceModuleSectionCard: View {
    @Environment(\.appPalette) private var palette
    let resolved: ResolvedSourceModuleSection
    let book: OfflineSearchBook?

    @State private var selectedBook: OfflineSearchBook?
    @State private var readerBook: OfflineSearchBook?

    private var section: SourceModuleSection { resolved.section }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !section.title.isEmpty {
                HStack(spacing: 8) {
                    Text(section.title).font(.headline)
                    Spacer()
                    Text(resolved.moduleTitle)
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                }
            }
            if !section.text.isEmpty {
                Text(section.text)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }
            mediaContent
            if !section.rows.isEmpty { rowsContent }
            if !section.books.isEmpty { booksContent }
            linksContent
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(palette.cardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .sheet(item: $selectedBook) { item in
            LocalSearchBookDetailView(book: item) {
                selectedBook = nil
                readerBook = item
            }
        }
        .fullScreenCover(item: $readerBook) { item in
            if item.mediaType != 0 {
                LocalMediaBrowserView(book: item)
            } else {
                AdaptiveLocalReader(localBook: item)
            }
        }
    }

    @ViewBuilder
    private var mediaContent: some View {
        let imageURLs = section.images.compactMap { SourceModuleUI.safeURL($0) }
            + section.media.filter { $0.resolvedType == "image" }
                .compactMap { SourceModuleUI.safeURL($0.url) }
        if !imageURLs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(imageURLs, id: \.absoluteString) { url in
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image.resizable().scaledToFill()
                            default:
                                Color(uiColor: .systemFill)
                                    .overlay {
                                        Image(systemName: "photo")
                                            .foregroundStyle(.secondary)
                                    }
                            }
                        }
                        .frame(width: 160, height: 120)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
        ForEach(section.videos + section.media.filter { $0.resolvedType == "video" },
                id: \.url) { item in
            if let url = SourceModuleUI.safeURL(item.url) {
                SourceModuleVideoView(url: url, title: item.title)
            }
        }
        ForEach(section.audios + section.media.filter { $0.resolvedType == "audio" },
                id: \.url) { item in
            if let url = SourceModuleUI.safeURL(item.url) {
                SourceModuleAudioRow(url: url, title: item.title)
            }
        }
    }

    private var rowsContent: some View {
        VStack(spacing: 0) {
            ForEach(Array(section.rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Divider() }
                rowContent(row)
            }
        }
    }

    @ViewBuilder
    private func rowContent(_ row: SourceModuleRow) -> some View {
        let content = HStack(spacing: 12) {
            Text(row.title)
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
            Spacer()
            Text(row.value)
                .font(.subheadline)
                .multilineTextAlignment(.trailing)
            if row.page != nil || SourceModuleUI.safeURL(row.url) != nil {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())

        if let page = row.page {
            NavigationLink(value: pageRef(page)) { content }
                .buttonStyle(.plain)
        } else if let url = SourceModuleUI.safeURL(row.url) {
            Link(destination: url) { content }
                .buttonStyle(.plain)
        } else {
            content
        }
    }

    private var booksContent: some View {
        VStack(spacing: 0) {
            ForEach(Array(section.books.enumerated()), id: \.offset) { index, item in
                if index > 0 { Divider() }
                Button {
                    selectedBook = searchBook(from: item)
                } label: {
                    HStack(spacing: 12) {
                        OfflineCoverImage(
                            urlString: item.coverUrl,
                            referer: book?.referer ?? "",
                            name: item.name)
                            .frame(width: 42, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text([item.author, item.lastChapter]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(item.bookUrl.isEmpty)
            }
        }
    }

    @ViewBuilder
    private var linksContent: some View {
        if section.page != nil || SourceModuleUI.safeURL(section.url) != nil {
        HStack(spacing: 10) {
            if let page = section.page {
                NavigationLink(value: pageRef(page)) {
                    Label("打开页面", systemImage: "doc.text")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(palette.accent, in: Capsule())
                        .foregroundStyle(palette.onAccent)
                }
                .buttonStyle(.plain)
            }
            if let url = SourceModuleUI.safeURL(section.url) {
                Link(destination: url) {
                    Label("打开链接", systemImage: "link")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(palette.base, in: Capsule())
                        .foregroundStyle(palette.text)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        }
    }

    private func pageRef(_ page: SourceModulePageRef) -> SourceModulePageRef {
        SourceModulePageRef(
            moduleID: page.moduleID.isEmpty ? resolved.moduleID : page.moduleID,
            pageID: page.pageID,
            book: book)
    }

    private func searchBook(from item: SourceModuleBookRef) -> OfflineSearchBook {
        let sourceID = item.sourceId.isEmpty ? (book?.sourceID ?? "") : item.sourceId
        let sourceName = OfflineSourceStore.shared.sources
            .first { $0.id == sourceID }?.name ?? book?.sourceName ?? ""
        return OfflineSearchBook(
            name: item.name, author: item.author, bookUrl: item.bookUrl,
            tocUrl: item.tocUrl, coverUrl: item.coverUrl, intro: item.intro,
            kind: item.kind, lastChapter: item.lastChapter,
            sourceID: sourceID, sourceName: sourceName,
            referer: book?.referer ?? "", mediaType: book?.mediaType ?? 0)
    }
}

struct SourceModuleVideoView: View {
    let url: URL
    var title: String = ""
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !title.isEmpty {
                Text(title).font(.subheadline.weight(.medium))
            }
            AVKit.VideoPlayer(player: player)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .onAppear {
            if player == nil { player = AVPlayer(url: url) }
        }
        .onDisappear { player?.pause() }
    }
}

struct SourceModuleAudioRow: View {
    @Environment(\.appPalette) private var palette
    let url: URL
    var title: String = ""
    @State private var player: AVPlayer?
    @State private var playing = false

    var body: some View {
        HStack(spacing: 12) {
            Button {
                toggle()
            } label: {
                Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(palette.accent)
            }
            .buttonStyle(.plain)
            Text(title.isEmpty ? "音频" : title)
                .font(.subheadline)
                .lineLimit(1)
            Spacer()
        }
        .padding(.vertical, 4)
        .onDisappear {
            player?.pause()
            playing = false
        }
    }

    private func toggle() {
        if player == nil { player = AVPlayer(url: url) }
        if playing {
            player?.pause()
        } else {
            player?.play()
        }
        playing.toggle()
    }
}
