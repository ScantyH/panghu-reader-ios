import AVFoundation
import Foundation

/// 朗读引擎：按段落顺序朗读，回调段落开始 / 全部读完 / 出错。
/// 控制器（TTSController）只通过这三个回调驱动状态，引擎本身不碰 UI。
/// 回调都是 @MainActor，引擎在主线程调用，控制器直接更新状态。
protocol TTSEngine: AnyObject {
    var onParagraphStarted: (@MainActor (Int) -> Void)? { get set }
    var onFinished: (@MainActor () -> Void)? { get set }
    var onError: (@MainActor (Error, Int) -> Void)? { get set }
    func start(paragraphs: [(index: Int, text: String)])
    func pause()
    func resume()
    func stop()
}

/// 系统语音引擎：AVSpeechSynthesizer 按段排队。
/// 原 TTSController 里的合成逻辑原样搬过来，只加段落回调。
@MainActor
final class SystemTTSEngine: NSObject, TTSEngine {
    var onParagraphStarted: (@MainActor (Int) -> Void)?
    var onFinished: (@MainActor () -> Void)?
    var onError: (@MainActor (Error, Int) -> Void)?

    var rate: Double = 0.5
    var voiceIdentifier: String?
    var dialogueDistinction = false

    private let synthesizer = AVSpeechSynthesizer()
    private var queue: [(index: Int, text: String)] = []
    private var position = 0
    private var stopped = false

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
    }

    private func speakNext() {
        guard !stopped, position < queue.count else {
            if !stopped { onFinished?() }
            return
        }
        let item = queue[position]
        onParagraphStarted?(item.index)
        let utterance = AVSpeechUtterance(string: item.text)
        if let voiceIdentifier,
           let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        }
        utterance.rate = Float(min(0.8, max(0.3, rate)))
        // 对话区分：含中文引号的段落略微抬高音调。
        utterance.pitchMultiplier = dialogueDistinction && item.text.contains("“") ? 1.2 : 1.0
        synthesizer.speak(utterance)
    }
}

extension SystemTTSEngine: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard !self.stopped else { return }
            self.position += 1
            self.speakNext()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        // stop() 触发的取消不处理；异常取消按读完当前段、继续下一段。
        Task { @MainActor in
            guard !self.stopped else { return }
            self.position += 1
            self.speakNext()
        }
    }
}
