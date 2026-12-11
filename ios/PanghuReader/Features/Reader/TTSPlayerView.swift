import SwiftUI

/// 专用听书页：当前段落、播放控制、语速、选声、定时、听书设置。
/// 替代原来的 TTSControlView 简单浮层。
struct TTSPlayerView: View {
    @ObservedObject var tts: TTSController
    @StateObject private var serviceStore = TTSServiceStore()
    @ObservedObject private var sourceStore = TTSSourceStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var palette
    @State private var newRoleName = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if tts.usingFallback {
                        HStack(spacing: 8) {
                            Image(systemName: "wifi.slash")
                            Text("在线语音不可用，已切换系统语音")
                                .font(.subheadline)
                            Spacer()
                            Button("重试在线") { tts.retryOnlineVoice() }
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                    }
                    if let lastError = tts.lastError, !tts.usingFallback {
                        Text(lastError)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }

                    // 六期 listenControls 区域：段落/进度/控制进插槽，
                    // 下方语音与设置不动；无自定义文档时 fallback 原生不变。
                    LayoutAreaHost(
                        area: .listenControls,
                        slots: [
                            LayoutSlot("paragraph") { listenParagraph },
                            LayoutSlot("progress") { listenProgress },
                            LayoutSlot("controls") { listenControlsRow },
                        ],
                        context: listenLayoutContext
                    ) {
                        VStack(alignment: .leading, spacing: 18) {
                            listenParagraph
                            listenProgress
                            listenControlsRow
                        }
                    }

                    // 引擎与音色
                    VStack(alignment: .leading, spacing: 10) {
                        Text("语音").font(.caption).foregroundStyle(.secondary)
                        LabeledPickerRow(label: "引擎") {
                            Picker("引擎", selection: $tts.engineKind) {
                                ForEach(TTSEngineKind.allCases, id: \.self) { kind in
                                    Text(kind.displayName).tag(kind)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                        if tts.engineKind == .edge {
                            LabeledPickerRow(label: "在线音色") {
                                Picker("在线音色", selection: $tts.edgeVoiceName) {
                                    ForEach(EdgeTTSClient.chineseVoices) { voice in
                                        Text("\(voice.displayName) · \(voice.detail)").tag(voice.name)
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                            LabeledPickerRow(label: "对话音色") {
                                Picker("对话音色", selection: $tts.dialogueVoiceName) {
                                    ForEach(EdgeTTSClient.chineseVoices) { voice in
                                        Text("\(voice.displayName) · \(voice.detail)").tag(voice.name)
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                        } else if tts.engineKind == .http {
                            serviceConfigRow(
                                title: "HTTP 语音",
                                configured: serviceStore.http.isConfigured,
                                detail: serviceStore.http.urlTemplate.isEmpty
                                    ? "未配置服务地址" : serviceStore.http.urlTemplate
                            )
                        } else if tts.engineKind == .custom {
                            serviceConfigRow(
                                title: "自定义语音",
                                configured: serviceStore.custom.isConfigured,
                                detail: serviceStore.custom.url.isEmpty
                                    ? "未配置服务地址" : serviceStore.custom.url
                            )
                        } else if tts.engineKind == .imported {
                            importedConfigRow
                        } else if tts.engineKind == .mimo {
                            serviceConfigRow(
                                title: "MiMo 语音",
                                configured: serviceStore.mimo.isConfigured,
                                detail: serviceStore.mimo.apiKey.isEmpty
                                    ? "未填写 API Key" : "\(serviceStore.mimo.model) · \(serviceStore.mimo.voice)"
                            )
                        } else {
                            LabeledPickerRow(label: "系统音色") {
                                Picker("系统音色", selection: Binding(
                                    get: { tts.voiceIdentifier ?? "" },
                                    set: { tts.voiceIdentifier = $0.isEmpty ? nil : $0 }
                                )) {
                                    Text("系统默认").tag("")
                                    ForEach(tts.voices, id: \.identifier) { voice in
                                        Text("\(voice.name) · \(voice.language)").tag(voice.identifier)
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("语速")
                                Spacer()
                                Text(String(format: "%.2f", tts.rate)).foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            Slider(value: $tts.rate, in: 0.3...0.8, step: 0.05)
                        }
                        .padding(.horizontal, 4)
                    }

                    // 定时与续读
                    VStack(alignment: .leading, spacing: 10) {
                        Text("定时与续读").font(.caption).foregroundStyle(.secondary)
                        Picker("定时", selection: $tts.sleepMinutes) {
                            Text("关").tag(0)
                            Text("15 分钟").tag(15)
                            Text("30 分钟").tag(30)
                            Text("60 分钟").tag(60)
                        }
                        .pickerStyle(.segmented)
                        Toggle("本章结束停止", isOn: $tts.stopAtChapterEnd)
                        Toggle("连续朗读下一章", isOn: $tts.continuousReading)
                            .disabled(tts.stopAtChapterEnd)
                    }

                    // 多角色朗读
                    VStack(alignment: .leading, spacing: 10) {
                        Text("多角色朗读").font(.caption).foregroundStyle(.secondary)
                        Toggle("多角色片段化（旁白/对话分音色）", isOn: $tts.multiRoleEnabled)
                        if tts.multiRoleEnabled {
                            if let message = tts.scriptFallbackMessage {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            ForEach(tts.roles) { role in
                                roleRow(role)
                            }
                            HStack(spacing: 8) {
                                TextField("新角色名", text: $newRoleName)
                                    .textFieldStyle(.roundedBorder)
                                Button("添加角色") {
                                    tts.addRole(name: newRoleName)
                                    newRoleName = ""
                                }
                                .disabled(newRoleName.trimmingCharacters(in: .whitespaces).isEmpty
                                          || tts.roles.count >= 12)
                            }
                            HStack {
                                Button("恢复默认角色") { tts.resetRoles() }
                                    .font(.caption)
                                Spacer()
                                Text("音色留空时旁白跟主音色、其余跟对话音色")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Toggle("角色脚本（自定义分角色规则）", isOn: $tts.roleScriptEnabled)
                            if tts.roleScriptEnabled {
                                NavigationLink("编辑角色脚本…") {
                                    TTSRoleScriptEditorView(tts: tts)
                                }
                                .font(.subheadline)
                                if tts.roleScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text("脚本为空，当前用内置按引号分对话规则。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(14)
                    .background(palette.cardFill, in: RoundedRectangle(cornerRadius: 14))

                    // 听书设置
                    VStack(alignment: .leading, spacing: 10) {
                        Text("听书设置").font(.caption).foregroundStyle(.secondary)
                        Toggle("对话区分（对话换音色）", isOn: $tts.dialogueDistinction)
                            .disabled(tts.multiRoleEnabled)
                        if tts.multiRoleEnabled {
                            Text("多角色开启时对话区分由角色表接管。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if tts.engineKind.isOnlineEngine {
                            Toggle("预合成后续段落", isOn: $tts.prefetchNext)
                            if tts.prefetchNext {
                                Stepper("预合成段数：\(tts.preSynthesizeCount) 段",
                                        value: $tts.preSynthesizeCount, in: 1...5)
                                Toggle("片段拼接去静音", isOn: $tts.trimSilence)
                            }
                        }
                        Toggle("去静音段落（只含标点的段不读）", isOn: $tts.skipSilence)
                        Toggle("跟读高亮（读到哪段亮哪段）", isOn: $tts.followReading)
                    }

                    Text(tts.engineKind == .system
                         ? "系统语音无需联网。锁屏后仍会继续播放。"
                         : "在线语音需联网；无网或失败时自动回落系统语音。锁屏后仍会继续播放。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .readerCSSRegion(.tts, part: "body", extra: ["speaking": tts.speaking ? "1" : "0", "paused": tts.paused ? "1" : "0", "engine": tts.engineKind.rawValue])
            }
            .background(palette.base)
            .navigationTitle("听书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .onAppear { serviceStore.reload() }
    }

    private var listenLayoutContext: LayoutContext {
        var context = LayoutContext(area: .listenControls)
        context.params = [
            "speaking": .bool(tts.speaking),
            "paused": .bool(tts.paused),
            "currentText": .string(tts.currentText),
            "readParagraphs": .number(Double(tts.readParagraphCount)),
            "totalParagraphs": .number(Double(tts.totalParagraphs)),
        ]
        return context
    }

    @ViewBuilder
    private var listenParagraph: some View {
                    // 当前段落
                    VStack(alignment: .leading, spacing: 10) {
                        if !tts.previousText.isEmpty {
                            Text(tts.previousText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text(tts.currentText.isEmpty ? (tts.speaking ? "正在准备…" : "还没有开始朗读") : tts.currentText)
                            .font(.title3)
                            .lineSpacing(6)
                            .foregroundStyle(tts.currentText.isEmpty ? .secondary : .primary)
                        if tts.multiRoleEnabled, !tts.currentSegmentText.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                Text(tts.currentRoleName)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(palette.cardFill, in: Capsule())
                                Text(tts.currentSegmentText)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !tts.nextText.isEmpty {
                            Text(tts.nextText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(palette.cardFill, in: RoundedRectangle(cornerRadius: 14))

    }

    @ViewBuilder
    private var listenProgress: some View {
                    // 进度
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(tts.totalParagraphs > 0
                                 ? "第 \(tts.readParagraphCount) 段 / 共 \(tts.totalParagraphs) 段"
                                 : "本章")
                            Spacer()
                            if tts.speaking {
                                Text(tts.paused ? "已暂停" : "朗读中")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("已停止")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.caption)
                        ProgressView(value: tts.totalParagraphs > 0
                                     ? Double(tts.readParagraphCount) / Double(tts.totalParagraphs) : 0)
                    }

    }

    @ViewBuilder
    private var listenControlsRow: some View {
                    // 播放控制
                    HStack(spacing: 24) {
                        Spacer()
                        Button { tts.previousParagraph() } label: {
                            Image(systemName: "backward.end.fill")
                                .font(.system(size: 22))
                                .frame(width: 52, height: 52)
                                .background(.thinMaterial, in: Circle())
                        }
                        .disabled(!tts.speaking)
                        Button {
                            if tts.paused { tts.resume() } else { tts.pause() }
                        } label: {
                            Image(systemName: tts.paused ? "play.fill" : "pause.fill")
                                .font(.system(size: 28))
                                .frame(width: 68, height: 68)
                                .background(.thinMaterial, in: Circle())
                        }
                        .disabled(!tts.speaking)
                        Button { tts.nextParagraph() } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 22))
                                .frame(width: 52, height: 52)
                                .background(.thinMaterial, in: Circle())
                        }
                        .disabled(!tts.speaking)
                        Button { tts.stop() } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 22))
                                .frame(width: 52, height: 52)
                                .background(.thinMaterial, in: Circle())
                        }
                        .disabled(!tts.speaking)
                        Spacer()
                    }

    }

    /// 导入朗读源状态行：显示选中源，入口直达管理页（选中/导入/试听）。
    @ViewBuilder
    private var importedConfigRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("导入朗读源")
                    .font(.caption)
                Spacer()
                NavigationLink("管理…") { TTSSourceManageView() }
                    .font(.subheadline)
            }
            if let source = sourceStore.selectedSource {
                Text(source.enabled ? source.name : "\(source.name)（已停用，朗读将回落系统语音）")
                    .font(.caption)
                    .foregroundStyle(source.enabled ? Color.secondary : Color.red)
                    .lineLimit(1)
            } else {
                Text("尚未选择朗读源，去管理页导入并选中")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    /// 三路新引擎的配置状态行：没配好时提示去配置，配好了显示当前地址/模型。
    @ViewBuilder
    private func serviceConfigRow(title: String, configured: Bool, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption)
                Spacer()
                NavigationLink("配置…") { TTSServiceSettingsView() }
                    .font(.subheadline)
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(configured ? Color.secondary : Color.red)
                .lineLimit(1)
        }
    }
}

extension TTSPlayerView {
    /// 角色行：名字可改、音色按当前引擎选（Edge/系统下拉，HTTP 类填音色名），
    /// 旁白与对话不可删，其余角色可删。改动即时持久化并失效预合成缓存。
    @ViewBuilder
    fileprivate func roleRow(_ role: TTSRole) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("角色名", text: Binding(
                    get: { role.name },
                    set: { var updated = role; updated.name = $0; tts.updateRole(updated) }
                ))
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: 110)
                Spacer()
                if !role.isLocked {
                    Button(role: .destructive) {
                        tts.removeRole(id: role.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .font(.caption)
                }
            }
            if tts.engineKind == .edge {
                Picker("音色", selection: Binding(
                    get: { role.voice },
                    set: { var updated = role; updated.voice = $0; tts.updateRole(updated) }
                )) {
                    Text(role.isNarration ? "跟随主音色" : "跟随对话音色").tag("")
                    if !role.voice.isEmpty,
                       !EdgeTTSClient.chineseVoices.contains(where: { $0.name == role.voice }) {
                        Text("当前：\(role.voice)（非在线音色，朗读时跟随）").tag(role.voice)
                    }
                    ForEach(EdgeTTSClient.chineseVoices) { voice in
                        Text("\(voice.displayName) · \(voice.detail)").tag(voice.name)
                    }
                }
                .pickerStyle(.menu)
            } else if tts.engineKind == .system {
                Picker("音色", selection: Binding(
                    get: { role.voice },
                    set: { var updated = role; updated.voice = $0; tts.updateRole(updated) }
                )) {
                    Text("跟随主音色（音调区分）").tag("")
                    if !role.voice.isEmpty, !tts.voices.contains(where: { $0.identifier == role.voice }) {
                        Text("当前：\(role.voice)（非系统音色，朗读时跟随）").tag(role.voice)
                    }
                    ForEach(tts.voices, id: \.identifier) { voice in
                        Text("\(voice.name) · \(voice.language)").tag(voice.identifier)
                    }
                }
                .pickerStyle(.menu)
            } else {
                TextField("音色名（留空跟随）", text: Binding(
                    get: { role.voice },
                    set: { var updated = role; updated.voice = $0; tts.updateRole(updated) }
                ))
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline)
            }
        }
        .padding(.vertical, 4)
    }
}

/// 角色脚本编辑页：约定说明、示例、测试、清空。保存即持久化；
/// 脚本出错朗读时自动回退内置规则并在听书页提示，不中断。
private struct TTSRoleScriptEditorView: View {
    @ObservedObject var tts: TTSController
    @State private var draft = ""
    @State private var testMessage: String?
    @State private var testOK = false
    private let sample = "他推开门，说道：“你终于来了。”她笑了笑：“等你很久了。”"

    var body: some View {
        Form {
            Section {
                Text("约定：脚本里定义 splitRoles(text)，返回 [{role, text}] 数组，role 只能用角色表里的 id（narration / dialogue / male / female 及你新增的角色）。每段朗读前调用一次；脚本出错、返回不合法时自动回退内置按引号分对话规则。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("脚本") {
                TextEditor(text: $draft)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 220)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                HStack {
                    Button("填入示例") { draft = TTSRoleSplitter.exampleScript }
                    Spacer()
                    Button("清空", role: .destructive) { draft = "" }
                }
                .font(.subheadline)
            }
            Section("测试") {
                Text("样例：\(sample)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("用样例测试") { runTest() }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let testMessage {
                    Text(testMessage)
                        .font(.caption)
                        .foregroundStyle(testOK ? Color.green : Color.red)
                }
            }
            Section {
                Button("保存脚本") {
                    tts.roleScript = draft
                    testMessage = "已保存，下一段起生效；已预合成的后续段已失效重合成。"
                    testOK = true
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .navigationTitle("角色脚本")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft = tts.roleScript }
    }

    private func runTest() {
        switch TTSRoleSplitter.testScript(draft, sample: sample, config: tts.multiRoleConfig) {
        case .success(let raw):
            testOK = true
            testMessage = "切分成功：" + raw.map { "[\($0.roleID)] \($0.text)" }.joined(separator: " ")
        case .failure(let message):
            testOK = false
            testMessage = "\(message)；朗读时会回退内置规则。"
        }
    }
}

private struct LabeledPickerRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack {
            Text(label)
                .font(.caption)
            Spacer()
            content()
        }
    }
}
