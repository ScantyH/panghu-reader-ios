import SwiftUI

/// 专用听书页：当前段落、播放控制、语速、选声、定时、听书设置。
/// 替代原来的 TTSControlView 简单浮层。
struct TTSPlayerView: View {
    @ObservedObject var tts: TTSController
    @StateObject private var serviceStore = TTSServiceStore()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var palette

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

                    // 听书设置
                    VStack(alignment: .leading, spacing: 10) {
                        Text("听书设置").font(.caption).foregroundStyle(.secondary)
                        Toggle("对话区分（对话换音色）", isOn: $tts.dialogueDistinction)
                        if tts.engineKind.isOnlineEngine {
                            Toggle("预载下一段", isOn: $tts.prefetchNext)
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
