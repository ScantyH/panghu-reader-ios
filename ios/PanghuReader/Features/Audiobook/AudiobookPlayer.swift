import AVFoundation
import Foundation
import MediaPlayer

/// 有声书播放器：AVPlayer 播本地音频文件或远程流。
/// 与 1.9.102 的 EdgeTTS 的关系：EdgeTTS 是逐段合成 MP3、用
/// AVAudioPlayer 一段一段播，不适合长音频文件；这里复用的是同一套
/// 音频会话（.playback + .spokenAudio，Info.plist 已有 audio 后台模式）
/// 与定时思路，播放本身改用 AVPlayer（支持快进快退、倍速、流式播）。
@MainActor
final class AudiobookPlayer: ObservableObject {
    static let shared = AudiobookPlayer()

    @Published private(set) var currentBook: Audiobook?
    @Published private(set) var currentEpisodeIndex = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var lastError: String?
    /// 六期 解密状态：进度（非 nil = 解密中）、失败原因（可重试）。
    @Published private(set) var decryptProgress: MediaDecryptProgress?
    @Published private(set) var decryptError: String?
    /// 六期 字幕：当前集字幕句、加载三态、当前句下标/文本（迷你播放器用）。
    @Published private(set) var subtitleCues: [AudioSubtitleCue] = []
    @Published private(set) var subtitleState: AudioSubtitleLoadState = .idle
    @Published private(set) var currentCueIndex: Int?
    @Published private(set) var currentSubtitleText: String?
    /// 定时剩余秒数（0 = 关）。
    @Published private(set) var sleepRemaining: TimeInterval = 0

