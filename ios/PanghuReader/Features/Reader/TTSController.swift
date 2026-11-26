import AVFoundation
import Foundation

/// 系统 TTS 朗读：按段落排队，支持暂停/继续/停止和语速调节。
@MainActor
final class TTSController: NSObject, ObservableObject {
    @Published private(set) var speaking = false
    @Published private(set) var paused = false
    @Published private(set) var currentText = ""
    @Published var rate: Double = 0.5 {
        didSet { UserDefaults.standard.set(rate, forKey: "tts.rate") }
    }
    @Published var voiceIdentifier: String? = nil {
        didSet { UserDefaults.standard.set(voiceIdentifier ?? "", forKey: "tts.voice") }
    }

    var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var queue: [String] = []
    private var index = 0

    override init() {
        super.init()
        rate = UserDefaults.standard.object(forKey: "tts.rate") as? Double ?? 0.5
        let storedVoice = UserDefaults.standard.string(forKey: "tts.voice") ?? ""
        voiceIdentifier = storedVoice.isEmpty ? nil : storedVoice
        synthesizer.delegate = self
    }

    func start(texts: [String]) {
        let cleaned = texts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        stop()
        queue = cleaned
        index = 0
        speaking = true
        paused = false
        activateSession()
        speakNext()
    }

    func pause() {
        guard speaking, !paused else { return }
        synthesizer.pauseSpeaking(at: .immediate)
        paused = true
    }

    func resume() {
        guard speaking, paused else { return }
        synthesizer.continueSpeaking()
        paused = false
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        queue = []
        index = 0
        speaking = false
        paused = false
        currentText = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func speakNext() {
        guard index < queue.count else {
            speaking = false
            paused = false
            currentText = ""
            return
        }
        let text = queue[index]
        currentText = text
        let utterance = AVSpeechUtterance(string: text)
        if let voiceIdentifier,
           let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        }
        utterance.rate = Float(min(0.8, max(0.3, rate)))
        utterance.pitchMultiplier = 1.0
        synthesizer.speak(utterance)
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }
}

extension TTSController: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.speaking else { return }
            self.index += 1
            self.speakNext()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if self.speaking {
                self.speaking = false
                self.paused = false
                self.currentText = ""
            }
        }
    }
}
