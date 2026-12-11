import AVFoundation
import SwiftUI

/// 三路 TTS 的配置页：HttpTTS / CustomTTS / MiMoTTS。
/// 地址、Key、token 全部由用户在这里输入，存在本机设置里，不写进代码、不进仓库。
/// 每路都有“试听”：用当前配置合成一句试听文本，播出来确认服务可用。
struct TTSServiceSettingsView: View {
    @StateObject private var store = TTSServiceStore()
    @ObservedObject private var sourceStore = TTSSourceStore.shared
    @State private var player: AVAudioPlayer?
    @State private var testMessage: String?
    @State private var testOK = false
    @State private var testingService: String?
    @State private var lastTestedService: String?

    private let testSentence = "你好，这是一段试听，确认语音服务工作正常。"

    var body: some View {
        Form {
            Section {
                Text("地址、Key 只存在本机设置里，不会上传、不会进仓库。试听成功后再去听书页切换引擎。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            importedSection
            httpSection
            customSection
            mimoSection
        }
        .navigationTitle("语音服务")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 导入朗读源

    /// 五期：HttpTTS 兼容导入源的管理入口与选中；与下面三路并存不迁移，
    /// 听书页引擎切到「导入朗读源」时用这里选中的那一个。
    private var importedSection: some View {
        Section {
            if sourceStore.sources.isEmpty {
                Text("还没有导入朗读源")
                    .foregroundStyle(.secondary)
            } else {
                Picker("当前朗读源", selection: Binding(
                    get: { sourceStore.selectedID ?? "" },
                    set: { if !$0.isEmpty { sourceStore.select(id: $0) } }
                )) {
                    Text("未选择").tag("")
                    ForEach(sourceStore.sources) { source in
                        Text(source.enabled ? source.name : "\(source.name)（已停用）")
                            .tag(source.id)
                    }
                }
            }
            NavigationLink("管理导入朗读源…") {
                TTSSourceManageView()
            }
        } header: {
            Text("导入朗读源")
        } footer: {
            Text("兼容开源阅读 HttpTTS：粘贴 JSON、网址或文件导入，多源管理与试听在管理页。导入内容只存本机；选中后去听书页把引擎切到「导入朗读源」。")
        }
    }

    // MARK: - HttpTTS

    private var httpSection: some View {
        Section {
            TextField("服务地址", text: $store.http.urlTemplate, prompt: Text("https://<你的服务地址>/tts?text={{text}}"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Picker("请求方式", selection: $store.http.method) {
                Text("GET").tag("GET")
                Text("POST").tag("POST")
            }
            TextField("音色", text: $store.http.voice, prompt: Text("留空则不传音色"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Text(HttpTTSConfig.placeholderHint)
                .font(.caption)
                .foregroundStyle(.secondary)
            testRow(service: "http", configured: store.http.isConfigured) {
                try await HttpTTSClient.fetchAudio(text: testSentence, voice: store.http.voice, config: store.http)
            }
        } header: {
            Text("HTTP 语音")
        } footer: {
            Text("地址里用 {{text}} 放待读文本；GET 直接取地址返回的音频，POST 发 {\"text\": \"...\"} 取返回的音频。")
        }
    }

    // MARK: - CustomTTS

    private var customSection: some View {
        Section {
            TextField("服务地址", text: $store.custom.url, prompt: Text("https://<你的服务地址>/api/tts"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Picker("请求方式", selection: $store.custom.method) {
                Text("GET").tag("GET")
                Text("POST").tag("POST")
            }
            TextField("音色", text: $store.custom.voice, prompt: Text("留空则不传音色"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("对话音色", text: $store.custom.dialogueVoice, prompt: Text("留空则用主音色"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            VStack(alignment: .leading, spacing: 4) {
                Text("附加请求头")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(store.custom.headers.indices, id: \.self) { index in
                    HStack {
                        TextField("名称", text: $store.custom.headers[index].name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("值", text: $store.custom.headers[index].value)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(role: .destructive) {
                            store.custom.headers.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                    }
                }
                Button("添加请求头") {
                    store.custom.headers.append(TTSHTTPHeader(name: "", value: ""))
                }
                .font(.subheadline)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("请求体模板（POST 用）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $store.custom.bodyTemplate)
                    .frame(minHeight: 64)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text(CustomTTSConfig.placeholderHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("留空时默认发 \(CustomTTSConfig.defaultBodyTemplate)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("响应解析", selection: $store.custom.responseMode) {
                ForEach(CustomTTSResponseMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            if store.custom.responseMode == .jsonBase64 {
                TextField("音频字段", text: $store.custom.jsonAudioKey, prompt: Text("data"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            testRow(service: "custom", configured: store.custom.isConfigured) {
                try await CustomTTSClient.fetchAudio(
                    text: testSentence, voice: store.custom.voice, config: store.custom, rate: 0.5)
            }
        } header: {
            Text("自定义语音")
        } footer: {
            Text("请求体模板里的 {{text}} / {{voice}} / {{rate}} 会在发请求时替换；响应选“原始音频”直接播返回的字节，选“JSON 里的 Base64 音频”按音频字段取 base64 解码。")
        }
    }

    // MARK: - MiMoTTS

    private var mimoSection: some View {
        Section {
            SecureField("API Key", text: $store.mimo.apiKey, prompt: Text("在小米 MiMo 开放平台获取"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("接口地址", text: $store.mimo.baseURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("模型", text: $store.mimo.model, prompt: Text("mimo-v2.5-tts"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("音色", text: $store.mimo.voice, prompt: Text("mimo_default"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("对话音色", text: $store.mimo.dialogueVoice, prompt: Text("留空则用主音色"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Picker("音频格式", selection: $store.mimo.format) {
                Text("MP3").tag("mp3")
                Text("WAV").tag("wav")
            }
            testRow(service: "mimo", configured: store.mimo.isConfigured) {
                try await MiMoTTSClient.fetchAudio(text: testSentence, voice: store.mimo.voice, config: store.mimo)
            }
        } header: {
            Text("MiMo 语音")
        } footer: {
            Text("小米 MiMo 的 OpenAI 兼容接口（chat completions 音频输出），需要你自己的 API Key，存在本机设置里。")
        }
    }

    // MARK: - 试听

    @ViewBuilder
    private func testRow(
        service: String,
        configured: Bool,
        fetch: @escaping () async throws -> Data
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button("试听") {
                    Task { await runTest(service: service, fetch: fetch) }
                }
                .disabled(!configured || testingService != nil)
                if testingService == service {
                    ProgressView()
                }
            }
            if lastTestedService == service, let testMessage {
                Text(testMessage)
                    .font(.caption)
                    .foregroundStyle(testOK ? Color.secondary : Color.red)
            }
        }
    }

    private func runTest(service: String, fetch: @escaping () async throws -> Data) async {
        testingService = service
        testMessage = nil
        testOK = false
        lastTestedService = nil
        player?.stop()
        do {
            let data = try await fetch()
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
            let player = try AVAudioPlayer(data: data)
            self.player = player
            player.play()
            testMessage = "试听已播放"
            testOK = true
        } catch {
            testMessage = error.localizedDescription
            testOK = false
        }
        lastTestedService = service
        testingService = nil
    }
}
