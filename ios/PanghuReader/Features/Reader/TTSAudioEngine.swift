import AVFoundation
import Foundation

/// 在线音频引擎共用骨架（Edge / HTTP / 自定义 / MiMo）：逐段合成、预合成后续段、
/// 多角色片段逐个请求后拼接去静音、AVAudioPlayer 播放。
/// 子类只实现 fetchSegment（一个片段用哪个音色怎么拉）与 legacy 整段拉法。
/// 拉取失败回调 onError，由控制器回落系统语音；引擎本身不切换。
///
/// 预合成缓存失效口径：
/// - 切章/跳段/停止：stop() 全清（控制器切章会新建引擎，旧缓存随引擎丢弃）；
/// - 暂停：清掉已预合成的后续段与在途任务，当前段播放器保留，恢复时重新预合成；
/// - 换音色/语速/角色表/脚本/多角色开关：控制器注入新配置时 invalidatePrefetch()，
///   已按旧设置合成的后续段全部丢弃，当前段播完后按新设置合成。
@MainActor
class AudioQueueTTSEngine: NSObject, TTSEngine {
    var onParagraphStarted: (@MainActor (Int) -> Void)?
    var onSegmentStarted: (@MainActor (TTSSegment) -> Void)?
    var onScriptFallback: (@MainActor (String) -> Void)?
    var onFinished: (@MainActor () -> Void)?
    var onError: (@MainActor (Error, Int) -> Void)?

    var rate: Double = 0.5 {
        didSet { applyPlaybackRateToCurrentPlayer() }
    }
    /// 服务端不吃语速的引擎（HTTP/MiMo）靠播放变速生效；
    /// Edge/自定义/导入源已在合成侧变速，保持 false 防双重变速。
    var appliesPlaybackRate = false
    var dialogueDistinction = true
    /// 预合成开关（旧「预载下一段」key，语义扩为预合成后续 N 段）。
    var prefetchNext = true
    var multiRoleConfig = TTSMultiRoleConfig()

    struct PreparedParagraph {
        var datas: [Data]
        var segments: [TTSSegment]
        /// 拼接播放时每片段起始秒数；顺序播放时为空，靠逐个播放器回调对齐。
        var segmentStartTimes: [Double]
    }

    private var queue: [(index: Int, text: String)] = []
    private var position = 0
    private var stopped = true
    private var paused = false
    private var player: AVAudioPlayer?
    private var currentPrepared: PreparedParagraph?
    private var currentDataIndex = 0
    private var announcedSegmentIndex = -1
    private var playTask: Task<Void, Never>?
    private var segmentPollTask: Task<Void, Never>?
    private var cache: [Int: PreparedParagraph] = [:]
    private var prepareTasks: [Int: Task<PreparedParagraph, Error>] = [:]
    private var cacheGeneration = 0

    /// 子类实现：拉一个片段的音频。role 为 nil 表示旧整段模式（多角色关）。
    func fetchSegment(text: String, role: TTSRole?) async throws -> Data {
        throw TTSServiceError.notConfigured("语音服务")
    }

