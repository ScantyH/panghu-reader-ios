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

    private func loadCurrentEpisode(position: Double) {
        guard let book = currentBook, let episode = currentEpisode else { return }
        let url: URL?
        if let local = AudiobookStore.shared.localFileURL(for: episode, in: book) {
            url = local
        } else if let remote = episode.remoteURL, let remoteURL = URL(string: remote) {
            url = remoteURL
        } else {
            url = nil
        }
        guard let url else {
            lastError = "这一集没有音频文件"
            isPlaying = false
            return
        }
        activateSession()
        let item = AVPlayerItem(url: url)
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
        player.rate = Float(rate)
        isPlaying = true
        MediaPlaybackCoordinator.postBegan(.audiobook)
        updateNowPlaying()
    }

    private func tick(time: CMTime) {
        guard player.currentItem != nil else { return }
        let seconds = CMTimeGetSeconds(time)
        if seconds.isFinite { currentTime = seconds }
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
