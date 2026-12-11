import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// 五期：导入朗读源管理页（胖虎 scaffold 皮，与阅读器面板同款）。
/// 导入三路：粘贴 JSON / 网址 / 文件——与书源是两种文件，只进这里、
/// 不进书源列表；多源管理：选中、启停、排序、编辑、删除、导出、试听。
/// 导入内容只存本机，导出是用户主动分享才离开设备。
struct TTSSourceManageView: View {
    @ObservedObject private var store = TTSSourceStore.shared
    @Environment(\.appPalette) private var appPalette

    @State private var showPasteImport = false
    @State private var showURLImport = false
    @State private var showFileImport = false
    @State private var editingSource: ImportedTTSSource?
    @State private var exportFile: TTSSourceExportFile?
    @State private var importMessage: String?
    @State private var player: AVAudioPlayer?
    @State private var testingID: String?
    @State private var testMessage: String?
    @State private var testOK = false

    private let testSentence = "你好，这是一段试听，确认朗读源工作正常。"

    /// scaffold 要 ReaderPalette；由 App 调色板同源派生，皮色一致。
    private var palette: ReaderPalette {
        ReaderPalette.make(
            base: appPalette.base, text: appPalette.text,
            isDark: appPalette.isDark, scrimOpacity: 0)
    }

    var body: some View {
        ReaderSheetScaffold(
            title: "导入朗读源", palette: palette, showsHeader: false,
            actionTitle: "导入", action: { showPasteImport = true }
        ) {
            ReaderSheetSection(palette: palette, footer: "兼容开源阅读 HttpTTS 格式。导入内容（含地址与请求头）只存本机；loginUrl/loginUi 只保存不执行登录，需要登录态请在请求头里带好凭据。") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("导入朗读源").font(.headline)
                    HStack(spacing: 8) {
                        Button("粘贴 JSON") { showPasteImport = true }
                        Button("网址导入") { showURLImport = true }
                        Button("文件导入") { showFileImport = true }
                    }
                    .buttonStyle(.bordered)
                    .font(.subheadline)
                    if let storageMessage = store.storageMessage {
                        Text(storageMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let importMessage {
                        Text(importMessage)
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                }
            }

            ReaderSheetSection(
                title: "朗读源（\(store.sources.count)）", palette: palette,
                footer: "点「选中」后，去听书页把引擎切到「导入朗读源」。停用的源不会被引擎使用。"
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    if store.sources.isEmpty {
                        Text("还没有导入朗读源。粘贴一段 HttpTTS JSON，或从网址/文件导入。")
                            .font(.subheadline)
                            .foregroundStyle(palette.secondaryText)
                            .padding(.vertical, 8)
                    }
                    ForEach(store.sources) { source in
                        if source.id != store.sources.first?.id { Divider() }
                        sourceRow(source)
                    }
                    if !store.sources.isEmpty {
                        Divider()
                        Button("导出全部朗读源") { export(ids: nil) }
                            .font(.subheadline)
                            .padding(.top, 10)
                    }
                }
            }

            if let testMessage {
                Text(testMessage)
                    .font(.caption)
                    .foregroundStyle(testOK ? palette.secondaryText : Color.red)
            }
        }
        .navigationTitle("导入朗读源")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPasteImport) {
            TTSSourcePasteImportView { data in applyImport(data) }
        }
        .sheet(isPresented: $showURLImport) {
            TTSSourceURLImportView { data in applyImport(data) }
        }
        .fileImporter(
            isPresented: $showFileImport,
            allowedContentTypes: [.json, .plainText],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            importFromFile(url)
        }
        .sheet(item: $editingSource) { source in
            TTSSourceEditView(source: source) { edited in
                store.update(edited)
            }
        }
        .sheet(item: $exportFile) { file in
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up")
                    .font(.system(size: 40))
                    .foregroundStyle(palette.secondaryText)
                Text("朗读源文件已生成").font(.headline)
                Text("文件含地址与请求头，分享前确认接收方。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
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

    // MARK: - 行

    @ViewBuilder
    private func sourceRow(_ source: ImportedTTSSource) -> some View {
        let index = store.sources.firstIndex(where: { $0.id == source.id }) ?? 0
        let isSelected = store.selectedID == source.id
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if isSelected {
                            Text("使用中")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.onAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.accent, in: Capsule())
                        }
                        if !source.enabled {
                            Text("已停用")
                                .font(.caption2)
                                .foregroundStyle(palette.secondaryText)
                        }
                    }
                    Text(source.url)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                    if !source.voices.isEmpty {
                        Text("音色：\(source.primaryVoice)（共 \(source.voices.count) 个）")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { source.enabled },
                    set: { store.setEnabled($0, id: source.id) }
                ))
                .labelsHidden()
            }
            HStack(spacing: 12) {
                Button(isSelected ? "已选中" : "选中") { store.select(id: source.id) }
                    .disabled(isSelected)
                Button(testingID == source.id ? "试听中…" : "试听") {
                    Task { await runTest(source) }
                }
                .disabled(testingID != nil || !source.enabled)
                if testingID == source.id { ProgressView() }
                Button("编辑") { editingSource = source }
                Menu("更多") {
                    Button("上移") { store.move(id: source.id, by: -1) }
                        .disabled(index == 0)
                    Button("下移") { store.move(id: source.id, by: 1) }
                        .disabled(index == store.sources.count - 1)
                    Button("导出此源") { export(ids: [source.id]) }
                    Button("删除", role: .destructive) { store.remove(id: source.id) }
                }
            }
            .font(.subheadline)
        }
        .padding(.vertical, 10)
        .opacity(source.enabled ? 1 : 0.55)
    }

    // MARK: - 动作

    private func applyImport(_ data: Data) {
        let result = TTSSourceImporter.parse(data: data)
        var lines: [String] = []
        if !result.sources.isEmpty {
            let counts = store.importSources(result.sources)
            lines.append("已导入 \(result.sources.count) 个（新增 \(counts.added)、覆盖 \(counts.updated)）")
        }
        lines.append(contentsOf: result.errors)
        importMessage = lines.isEmpty ? "没有可导入的朗读源" : lines.joined(separator: "\n")
    }

    private func importFromFile(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values.fileSize, size > TTSSourceImporter.maxImportBytes {
                importMessage = "文件超过 2MB 上限，未导入"
                return
            }
            applyImport(try Data(contentsOf: url))
        } catch {
            importMessage = "读取文件失败：\(error.localizedDescription)"
        }
    }

    private func export(ids: [String]?) {
        guard let data = store.exportData(ids: ids) else {
            importMessage = "导出失败：没有可导出的朗读源"
            return
        }
        let name = ids?.count == 1 ? "tts-source.json" : "tts-sources.json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            exportFile = TTSSourceExportFile(url: url)
        } catch {
            importMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    private func runTest(_ source: ImportedTTSSource) async {
        testingID = source.id
        testMessage = nil
        testOK = false
        player?.stop()
        do {
            let data = try await ImportedTTSClient.fetchAudio(
                text: testSentence, voice: source.primaryVoice,
                rate: 0.5, source: source)
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
            let player = try AVAudioPlayer(data: data)
            self.player = player
            player.play()
            testMessage = "「\(source.name)」试听已播放"
            testOK = true
        } catch {
            testMessage = "「\(source.name)」试听失败：\(error.localizedDescription)"
        }
        testingID = nil
    }
}

