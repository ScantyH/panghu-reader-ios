import AVFoundation
import Foundation
import MediaPlayer

/// 视频播放器：AVPlayer 播本地视频文件或远程流。
/// 与有声书播放器同一套路（进度 5 秒回写、锁屏/控制中心、定时、倍速记忆），
/// 区别：下一集预载（播完无缝换集）、视频音频会话（.moviePlayback）。
/// 三路音频互斥（见 MediaPlaybackCoordinator）：开始播就发通知，
/// 听书和有声书收到后自己停；收到另两路开始播的通知时自己暂停。
@MainActor
final class VideoPlayer: ObservableObject {
    static let shared = VideoPlayer()

    @Published private(set) var currentSeries: VideoSeries?
    @Published private(set) var currentEpisodeIndex = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var lastError: String?
    /// 六期 CENC 解密状态：进度（非 nil = 解密中）、失败原因（可重试）。
    @Published private(set) var decryptProgress: MediaDecryptProgress?
    @Published private(set) var decryptError: String?
    /// 定时剩余秒数（0 = 关）。
    @Published private(set) var sleepRemaining: TimeInterval = 0

    @Published var rate: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(rate, forKey: "video.rate")
            player.defaultRate = Float(rate)
            if isPlaying { player.rate = Float(rate) }
        }
    }

    var currentEpisode: VideoEpisode? {
        guard let series = currentSeries,
              series.episodes.indices.contains(currentEpisodeIndex) else { return nil }
        return series.episodes[currentEpisodeIndex]
    }

    var hasCurrentSeries: Bool { currentSeries != nil }

    /// 供播放页的 AVPlayerViewController 用。
    var avPlayer: AVPlayer { player }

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
    /// 预载的下一集：item 已开始加载 asset，播完直接换上，不用等。
    private var preloadedItem: AVPlayerItem?
    private var preloadedIndex: Int?
    private var loadGeneration = 0
    private var decryptTask: Task<Void, Never>?
    private var pendingPosition: Double = 0
    private var pendingAutoplay = true

    private init() {
        rate = UserDefaults.standard.object(forKey: "video.rate") as? Double ?? 1.0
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

    /// 从某部某集某秒开始看；position 接近集尾时从头播。
    func play(series: VideoSeries, episodeIndex: Int = 0, position: Double = 0) {
        guard series.episodes.indices.contains(episodeIndex) else { return }
        lastError = nil
        currentSeries = series
        currentEpisodeIndex = episodeIndex
        loadCurrentEpisode(position: position)
    }

    /// 接着上次的位置继续看。
    func resume(series: VideoSeries) {
        let position = series.currentPosition
        let index = series.episodes.indices.contains(series.currentEpisodeIndex)
            ? series.currentEpisodeIndex : 0
        play(series: series, episodeIndex: index, position: position)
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
            MediaPlaybackCoordinator.postBegan(.video)
            updateNowPlaying()
        } else if let series = currentSeries {
            resume(series: series)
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
        clearPreload()
        player.pause()
        isPlaying = false
        saveProgressNow()
        updateNowPlaying()
    }

    func nextEpisode() {
        guard let series = currentSeries else { return }
        let next = currentEpisodeIndex + 1
        guard series.episodes.indices.contains(next) else {
            // 已是最后一集：停在集尾。
            stop()
            return
        }
        play(series: series, episodeIndex: next, position: 0)
    }

    func previousEpisode() {
        guard let series = currentSeries else { return }
        // 播了超过 5 秒：先回本集开头；否则回上一集。
        if currentTime > 5 {
            seek(to: 0)
            return
        }
        let prev = currentEpisodeIndex - 1
        guard series.episodes.indices.contains(prev) else {
            seek(to: 0)
            return
        }
        play(series: series, episodeIndex: prev, position: 0)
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

    private func loadCurrentEpisode(position: Double, autoplay: Bool = true) {
        guard let series = currentSeries, let episode = currentEpisode else { return }
        loadGeneration += 1
        let generation = loadGeneration
        decryptTask?.cancel()
        decryptTask = nil
        decryptProgress = nil
        decryptError = nil
        pendingPosition = position
        pendingAutoplay = autoplay
        clearPreload()
        // 本地文件优先（明文路径逐字保留）。
        if let local = VideoStore.shared.localFileURL(for: episode, in: series) {
            startPlayback(url: local, episode: episode,
                          position: position, autoplay: autoplay)
            return
        }
        // CENC 解密链：内存注册表有密钥才走；只有落盘标记
        // （重启后密钥不在本地）明确提示，不播加密流冒充明文。
        if let descriptor = VideoStore.shared.videoDecoder(episodeID: episode.id) {
            let media = descriptor.mediaURL ?? episode.remoteURL
            guard let media, !media.isEmpty else {
                decryptError = "该集需要书源提供解密密钥，当前不可用（缺少加密视频地址）"
                isPlaying = false
                return
            }
            if let cached = MediaDecrypt.cachedVideoURL(
                sourceID: series.sourceID, episodeID: episode.id,
                mediaURL: media) {
                startPlayback(url: cached, episode: episode,
                              position: position, autoplay: autoplay)
                return
            }
            startDecrypt(series: series, episode: episode,
                         descriptor: descriptor, media: media,
                         position: position, autoplay: autoplay,
                         generation: generation)
            return
        }
        if episode.isEncrypted {
            decryptError = "该集需要书源提供解密密钥，当前不可用（密钥只保存在内存，重启后需重新获取该集内容）"
            isPlaying = false
            return
        }
        if let remote = episode.remoteURL, let remoteURL = URL(string: remote) {
            startPlayback(url: remoteURL, episode: episode,
                          position: position, autoplay: autoplay,
                          headers: VideoStore.shared.headers(episodeID: episode.id))
            return
        }
        lastError = "这一集没有视频文件"
        isPlaying = false
    }

    /// 真正把 URL 交给 AVPlayer（原 loadCurrentEpisode 的播放段）。
    private func startPlayback(url: URL, episode: VideoEpisode,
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
        if autoplay {
            player.rate = Float(rate)
            isPlaying = true
            MediaPlaybackCoordinator.postBegan(.video)
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlaying()
        preloadNext()
    }

    // MARK: 六期 CENC 解密

    private func startDecrypt(series: VideoSeries, episode: VideoEpisode,
                              descriptor: VideoDecoderDescriptor, media: String,
                              position: Double, autoplay: Bool, generation: Int) {
        player.pause()
        isPlaying = false
        duration = episode.duration
        currentTime = position
        decryptProgress = MediaDecryptProgress(stage: "准备解密", fraction: nil)
        updateNowPlaying()
        decryptTask = Task { [weak self] in
            do {
                let cacheURL = try await MediaDecrypt.decryptVideo(
                    descriptor: descriptor, mediaURLString: media,
                    sourceID: series.sourceID, episodeID: episode.id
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
                self.startPlayback(url: cacheURL, episode: episode,
                                   position: position, autoplay: autoplay)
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

    func cancelDecrypt() {
        decryptTask?.cancel()
    }

    func retryDecrypt() {
        guard let series = currentSeries,
              series.episodes.indices.contains(currentEpisodeIndex) else { return }
        decryptError = nil
        loadCurrentEpisode(position: pendingPosition, autoplay: pendingAutoplay)
    }

    /// 预载下一集：提前建好 AVPlayerItem 并开始加载 asset，播完直接换上。
    private func preloadNext() {
        guard let series = currentSeries else { return }
        let next = currentEpisodeIndex + 1
        guard series.episodes.indices.contains(next) else { return }
        let episode = series.episodes[next]
        // 六期：加密集不预载（解密要整集下载+变换，播到时再走解密链）。
        if episode.isEncrypted
            || VideoStore.shared.videoDecoder(episodeID: episode.id) != nil {
            return
        }
        let url: URL?
        if let local = VideoStore.shared.localFileURL(for: episode, in: series) {
            url = local
        } else if let remote = episode.remoteURL, let remoteURL = URL(string: remote) {
            url = remoteURL
        } else {
            return
        }
        guard let url else { return }
        let item = AVPlayerItem(url: url)
        item.asset.loadValuesAsynchronously(forKeys: ["playable", "duration"]) {}
        preloadedItem = item
        preloadedIndex = next
    }

    private func clearPreload() {
        preloadedItem = nil
        preloadedIndex = nil
    }

    private func tick(time: CMTime) {
        guard player.currentItem != nil else { return }
        let seconds = CMTimeGetSeconds(time)
        if seconds.isFinite { currentTime = seconds }
        if let itemDuration = player.currentItem?.duration {
            let d = CMTimeGetSeconds(itemDuration)
            if d.isFinite && d > 0 {
                duration = d
                if let series = currentSeries, let episode = currentEpisode {
                    VideoStore.shared.updateEpisodeDuration(
                        seriesID: series.id, episodeID: episode.id, duration: d)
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
              let series = currentSeries,
              let episode = currentEpisode else { return }
        VideoStore.shared.markEpisodePlayed(seriesID: series.id, episodeID: episode.id)
        let next = currentEpisodeIndex + 1
        guard series.episodes.indices.contains(next) else {
            // 整部看完：停在末集末尾，下次点播从头开始。
            VideoStore.shared.updateProgress(
                seriesID: series.id, episodeIndex: currentEpisodeIndex, position: duration)
            stop()
            return
        }
        // 预载好的直接换上（无缝换集）；没预载好就正常加载下一集。
        if let preloaded = preloadedItem, preloadedIndex == next {
            clearPreload()
            currentEpisodeIndex = next
            player.replaceCurrentItem(with: preloaded)
            duration = series.episodes[next].duration
            currentTime = 0
            lastSavedTime = -10
            lastNowPlayingSecond = -1
            player.rate = Float(rate)
            isPlaying = true
            MediaPlaybackCoordinator.postBegan(.video)
            updateNowPlaying()
            preloadNext()
        } else {
            play(series: series, episodeIndex: next, position: 0)
        }
    }

    private func handleInterruption(notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue),
              type == .began else { return }
        if isPlaying { pause() }
    }

    /// 听书或有声书开始播：视频暂停（只停画面声音，不清进度和预载）。
    private func handleOtherPlaybackBegan(notification: Notification) {
        guard let kind = MediaPlaybackCoordinator.kind(from: notification),
              kind != .video, isPlaying else { return }
        pause()
    }

    private func saveProgressNow() {
        guard let series = currentSeries else { return }
        lastSavedTime = currentTime
        VideoStore.shared.updateProgress(
            seriesID: series.id, episodeIndex: currentEpisodeIndex, position: currentTime)
    }

    /// 视频用 .moviePlayback 会话；听书/有声书用 .spokenAudio。
    /// 三路互斥保证同时只有一路在播，谁最后激活谁说了算。
    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.duckOthers])
        try? session.setActive(true)
    }

    // MARK: - 锁屏 / 控制中心

    private func updateNowPlaying() {
        var info: [String: Any] = [:]
        if let series = currentSeries {
            info[MPMediaItemPropertyTitle] = currentEpisode?.title ?? series.title
            info[MPMediaItemPropertyArtist] = series.title
            info[MPMediaItemPropertyAlbumTitle] = series.author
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
