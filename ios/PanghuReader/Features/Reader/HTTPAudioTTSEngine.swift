import AVFoundation
import Foundation

/// 通用 HTTP 音频引擎：HttpTTS / CustomTTS / MiMoTTS 三路共用。
/// 合成/预合成/播放骨架在 AudioQueueTTSEngine，这里只管片段音色怎么选，
/// 拉取办法由调用方以 fetcher 闭包注入：(文本, 音色, 语速) -> 音频字节。
/// 多角色开：逐片段请求（角色音色优先，留空旁白跟主音色、其余跟对话音色）；
/// 多角色关：旧粒度，整段含引号即整段对话音色，行为不变。
@MainActor
final class HTTPAudioTTSEngine: AudioQueueTTSEngine {
    /// (文本, 音色, 语速) -> 音频字节；未设置时每段直接报未配置。
    var fetcher: ((String, String, Double) async throws -> Data)?
    var voice: String = ""
    var dialogueVoice: String = ""

    override func fetchSegment(text: String, role: TTSRole?) async throws -> Data {
        guard let fetcher else { throw TTSServiceError.notConfigured("语音服务") }
        return try await fetcher(text, voice(for: role, text: text), rate)
    }

    private func voice(for role: TTSRole?, text: String) -> String {
        guard let role else {
            // 旧整段粒度：含中文引号用对话音色（留空则主音色）。
            if dialogueDistinction, !dialogueVoice.isEmpty, text.contains("“") {
                return dialogueVoice
            }
            return voice
        }
        if !role.voice.isEmpty { return role.voice }
        if role.isNarration || dialogueVoice.isEmpty { return voice }
        return dialogueVoice
    }
}
