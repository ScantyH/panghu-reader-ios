import AVFoundation
import Foundation

/// 通用 HTTP 音频引擎：HttpTTS / CustomTTS / MiMoTTS 三路共用。
/// 结构与 EdgeTTSEngine 完全一致（逐段拉音频、下一段预载、AVAudioPlayer 播放），
/// 只是拉取音频的办法由调用方以 fetcher 闭包注入：(文本, 音色, 语速) -> 音频字节。
/// 对话区分：段落含中文引号时用对话音色（留空则用主音色）。
/// 拉取失败回调 onError，由控制器回落系统语音；引擎本身不切换。
@MainActor
final class HTTPAudioTTSEngine: NSObject, TTSEngine {
    var onParagraphStarted: (@MainActor (Int) -> Void)?
    var onFinished: (@MainActor () -> Void)?
    var onError: (@MainActor (Error, Int) -> Void)?

    /// (文本, 音色, 语速) -> 音频字节；未设置时每段直接报未配置。
    var fetcher: ((String, String, Double) async throws -> Data)?
    var rate: Double = 0.5
    var voice: String = ""
    var dialogueVoice: String = ""
    var dialogueDistinction = true
    var prefetchNext = true

    private var queue: [(index: Int, text: String)] = []
    private var position = 0
    private var stopped = false
    private var paused = false
    private var player: AVAudioPlayer?
    private var playTask: Task<Void, Never>?
    private var prefetchTask: Task<(Int, Data), Error>?

    func start(paragraphs: [(index: Int, text: String)]) {
        stop()
        queue = paragraphs
        position = 0
        stopped = false
        paused = false
        playCurrent()
    }

    func pause() {
        paused = true
        player?.pause()
    }

    func resume() {
        paused = false
        player?.play()
    }

    func stop() {
        stopped = true
        paused = false
        playTask?.cancel()
        playTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        player?.stop()
        player = nil
        queue = []
        position = 0
    }

    private func voiceFor(_ text: String) -> String {
        if dialogueDistinction, !dialogueVoice.isEmpty, text.contains("“") {
            return dialogueVoice
        }
        return voice
    }

    private func playCurrent() {
        guard !stopped, position < queue.count else {
            if !stopped { onFinished?() }
            return
        }
        let item = queue[position]
        playTask = Task {
            do {
                let data = try await self.audioData(for: item)
                guard !self.stopped else { return }
                self.startPlayer(data: data, index: item.index)
                self.kickOffPrefetchIfNeeded()
            } catch {
                guard !self.stopped else { return }
                if error is CancellationError { return }
                self.onError?(error, item.index)
            }
        }
    }

    /// 本段音频：预载已到就直接用，否则现拉。
    private func audioData(for item: (index: Int, text: String)) async throws -> Data {
        if let task = prefetchTask {
            prefetchTask = nil
            let (fetchedIndex, fetchedData) = try await task.value
            if fetchedIndex == item.index { return fetchedData }
            // 预载的不是本段（不应发生）：丢掉，重新现拉。
        }
        return try await fetchAudio(for: item)
    }

    private func fetchAudio(for item: (index: Int, text: String)) async throws -> Data {
        guard let fetcher else { throw TTSServiceError.notConfigured("语音服务") }
        return try await fetcher(item.text, voiceFor(item.text), rate)
    }

    /// 本段开始播后，顺手把下一段的拉取跑起来，播完直接续上。
    private func kickOffPrefetchIfNeeded() {
        guard prefetchNext, !stopped, position + 1 < queue.count else { return }
        guard prefetchTask == nil else { return }
        let next = queue[position + 1]
        prefetchTask = Task {
            let data = try await self.fetchAudio(for: next)
            return (next.index, data)
        }
    }

    private func startPlayer(data: Data, index: Int) {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            self.player = player
            onParagraphStarted?(index)
            // 取音频期间被暂停：先不播，等 resume() 再播。
            if !paused { player.play() }
        } catch {
            onError?(error, index)
        }
    }
}

extension HTTPAudioTTSEngine: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard !self.stopped, self.player === player else { return }
            self.position += 1
            self.playCurrent()
        }
    }
}
