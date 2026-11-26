import SwiftUI

struct TTSControlView: View {
    @ObservedObject var tts: TTSController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                ScrollView {
                    Text(tts.currentText.isEmpty ? "还没有开始朗读" : tts.currentText)
                        .font(.body)
                        .foregroundStyle(tts.currentText.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .frame(maxHeight: 180)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

                HStack(spacing: 28) {
                    Button {
                        if tts.paused { tts.resume() } else { tts.pause() }
                    } label: {
                        Image(systemName: tts.paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 26))
                            .frame(width: 56, height: 56)
                            .background(.thinMaterial, in: Circle())
                    }
                    .disabled(!tts.speaking)
                    Button {
                        tts.stop()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 24))
                            .frame(width: 56, height: 56)
                            .background(.thinMaterial, in: Circle())
                    }
                    .disabled(!tts.speaking)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("音色")
                        Spacer()
                    }
                    .font(.caption)
                    Picker("音色", selection: Binding(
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

                Text("使用系统中文语音朗读；锁屏后仍会继续播放。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle("朗读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
