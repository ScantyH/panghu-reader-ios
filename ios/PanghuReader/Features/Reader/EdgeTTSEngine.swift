import AVFoundation
import Foundation

/// Edge 在线语音引擎：合成/预合成/播放骨架在 AudioQueueTTSEngine，
/// 这里只管 SSML 怎么拼、片段用哪个音色。
/// 多角色开：逐片段请求（角色音色优先，留空旁白跟主音色、其余跟对话音色），骨架拼接去静音；
/// 多角色关：旧路径，整段 SSML 按引号切片、对话音色/主音色一次合成，行为不变。
@MainActor
final class EdgeTTSEngine: AudioQueueTTSEngine {
    var voiceName: String = "zh-CN-XiaoxiaoNeural"
    var dialogueVoiceName: String = "zh-CN-YunyangNeural"

    private let client = EdgeTTSClient()

    override func fetchLegacyParagraph(text: String) async throws -> Data {
        let ssml = EdgeTTSClient.ssml(
            for: text,
            voice: voiceName,
            dialogueVoice: dialogueVoiceName,
            dialogueDistinction: dialogueDistinction,
            rate: rate
        )
        return try await client.fetchAudio(ssml: ssml)
    }

    override func fetchSegment(text: String, role: TTSRole?) async throws -> Data {
        let ssml = EdgeTTSClient.ssml(
            for: text,
            voice: voice(for: role),
            dialogueVoice: nil,
            dialogueDistinction: false,
            rate: rate
        )
        return try await client.fetchAudio(ssml: ssml)
    }

    private func voice(for role: TTSRole?) -> String {
        guard let role else { return voiceName }
        // 角色音色填了且是已知 Edge 音色才用；填的是别家音色名时回退，避免整段合成失败。
        if !role.voice.isEmpty, EdgeTTSClient.chineseVoices.contains(where: { $0.name == role.voice }) {
            return role.voice
        }
        if role.isNarration { return voiceName }
        return dialogueVoiceName
    }
}
