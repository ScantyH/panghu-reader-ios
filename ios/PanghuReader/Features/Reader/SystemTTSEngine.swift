import AVFoundation
import Foundation

/// 朗读引擎：按段落顺序朗读，回调段落开始 / 片段开始 / 全部读完 / 出错。
/// 控制器（TTSController）只通过回调驱动状态，引擎本身不碰 UI。
/// 回调都是 @MainActor，引擎在主线程调用，控制器直接更新状态。
protocol TTSEngine: AnyObject {
    var onParagraphStarted: (@MainActor (Int) -> Void)? { get set }
    /// 多角色片段开始（跟读片段对齐）；旧整段模式也会报一个旁白片段。
    var onSegmentStarted: (@MainActor (TTSSegment) -> Void)? { get set }
    /// 角色脚本出错已回退内置规则时报原因，不中断朗读。
    var onScriptFallback: (@MainActor (String) -> Void)? { get set }
    var onFinished: (@MainActor () -> Void)? { get set }
    var onError: (@MainActor (Error, Int) -> Void)? { get set }
    var multiRoleConfig: TTSMultiRoleConfig { get set }
    func start(paragraphs: [(index: Int, text: String)])
    func pause()
    func resume()
    func stop()
    /// 丢弃已预合成的后续段（换音色/语速/角色/脚本、暂停时由控制器调用）。
    func invalidatePrefetch()
}

/// 系统语音引擎：AVSpeechSynthesizer 按段排队；多角色开时一段切多片段逐个排队，
/// 每片段可绑不同系统音色，未绑音色靠音调区分（男声低、女声/对话高）。
/// 系统语音合成在本机即时完成，无预合成缓存，invalidatePrefetch 为空操作。
@MainActor
final class SystemTTSEngine: NSObject, TTSEngine {
    var onParagraphStarted: (@MainActor (Int) -> Void)?
    var onSegmentStarted: (@MainActor (TTSSegment) -> Void)?
    var onScriptFallback: (@MainActor (String) -> Void)?
    var onFinished: (@MainActor () -> Void)?
    var onError: (@MainActor (Error, Int) -> Void)?

    var rate: Double = 0.5
    var voiceIdentifier: String?
    var dialogueDistinction = false
    var multiRoleConfig = TTSMultiRoleConfig()

    private let synthesizer = AVSpeechSynthesizer()
    private var queue: [(index: Int, text: String)] = []
    private var position = 0
    private var stopped = true
    /// 当前段还剩几个片段没读完；归零才进下一段。
    private var remainingSegments = 0
    private var segmentByUtterance: [ObjectIdentifier: TTSSegment] = [:]

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func start(paragraphs: [(index: Int, text: String)]) {
        stop()
        queue = paragraphs
        position = 0
        stopped = false
        speakNext()
    }

    func pause() {
        synthesizer.pauseSpeaking(at: .immediate)
    }

    func resume() {
        synthesizer.continueSpeaking()
    }

    func stop() {
        stopped = true
        synthesizer.stopSpeaking(at: .immediate)
        queue = []
        position = 0
        remainingSegments = 0
        segmentByUtterance = [:]
    }

    func invalidatePrefetch() {
        // 系统语音无预合成缓存；新设置从下一段起生效（当前段片段已排队）。
    }

    private func speakNext() {
        guard !stopped, position < queue.count else {
            if !stopped { onFinished?() }
            return
        }
        let item = queue[position]
        let segments: [TTSSegment]
        if multiRoleConfig.enabled {
            let split = TTSRoleSplitter.split(paragraphIndex: item.index, text: item.text, config: multiRoleConfig)
            if let scriptError = split.scriptError { onScriptFallback?(scriptError) }
            segments = split.segments
            onParagraphStarted?(item.index)
        } else {
            segments = [TTSSegment(paragraphIndex: item.index, segmentIndex: 0,
                                   roleID: TTSRole.narrationID, roleName: "旁白", text: item.text)]
            onParagraphStarted?(item.index)
            onSegmentStarted?(segments[0])
        }
        remainingSegments = segments.count
        for segment in segments {
            let utterance = AVSpeechUtterance(string: segment.text)
            utterance.voice = voice(for: segment)
            utterance.rate = Float(min(0.8, max(0.3, rate)))
            utterance.pitchMultiplier = pitch(for: segment, paragraphText: item.text)
            segmentByUtterance[ObjectIdentifier(utterance)] = segment
            synthesizer.speak(utterance)
        }
    }

    private func voice(for segment: TTSSegment) -> AVSpeechSynthesisVoice? {
        // 角色绑了系统音色（identifier）且本机有，才用；否则跟主音色。
        if multiRoleConfig.enabled,
           let role = multiRoleConfig.role(id: segment.roleID), !role.voice.isEmpty,
           let voice = AVSpeechSynthesisVoice(identifier: role.voice) {
            return voice
        }
        if let voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            return voice
        }
        return AVSpeechSynthesisVoice(language: "zh-CN")
    }

    private func pitch(for segment: TTSSegment, paragraphText: String) -> Float {
        guard dialogueDistinction || multiRoleConfig.enabled else { return 1.0 }
        if multiRoleConfig.enabled {
            switch segment.roleID {
            case TTSRole.maleID: return 0.85
            case TTSRole.femaleID: return 1.15
            case TTSRole.dialogueID: return 1.2
            case TTSRole.narrationID: return 1.0
            default: return 1.1
            }
        }
        // 旧行为：含中文引号的段落略微抬高音调。
        return paragraphText.contains("“") ? 1.2 : 1.0
    }

    private func utteranceEnded(_ utterance: AVSpeechUtterance) {
        // stop() 已清空映射：旧 utterance 的取消回调不属于当前段，直接忽略，
        // 避免重启后旧回调把新段的剩余片段数扣错。
        guard segmentByUtterance.removeValue(forKey: ObjectIdentifier(utterance)) != nil,
              !stopped else { return }
        remainingSegments -= 1
        guard remainingSegments <= 0 else { return }
        position += 1
        speakNext()
    }
}

extension SystemTTSEngine: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard !self.stopped, self.multiRoleConfig.enabled,
                  let segment = self.segmentByUtterance[ObjectIdentifier(utterance)] else { return }
            self.onSegmentStarted?(segment)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.utteranceEnded(utterance) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        // stop() 触发的取消不处理（stopped 已置位）；异常取消按读完当前片段继续。
        Task { @MainActor in self.utteranceEnded(utterance) }
    }
}