struct TTSSourceExportFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

// MARK: - 粘贴导入

struct TTSSourcePasteImportView: View {
    let onImport: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("粘贴 HttpTTS JSON（单个对象或数组，上限 2MB）。坏条目会逐条提示，能导入的照常导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $text)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
                    }
                Button("从剪贴板填入") {
                    if let clipboard = UIPasteboard.general.string {
                        text = clipboard
                    }
                }
                .font(.subheadline)
            }
            .padding(16)
            .navigationTitle("粘贴导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        onImport(Data(text.utf8))
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - 网址导入

struct TTSSourceURLImportView: View {
    let onImport: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("朗读源 JSON 地址", text: $urlText, prompt: Text("https://…/tts.json"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    if let message {
                        Text(message).font(.caption).foregroundStyle(.red)
                    }
                } footer: {
                    Text("只下载这一个地址的内容（上限 2MB），解析后存本机。")
                }
            }
            .navigationTitle("网址导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(loading ? "下载中…" : "导入") {
                        Task { await download() }
                    }
                    .disabled(loading
                        || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func download() async {
        loading = true
        message = nil
        do {
            let data = try await TTSSourceImporter.fetchImportData(from: urlText)
            onImport(data)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }
}

// MARK: - 编辑

/// 编辑单个导入源：字段与 Legado HttpTTS 对齐；请求头用 JSON 文本编辑，
/// 音色一行一个。loginUrl/loginUi 只展示保存，不执行登录。
struct TTSSourceEditView: View {
    let onSave: (ImportedTTSSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ImportedTTSSource
    @State private var headersText: String
    @State private var voicesText: String
    @State private var message: String?

    init(source: ImportedTTSSource, onSave: @escaping (ImportedTTSSource) -> Void) {
        self.onSave = onSave
        var normalized = source
        if !["", "GET", "POST"].contains(normalized.method) { normalized.method = "" }
        if !["auto", "url", "playback"].contains(normalized.speedMode) {
            normalized.speedMode = "auto"
        }
        _draft = State(initialValue: normalized)
        let headerData = try? JSONSerialization.data(
            withJSONObject: source.headers, options: [.prettyPrinted, .sortedKeys])
        _headersText = State(initialValue: headerData
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
        _voicesText = State(initialValue: source.voices.joined(separator: "\n"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本") {
                    TextField("名称", text: $draft.name)
                    TextField("id（同 id 覆盖）", text: $draft.id)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("启用", isOn: $draft.enabled)
                }
                Section {
                    TextField("地址 / @js 脚本 / JS 表达式", text: $draft.url, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("请求方式", selection: $draft.method) {
                        Text("自动").tag("")
                        Text("GET").tag("GET")
                        Text("POST").tag("POST")
                    }
                    TextField("Content-Type", text: $draft.contentType, prompt: Text("留空默认 application/json"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("并发上限 concurrentRate", text: $draft.concurrentRate, prompt: Text("如 3 或 3/1000，留空默认 4"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("请求")
                } footer: {
                    Text("占位符 {{text}} 待读文本、{{voice}} 音色、{{rate}} 语速倍率、{{speakSpeed}} 语速整数；其余 {{表达式}} 按 JS 求值。")
                }
                Section("请求头（JSON）") {
                    TextEditor(text: $headersText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 72)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("请求体模板（POST 用）") {
                    TextEditor(text: $draft.body)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 64)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    TextField("parse 路径", text: $draft.parse, prompt: Text("如 data.url，留空自动判断"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("语速模式", selection: $draft.speedMode) {
                        Text("自动").tag("auto")
                        Text("传给服务（模板）").tag("url")
                        Text("播放变速").tag("playback")
                    }
                } header: {
                    Text("响应与语速")
                } footer: {
                    Text("自动：模板里有 {{rate}}/{{speakSpeed}} 就传给服务，否则合成后播放变速。")
                }
                Section("音色（一行一个）") {
                    TextEditor(text: $voicesText)
                        .frame(minHeight: 56)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("当前音色", text: $draft.voice, prompt: Text("留空用列表第一个"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("对话音色", text: $draft.dialogueVoice, prompt: Text("留空跟主音色"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if !draft.loginUrl.isEmpty || !draft.loginUi.isEmpty {
                    Section {
                        if !draft.loginUrl.isEmpty {
                            Text(draft.loginUrl).font(.caption).lineLimit(2)
                        }
                        if !draft.loginUi.isEmpty {
                            Text(draft.loginUi).font(.caption).lineLimit(3)
                        }
                    } header: {
                        Text("登录（只存不执行）")
                    } footer: {
                        Text("本期不执行登录流程；需要登录态请在请求头里带好凭据。")
                    }
                }
                if let message {
                    Section {
                        Text(message).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("编辑朗读源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
    }

    private func save() {
        var edited = draft
        edited.id = edited.id.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.name = edited.name.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.url = edited.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.id.isEmpty, !edited.name.isEmpty, !edited.url.isEmpty else {
            message = "id、名称、地址都不能为空"
            return
        }
        guard TTSSourceImporter.isAcceptableURL(edited.url) else {
            message = "地址须是 http/https、@js 脚本或 JS 表达式"
            return
        }
        let trimmedHeaders = headersText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHeaders.isEmpty || trimmedHeaders == "{}" {
            edited.headers = [:]
        } else if let data = trimmedHeaders.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var headers: [String: String] = [:]
            for (key, value) in object {
                if let text = value as? String, !text.isEmpty {
                    headers[key] = text
                } else if let number = value as? NSNumber {
                    headers[key] = number.stringValue
                }
            }
            edited.headers = headers
        } else {
            message = "请求头不是有效的 JSON 对象"
            return
        }
        edited.voices = voicesText
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        onSave(edited)
        dismiss()
    }
}