    @Published var rate: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(rate, forKey: "audiobook.rate")
            player.defaultRate = Float(rate)
            if isPlaying { player.rate = Float(rate) }
        }
    }

    var currentEpisode: AudiobookEpisode? {
        guard let book = currentBook,
              book.episodes.indices.contains(currentEpisodeIndex) else { return nil }
        return book.episodes[currentEpisodeIndex]
    }

    var hasCurrentBook: Bool { currentBook != nil }

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var exclusivityObserver: NSObjectProtocol?
    private var sleepTask: Task<Void, Never>?
    private var sleepEndsAt: Date?
    private var sleepTicker: Task<Void, Never>?
    private var lastSavedTime: Double = -10
    private var lastNowPlayingSecond = -1
    /// 六期 解密/字幕任务代际：切集/切音色后旧任务结果作废。
    private var loadGeneration = 0
    private var decryptTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var subtitleGeneration = 0
    private var pendingPosition: Double = 0
    private var pendingAutoplay = true

    private init() {
        rate = UserDefaults.standard.object(forKey: "audiobook.rate") as? Double ?? 1.0
        player.defaultRate = Float(rate)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in self?.tick(time: time) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.itemDidFinish(notification: notification) }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.handleInterruption(notification: notification) }
        }
        exclusivityObserver = NotificationCenter.default.addObserver(
            forName: .mediaPlaybackBegan, object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.handleOtherPlaybackBegan(notification: notification) }
        }
        setupRemoteCommands()
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        if let exclusivityObserver { NotificationCenter.default.removeObserver(exclusivityObserver) }
    }

    // MARK: - 播放控制

    /// 从某本某集某秒开始播；position 接近集尾时从头播。
    func play(book: Audiobook, episodeIndex: Int = 0, position: Double = 0) {
        guard book.episodes.indices.contains(episodeIndex) else { return }
        lastError = nil
        currentBook = book
        currentEpisodeIndex = episodeIndex
        loadCurrentEpisode(position: position)
    }

    /// 接着上次的位置继续听。
    func resume(book: Audiobook) {
        let position = book.currentPosition
        let index = book.episodes.indices.contains(book.currentEpisodeIndex)
            ? book.currentEpisodeIndex : 0
        play(book: book, episodeIndex: index, position: position)
    }

    func toggle() {
        if decryptProgress != nil {
            cancelDecrypt()
            return
        }
        if isPlaying {
            pause()
        } else if player.currentItem != nil {
            activateSession()
            player.rate = Float(rate)
            isPlaying = true
            MediaPlaybackCoordinator.postBegan(.audiobook)
            updateNowPlaying()
        } else if let book = currentBook {
            resume(book: book)
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
        saveProgressNow()
        updateNowPlaying()
    }

    func stop() {
        loadGeneration += 1
        decryptTask?.cancel()
        decryptTask = nil
        decryptProgress = nil
        sleepTask?.cancel()
        sleepTask = nil
        sleepTicker?.cancel()
        sleepTicker = nil
        sleepEndsAt = nil
        sleepRemaining = 0
        player.pause()
        isPlaying = false
        saveProgressNow()
        updateNowPlaying()
    }

    func nextEpisode() {
        guard let book = currentBook else { return }
        let next = currentEpisodeIndex + 1
        guard book.episodes.indices.contains(next) else {
            // 已是最后一集：停在集尾。
            stop()
            return
        }
        play(book: book, episodeIndex: next, position: 0)
    }

    func previousEpisode() {
        guard let book = currentBook else { return }
        // 播了超过 5 秒：先回本集开头；否则回上一集。
        if currentTime > 5 {
            seek(to: 0)
            return
        }
        let prev = currentEpisodeIndex - 1
        guard book.episodes.indices.contains(prev) else {
            seek(to: 0)
            return
        }
        play(book: book, episodeIndex: prev, position: 0)
    }

    func seek(to seconds: Double) {
        let target = min(max(0, seconds), duration > 0 ? duration : seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = target
        updateCurrentCue()
        saveProgressNow()
        updateNowPlaying()
    }

    func skip(seconds: Double) {
        seek(to: currentTime + seconds)
    }

    // MARK: - 定时

    /// 定时：0 = 关，其余为分钟数；到点暂停。
    func setSleepTimer(minutes: Int) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTicker?.cancel()
        sleepTicker = nil
        sleepEndsAt = nil
        sleepRemaining = 0
        guard minutes > 0 else { return }
        sleepEndsAt = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepRemaining = TimeInterval(minutes * 60)
        sleepTicker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let endsAt = self.sleepEndsAt else { return }
                let remaining = endsAt.timeIntervalSinceNow
                if remaining <= 0 {
                    self.sleepRemaining = 0
                    self.pause()
                    self.sleepEndsAt = nil
                    return
                }
                self.sleepRemaining = remaining
            }
        }
    }

    // MARK: - 内部

    private func loadCurrentEpisode(position: Double, autoplay: Bool = true) {
        guard let book = currentBook, let episode = currentEpisode else { return }
        loadGeneration += 1
        let generation = loadGeneration
        decryptTask?.cancel()
        decryptTask = nil
        decryptProgress = nil
        decryptError = nil
        pendingPosition = position
        pendingAutoplay = autoplay
        // 字幕与音频并行加载（解密中也能先看字幕状态）。
        loadSubtitles(book: book, episode: episode)
        let variant = episode.voiceVariant(voiceID: book.selectedVoiceID)
        // 本地文件优先（明文路径逐字保留）；但已下载文件属于别的
        // 音色、且选中音色有变体时改走变体，不冒充。
        let localVoiceMatches = AudiobookStore.shared
            .downloadedVoiceID(episodeID: episode.id) == book.selectedVoiceID
        if let local = AudiobookStore.shared.localFileURL(for: episode, in: book),
           localVoiceMatches || variant?.hasAudio != true {
            startPlayback(url: local, episode: episode,
                          position: position, autoplay: autoplay)
            return
        }
        // 选中音色的明文变体次之。
        if let variant, variant.audioDecoder == nil,
           let audio = variant.audioURL, !audio.isEmpty,
           let url = URL(string: audio) {
            startPlayback(url: url, episode: episode, position: position,
                          autoplay: autoplay,
                          headers: AudiobookStore.shared.headers(episodeID: episode.id))
            return
        }
        // 解密链：变体模块 > 集级模块。选中音色无变体时不拿默认
        // 音色冒充，明确报错（切音色时已提示，这里兜底）。
        let descriptor = variant?.audioDecoder ?? episode.audioDecoder
        if book.selectedVoiceID != nil, variant == nil,
           !book.effectiveVoices(for: episode).isEmpty,
           descriptor != nil || !(episode.remoteURL ?? "").isEmpty {
            lastError = "书源只提供了音色列表，没有提供该音色的音频地址，本集无法播放"
            isPlaying = false
            return
        }
        if let descriptor {
            let media = variant?.audioURL ?? descriptor.mediaURL ?? episode.remoteURL
            guard let media, !media.isEmpty else {
                decryptError = "该集需要书源提供解密模块，当前不可用（缺少加密音频地址）"
                isPlaying = false
                return
            }
            if let cached = MediaDecrypt.cachedAudioURL(
                sourceID: book.sourceID, episodeID: episode.id,
                descriptor: descriptor, mediaURL: media) {
                startPlayback(
                    url: MediaDecrypt.playableURL(forCacheFile: cached),
                    episode: episode, position: position, autoplay: autoplay)
                return
            }
            startDecrypt(book: book, episode: episode, descriptor: descriptor,
                         media: media, position: position, autoplay: autoplay,
                         generation: generation)
            return
        }
        if let remote = episode.remoteURL, let remoteURL = URL(string: remote) {
            startPlayback(url: remoteURL, episode: episode,
                          position: position, autoplay: autoplay,
                          headers: AudiobookStore.shared.headers(episodeID: episode.id))
            return
        }
        lastError = "这一集没有音频文件"
        isPlaying = false
    }

    /// 真正把 URL 交给 AVPlayer（原 loadCurrentEpisode 的播放段）。
    private func startPlayback(url: URL, episode: AudiobookEpisode,
                               position: Double, autoplay: Bool,
                               headers: [String: String]? = nil) {
        activateSession()
        let item: AVPlayerItem
        if let headers, !headers.isEmpty, !url.isFileURL {
            let asset = AVURLAsset(
                url: url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            item = AVPlayerItem(asset: asset)
        } else {
            item = AVPlayerItem(url: url)
        }
        player.replaceCurrentItem(with: item)
        // 已知时长先顶上，等播起来再用实际时长校正。
        duration = episode.duration
        currentTime = 0
        lastSavedTime = -10
        lastNowPlayingSecond = -1
        let start = (position >= max(0, episode.duration - 2) && episode.duration > 0) ? 0 : position
        if start > 0 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
            currentTime = start
        }
        updateCurrentCue()
        if autoplay {
            player.rate = Float(rate)
            isPlaying = true
            MediaPlaybackCoordinator.postBegan(.audiobook)
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlaying()
    }

    // MARK: 六期 解密

    private func startDecrypt(book: Audiobook, episode: AudiobookEpisode,
                              descriptor: AudioDecoderDescriptor, media: String,
                              position: Double, autoplay: Bool, generation: Int) {
        player.pause()
        isPlaying = false
        duration = episode.duration
        currentTime = position
        decryptProgress = MediaDecryptProgress(stage: "准备解密", fraction: nil)
        updateNowPlaying()
        decryptTask = Task { [weak self] in
            do {
                let cacheURL = try await MediaDecrypt.decryptAudio(
                    descriptor: descriptor, mediaURLString: media,
                    sourceID: book.sourceID, episodeID: episode.id
                ) { progress in
                    Task { @MainActor in
                        guard let self, self.loadGeneration == generation,
                              self.decryptProgress != nil else { return }
                        self.decryptProgress = progress
                    }
                }
                guard let self, self.loadGeneration == generation,
                      !Task.isCancelled else { return }
                self.decryptProgress = nil
                self.decryptTask = nil
                self.startPlayback(
                    url: MediaDecrypt.playableURL(forCacheFile: cacheURL),
                    episode: episode, position: position, autoplay: autoplay)
            } catch MediaDecryptError.cancelled {
                guard let self, self.loadGeneration == generation else { return }
                self.decryptProgress = nil
                self.decryptTask = nil
                self.decryptError = "已取消解密，可重试"
                self.isPlaying = false
            } catch {
                guard let self, self.loadGeneration == generation else { return }
                self.decryptProgress = nil
                self.decryptTask = nil
                self.decryptError = error.localizedDescription
                self.isPlaying = false
            }
        }
    }

    /// 取消解密（播放页/迷你播放器按钮与 toggle 共用）。
    func cancelDecrypt() {
        decryptTask?.cancel()
    }

    /// 解密失败重试：同集同位置重新走解密链。
    func retryDecrypt() {
        guard let book = currentBook,
              book.episodes.indices.contains(currentEpisodeIndex) else { return }
        decryptError = nil
        loadCurrentEpisode(position: pendingPosition, autoplay: pendingAutoplay)
    }

    // MARK: 六期 音色

    /// 切换音色：每书记住；当前集有变体则重载并保留进度与播放态，
    /// 字幕按新音色重载；只有列表没变体明确提示且不中断当前播放。
    /// 返回提示文案（nil = 已切换并重载）。
    @discardableResult
    func selectVoice(voiceID: String?) -> String? {
        guard var book = currentBook else { return nil }
        AudiobookStore.shared.setSelectedVoice(bookID: book.id, voiceID: voiceID)
        book.selectedVoiceID = voiceID
        currentBook = book
        guard let episode = currentEpisode else { return nil }
        if let voiceID, episode.voiceVariant(voiceID: voiceID) == nil,
           !book.effectiveVoices(for: episode).isEmpty {
            // 字幕仍按新音色重载（侧车按音色隔离），音频保持当前。
            loadSubtitles(book: book, episode: episode)
            return "书源只提供了音色列表，没有提供该音色的音频地址，当前集继续用原音色播放"
        }
        let wasPlaying = decryptProgress != nil ? pendingAutoplay : isPlaying
        let position = decryptProgress != nil ? pendingPosition : currentTime
        loadCurrentEpisode(position: position, autoplay: wasPlaying)
        return nil
    }

    // MARK: 六期 字幕

    /// 重新加载字幕（播放页按钮）：同优先级重跑，URL 来源重新拉取。
    func reloadSubtitles() {
        guard let book = currentBook, let episode = currentEpisode else { return }
        loadSubtitles(book: book, episode: episode)
    }

    /// 字幕来源优先级：内嵌（音色变体 > 集级）→ 离线侧车 →
    /// subtitleURL 拉取（只进内存）。三态：加载中/已加载/无字幕或失败。
    private func loadSubtitles(book: Audiobook, episode: AudiobookEpisode) {
        subtitleGeneration += 1
        let generation = subtitleGeneration
        subtitleTask?.cancel()
        subtitleCues = []
        currentCueIndex = nil
        currentSubtitleText = nil
        let store = AudiobookStore.shared
        let embedded = store.embeddedSubtitleCues(book: book, episode: episode)
        if !embedded.isEmpty {
            subtitleCues = embedded
            subtitleState = .loaded(count: embedded.count, source: "内嵌字幕")
            updateCurrentCue()
            // 已下载集同存侧车，离线可用。
            store.writeSubtitleSidecarIfNeeded(book: book, episode: episode)
            return
        }
        if episode.isDownloaded,
           let sidecar = store.loadSubtitleSidecar(book: book, episode: episode) {
            subtitleCues = sidecar
            subtitleState = .loaded(count: sidecar.count, source: "离线字幕")
            updateCurrentCue()
            return
        }
        let variant = episode.voiceVariant(voiceID: book.selectedVoiceID)
        let subtitleURLString = variant?.subtitleURL ?? episode.subtitleURL
        guard let subtitleURLString, !subtitleURLString.isEmpty,
              let url = URL(string: subtitleURLString) else {
            subtitleState = .empty("本集没有字幕数据")
            return
        }
        subtitleState = .loading
        let headers = store.headers(episodeID: episode.id)
        subtitleTask = Task { [weak self] in
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                if let headers {
                    for (key, value) in headers {
                        request.setValue(value, forHTTPHeaderField: key)
                    }
                }
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse,
                   !(200..<300).contains(http.statusCode) {
                    throw MediaDecryptError.failed("字幕拉取失败（HTTP \(http.statusCode)）")
                }
                guard data.count <= 2 * 1024 * 1024 else {
                    throw MediaDecryptError.failed("字幕文件超过 2MB，已拒绝")
                }
                let cues = Self.parseSubtitleData(data)
                guard let self, self.subtitleGeneration == generation,
                      !Task.isCancelled else { return }
                if cues.isEmpty {
                    self.subtitleState = .empty("字幕地址没有返回可解析的字幕")
                } else {
                    // subtitleURL 拉取只进内存，不写侧车。
                    self.subtitleCues = cues
                    self.subtitleState = .loaded(count: cues.count, source: "在线字幕")
                    self.updateCurrentCue()
                }
            } catch {
                guard let self, self.subtitleGeneration == generation,
                      !Task.isCancelled else { return }
                self.subtitleState = .failed(error.localizedDescription)
            }
        }
    }

    private static func parseSubtitleData(_ data: Data) -> [AudioSubtitleCue] {
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["),
           let object = try? JSONSerialization.jsonObject(with: data) {
            return AudioSubtitleParser.parseArray(object)
        }
        return AudioSubtitleParser.parseText(text)
    }

    private func updateCurrentCue() {
        let index = AudioSubtitleParser.currentIndex(
            cues: subtitleCues, time: currentTime)
        if index != currentCueIndex {
            currentCueIndex = index
            currentSubtitleText = index.map { subtitleCues[$0].text }
        }
    }

    private func tick(time: CMTime) {
        guard player.currentItem != nil else { return }
        let seconds = CMTimeGetSeconds(time)
        if seconds.isFinite { currentTime = seconds }
        updateCurrentCue()
        if let itemDuration = player.currentItem?.duration {
            let d = CMTimeGetSeconds(itemDuration)
            if d.isFinite && d > 0 {
                duration = d
                if let book = currentBook, let episode = currentEpisode {
                    AudiobookStore.shared.updateEpisodeDuration(
                        bookID: book.id, episodeID: episode.id, duration: d)
                }
            }
        }
        // 每 5 秒回写一次进度。
        if currentTime - lastSavedTime >= 5 {
            saveProgressNow()
        }
        // 锁屏进度每秒刷新一次即可。
        let second = Int(currentTime)
        if second != lastNowPlayingSecond {
            lastNowPlayingSecond = second
            updateNowPlaying()
        }
    }

    private func itemDidFinish(notification: Notification) {
        guard let item = notification.object as? AVPlayerItem,
              item == player.currentItem,
              let book = currentBook,
              let episode = currentEpisode else { return }
        AudiobookStore.shared.markEpisodePlayed(bookID: book.id, episodeID: episode.id)
        let next = currentEpisodeIndex + 1
        if book.episodes.indices.contains(next) {
            play(book: book, episodeIndex: next, position: 0)
        } else {
            // 整本听完：停在末集末尾，下次点播从头开始。
            AudiobookStore.shared.updateProgress(
                bookID: book.id, episodeIndex: currentEpisodeIndex, position: duration)
            stop()
        }
    }

    private func handleInterruption(notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue),
              type == .began else { return }
        if isPlaying { pause() }
    }

    /// 听书或视频开始播：有声书暂停（只停声音，不清进度）。
    private func handleOtherPlaybackBegan(notification: Notification) {
        guard let kind = MediaPlaybackCoordinator.kind(from: notification),
              kind != .audiobook, isPlaying else { return }
        pause()
    }

    private func saveProgressNow() {
        guard let book = currentBook else { return }
        lastSavedTime = currentTime
        AudiobookStore.shared.updateProgress(
            bookID: book.id, episodeIndex: currentEpisodeIndex, position: currentTime)
    }

    /// 与 TTSController 同一套音频会话：后台可播，锁屏显示在用。
    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }

    // MARK: - 锁屏 / 控制中心

    private func updateNowPlaying() {
        var info: [String: Any] = [:]
        if let book = currentBook {
            info[MPMediaItemPropertyTitle] = currentEpisode?.title ?? book.title
            info[MPMediaItemPropertyArtist] = book.title
            info[MPMediaItemPropertyAlbumTitle] = book.author
        }
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? rate : 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let self, !self.isPlaying { self.toggle() }
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let self, self.isPlaying { self.pause() }
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.nextEpisode() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previousEpisode() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(seconds: 15) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(seconds: -15) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(to: event.positionTime) }
            return .success
        }
    }
}

/// 字幕加载三态（播放页提示）：加载中 / 已加载 / 无字幕 / 失败。
enum AudioSubtitleLoadState: Equatable {
    case idle
    case loading
    case loaded(count: Int, source: String)
    case empty(String)
    case failed(String)

    var displayText: String {
        switch self {
        case .idle: return ""
        case .loading: return "正在加载字幕…"
        case .loaded(let count, let source): return "\(source) · 共 \(count) 句"
        case .empty(let message): return message
        case .failed(let message): return "字幕加载失败：\(message)"
        }
    }
}