    /// 多角色关时的整段拉法，默认走 fetchSegment(nil)；Edge 覆盖为 SSML 对话切片旧路径。
    func fetchLegacyParagraph(text: String) async throws -> Data {
        try await fetchSegment(text: text, role: nil)
    }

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
        // 暂停清预合成：后续段与在途任务丢弃，恢复时按当时设置重新合成。
        invalidatePrefetch()
    }

    func resume() {
        paused = false
        if let player {
            player.play()
            kickOffPrefetch()
        }
        // 还在合成当前段时 player 为 nil：合成完 startPlayer 会看 paused 决定播不播。
    }

    func stop() {
        stopped = true
        paused = false
        playTask?.cancel()
        playTask = nil
        segmentPollTask?.cancel()
        segmentPollTask = nil
        invalidatePrefetch()
        player?.stop()
        player = nil
        currentPrepared = nil
        queue = []
        position = 0
    }

    /// 设置变更（音色/语速/角色/脚本）时丢弃已预合成的后续段，当前段不受影响。
    func invalidatePrefetch() {
        cacheGeneration += 1
        for task in prepareTasks.values { task.cancel() }
        prepareTasks = [:]
        cache = [:]
    }

    // MARK: - 合成（含预合成缓存）

    private func prepare(_ item: (index: Int, text: String)) async throws -> PreparedParagraph {
        if let cached = cache[item.index] {
            cache[item.index] = nil
            return cached
        }
        if let task = prepareTasks[item.index] {
            prepareTasks[item.index] = nil
            do {
                return try await task.value
            } catch {
                // 预合成失败不直接判死刑：现合成重试一次，仍失败才上报回落。
                // 暂停/换设置清缓存也会取消在途预合成，当前段靠这次重试续上，不卡死。
                if stopped { throw error }
                return try await synthesize(item)
            }
        }
        return try await synthesize(item)
    }

    private func synthesize(_ item: (index: Int, text: String)) async throws -> PreparedParagraph {
        guard multiRoleConfig.enabled else {
            let data = try await fetchLegacyParagraph(text: item.text)
            let segment = TTSSegment(paragraphIndex: item.index, segmentIndex: 0,
                                     roleID: TTSRole.narrationID, roleName: "旁白", text: item.text)
            return PreparedParagraph(datas: [data], segments: [segment], segmentStartTimes: [])
        }
        let (segments, scriptError) = TTSRoleSplitter.split(
            paragraphIndex: item.index, text: item.text, config: multiRoleConfig)
        if let scriptError { onScriptFallback?(scriptError) }
        var datas: [Data] = []
        for segment in segments {
            try Task.checkCancellation()
            let role = multiRoleConfig.role(id: segment.roleID)
            datas.append(try await fetchSegment(text: segment.text, role: role))
        }
        let trimSilence = multiRoleConfig.trimSilence
        // 解码拼接放后台，避免堵主线程掉帧。
        let stitched = datas.count > 1
            ? await Task.detached(priority: .userInitiated) {
                TTSAudioStitcher.stitch(datas: datas, trimSilence: trimSilence)
            }.value
            : nil
        if let stitched {
            return PreparedParagraph(datas: [stitched.data], segments: segments,
                                     segmentStartTimes: stitched.segmentStartTimes)
        }
        // 单片段，或拼接解码失败：顺序播放各片段原音频，片段回调逐个对齐。
        return PreparedParagraph(datas: datas, segments: segments, segmentStartTimes: [])
    }

    /// 当前段开播后，提前合成后续 N 段（N 可配 1–5，任务数即并发上限）。
    private func kickOffPrefetch() {
        guard prefetchNext, !stopped, !paused else { return }
        let count = min(5, max(1, multiRoleConfig.preSynthesizeCount))
        for offset in 1...count {
            let nextPosition = position + offset
            guard nextPosition < queue.count else { break }
            let item = queue[nextPosition]
            guard cache[item.index] == nil, prepareTasks[item.index] == nil else { continue }
            let generation = cacheGeneration
            prepareTasks[item.index] = Task { [weak self] in
                guard let self else { throw CancellationError() }
                let prepared = try await self.synthesize(item)
                // 合成期间设置已变更/已暂停清缓存：结果丢弃，不回填旧缓存。
                if generation == self.cacheGeneration, !self.stopped {
                    self.cache[item.index] = prepared
                }
                return prepared
            }
        }
    }

    // MARK: - 播放

    private func playCurrent() {
        guard !stopped, position < queue.count else {
            if !stopped { onFinished?() }
            return
        }
        let item = queue[position]
        playTask = Task {
            do {
                let prepared = try await self.prepare(item)
                guard !self.stopped else { return }
                self.currentPrepared = prepared
                self.currentDataIndex = 0
                self.announcedSegmentIndex = -1
                self.playCurrentData(paragraphIndex: item.index)
                self.kickOffPrefetch()
            } catch {
                guard !self.stopped else { return }
                if error is CancellationError { return }
                self.onError?(error, item.index)
            }
        }
    }

    private func playCurrentData(paragraphIndex: Int) {
        guard let prepared = currentPrepared, currentDataIndex < prepared.datas.count else {
            position += 1
            playCurrent()
            return
        }
        do {
            let player = try AVAudioPlayer(data: prepared.datas[currentDataIndex])
            player.delegate = self
            self.player = player
            applyPlaybackRateToCurrentPlayer()
            if currentDataIndex == 0 {
                onParagraphStarted?(paragraphIndex)
            }
            announceSegmentIfNeeded()
            if !paused { player.play() }
            startSegmentPollIfNeeded()
        } catch {
            onError?(error, paragraphIndex)
        }
    }

    /// 播放变速：rate 0.5 为正常，倍率换算与导入源一致并钳制。
    /// 片段对齐靠 player.currentTime（音频时间轴），变速不影响判定。
    private func applyPlaybackRateToCurrentPlayer() {
        guard appliesPlaybackRate, let player else { return }
        player.enableRate = true
        player.rate = Float(min(1.6, max(0.6, rate / 0.5)))
    }

    /// 片段对齐：顺序播放时当前 data 即当前片段；拼接播放时按起始秒数对照播放进度。
    private func announceSegmentIfNeeded() {
        guard let prepared = currentPrepared else { return }
        let segmentIndex: Int
        if prepared.segmentStartTimes.isEmpty {
            segmentIndex = min(currentDataIndex, prepared.segments.count - 1)
        } else if let player {
            let time = player.currentTime
            segmentIndex = prepared.segmentStartTimes.lastIndex(where: { $0 <= time + 0.05 }) ?? 0
        } else {
            segmentIndex = 0
        }
        guard segmentIndex != announcedSegmentIndex, segmentIndex < prepared.segments.count else { return }
        announcedSegmentIndex = segmentIndex
        onSegmentStarted?(prepared.segments[segmentIndex])
    }

    private func startSegmentPollIfNeeded() {
        segmentPollTask?.cancel()
        segmentPollTask = nil
        guard let prepared = currentPrepared, !prepared.segmentStartTimes.isEmpty,
              prepared.segments.count > 1 else { return }
        segmentPollTask = Task {
            while !Task.isCancelled, !self.stopped {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, !self.stopped else { return }
                self.announceSegmentIfNeeded()
            }
        }
    }
}

extension AudioQueueTTSEngine: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard !self.stopped, self.player === player else { return }
            self.segmentPollTask?.cancel()
            self.segmentPollTask = nil
            self.currentDataIndex += 1
            if let prepared = self.currentPrepared, self.currentDataIndex < prepared.datas.count {
                self.playCurrentData(paragraphIndex: prepared.segments.first?.paragraphIndex ?? 0)
            } else {
                self.position += 1
                self.playCurrent()
            }
        }
    }
}
