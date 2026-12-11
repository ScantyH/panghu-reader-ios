import AVFoundation
import Foundation

/// 视频数据：剧目 + 进度落盘，视频文件落在 Application Support。
/// 目录与 AudiobookStore 同口径：
/// Application Support/PanghuReader/Videos/videos.json，
/// 每部剧的视频在 Videos/<剧 id>/ 下，弹幕在 Videos/<剧 id>/danmaku/ 下。
@MainActor
final class VideoStore: ObservableObject {
    static let shared = VideoStore()

    @Published private(set) var series: [VideoSeries] = []
    /// 下载进度：集 id → 0...1（下载中才有值）。
    @Published private(set) var downloadProgress: [UUID: Double] = [:]
    /// 下载失败的集：集 id → 原因（点重试可再下）。
    @Published private(set) var downloadFailed: [UUID: String] = [:]
    /// 下载中的提示（如“服务器不支持断点续传，已从头下载”），成功/失败/取消后清除。
    @Published private(set) var downloadNotes: [UUID: String] = [:]

    /// 导入支持的视频扩展名（与 DocumentImportCenter 共用）。
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "flv", "wmv", "webm", "3gp"]
    /// 导入支持的弹幕扩展名。
    static let danmakuExtensions: Set<String> = ["ass", "srt"]

    private let downloader = MediaBackgroundDownloader.shared
    private var saveTask: Task<Void, Never>?
    /// 六期 只进内存的注册表：CENC 解密描述（含 key，永不落盘/进日志）、
    /// 明文 headers、内嵌评论。重启后注册表为空，集上只剩
    /// needsVideoDecoder 标记，播放/下载明确提示需书源重新提供密钥。
    private var videoDecodersByEpisode: [UUID: VideoDecoderDescriptor] = [:]
    private var headersByEpisode: [UUID: [String: String]] = [:]
    private var inlineCommentsByEpisode: [UUID: [DpComment]] = [:]
    private var decryptDownloadTasks: [UUID: Task<Void, Never>] = [:]

    private var baseDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PanghuReader/Videos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var fileURL: URL { baseDir.appendingPathComponent("videos.json") }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([VideoSeries].self, from: data) {
            series = decoded
        }
        // 1.9.111：下载走共享后台会话（切后台继续下、杀 App 可恢复、断点续传）。
        downloader.registerHandler(.video, handler: MediaDownloadHandler(
            onProgress: { [weak self] key, progress in
                Task { @MainActor in self?.downloadProgress[key.episodeID] = progress }
            },
            onFinished: { [weak self] key, fileURL, suggestedName in
                Task { @MainActor in self?.finishDownload(episodeID: key.episodeID, fileURL: fileURL, suggestedName: suggestedName) }
            },
            onFailed: { [weak self] key, reason in
                Task { @MainActor in
                    self?.downloadProgress.removeValue(forKey: key.episodeID)
                    self?.downloadNotes.removeValue(forKey: key.episodeID)
                    self?.downloadFailed[key.episodeID] = reason
                }
            },
            onRestored: { [weak self] key, progress in
                Task { @MainActor in self?.downloadProgress[key.episodeID] = progress }
            },
            onResumeUnsupported: { [weak self] key in
                Task { @MainActor in self?.downloadNotes[key.episodeID] = "服务器不支持断点续传，已从头下载" }
            }
        ))
        // 领走上次下载完、但 App 被杀前没收尾的任务。
        for pending in downloader.drainPendingFinishes(for: .video) {
            finishDownload(episodeID: pending.episodeID, fileURL: URL(fileURLWithPath: pending.stagedPath), suggestedName: pending.suggestedName)
        }
        downloader.restoreTasks()
    }

    func item(id: UUID) -> VideoSeries? {
        series.first { $0.id == id }
    }

    /// 最近在看的那部（有进度且没看完），书架“继续看”用它。
    var continueWatchingSeries: VideoSeries? {
        series
            .filter { !$0.episodes.isEmpty && ($0.currentPosition > 1 || $0.currentEpisodeIndex > 0) && !$0.isFinished }
            .max { $0.updatedAt < $1.updatedAt }
    }

    /// 某集的本地视频文件 URL（已导入才有）。
    func localFileURL(for episode: VideoEpisode, in series: VideoSeries) -> URL? {
        guard let name = episode.localFileName else { return nil }
        let url = baseDir.appendingPathComponent(series.id.uuidString, isDirectory: true)
            .appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 某集的弹幕解析结果（没导入弹幕文件时返回空数组）。
    func danmakuComments(for episode: VideoEpisode, in series: VideoSeries) -> [DanmakuComment] {
        guard let name = episode.danmakuFileName else { return [] }
        let url = baseDir.appendingPathComponent(series.id.uuidString, isDirectory: true)
            .appendingPathComponent("danmaku", isDirectory: true)
            .appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return [] }
        return DanmakuEngine.parse(data: data, fileExtension: (name as NSString).pathExtension)
    }

    // MARK: - 落盘

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(series) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 进度保存节流：播放器每几秒调一次，合并成一次写盘。
    func saveProgressDebounced() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self.save()
        }
    }

    func updateProgress(seriesID: UUID, episodeIndex: Int, position: Double) {
        guard let index = series.firstIndex(where: { $0.id == seriesID }) else { return }
        series[index].currentEpisodeIndex = episodeIndex
        series[index].currentPosition = position
        series[index].updatedAt = Date().timeIntervalSince1970
        saveProgressDebounced()
    }

    func updateEpisodeDuration(seriesID: UUID, episodeID: UUID, duration: Double) {
        guard duration > 0,
              let seriesIndex = series.firstIndex(where: { $0.id == seriesID }),
              let episodeIndex = series[seriesIndex].episodes.firstIndex(where: { $0.id == episodeID }) else { return }
        // 只回填未知时长，不覆盖已有值。
        guard series[seriesIndex].episodes[episodeIndex].duration <= 0 else { return }
        series[seriesIndex].episodes[episodeIndex].duration = duration
        save()
    }

    func markEpisodePlayed(seriesID: UUID, episodeID: UUID) {
        guard let seriesIndex = series.firstIndex(where: { $0.id == seriesID }),
              let episodeIndex = series[seriesIndex].episodes.firstIndex(where: { $0.id == episodeID }) else { return }
        series[seriesIndex].episodes[episodeIndex].played = true
        save()
    }

    func deleteSeries(id: UUID) {
        if let item = item(id: id) {
            for episode in item.episodes {
                decryptDownloadTasks[episode.id]?.cancel()
                decryptDownloadTasks.removeValue(forKey: episode.id)
                videoDecodersByEpisode.removeValue(forKey: episode.id)
                headersByEpisode.removeValue(forKey: episode.id)
                inlineCommentsByEpisode.removeValue(forKey: episode.id)
            }
        }
        series.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: baseDir.appendingPathComponent(id.uuidString, isDirectory: true))
        save()
    }

    /// 删一集已导入的视频文件（集保留，远程地址还在就能流式看）。
    func deleteLocalFile(seriesID: UUID, episodeID: UUID) {
        guard let seriesIndex = series.firstIndex(where: { $0.id == seriesID }),
              let episodeIndex = series[seriesIndex].episodes.firstIndex(where: { $0.id == episodeID }),
              let name = series[seriesIndex].episodes[episodeIndex].localFileName else { return }
        let item = series[seriesIndex]
        let url = baseDir.appendingPathComponent(item.id.uuidString, isDirectory: true)
            .appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        // 六期：解密缓存连带清（同地址换 key 时删下载即可重下）。
        removeDecryptCache(
            for: series[seriesIndex].episodes[episodeIndex],
            in: series[seriesIndex])
        series[seriesIndex].episodes[episodeIndex].localFileName = nil
        save()
    }

    // MARK: - 下载（远程流的整本/单集下载，走共享后台会话）

    /// 下载一集（远程地址的集；本地已有的直接跳过）。
    /// 后台会话：已有续传数据就断点续传，没有就从头下。
    func download(episode: VideoEpisode, in item: VideoSeries) {
        guard episode.localFileName == nil else { return }
        guard downloadProgress[episode.id] == nil else { return }
        // 六期 CENC：内存注册表有密钥走解密链；只有落盘标记
        // （重启后密钥不在本地）明确失败，不下加密文件冒充明文。
        if let descriptor = videoDecodersByEpisode[episode.id] {
            let media = descriptor.mediaURL ?? episode.remoteURL
            guard let media, !media.isEmpty else {
                downloadFailed[episode.id] =
                    "该集需要书源提供解密密钥，当前不可用（缺少加密视频地址）"
                return
            }
            startDecryptDownload(
                episode: episode, in: item, descriptor: descriptor, media: media)
            return
        }
        if episode.isEncrypted {
            downloadFailed[episode.id] =
                "该集需要书源提供解密密钥，当前不可用（密钥只保存在内存，重启后需重新获取该集内容）"
            return
        }
        guard let remote = episode.remoteURL, !remote.isEmpty,
              let url = URL(string: remote) else { return }
        downloadFailed.removeValue(forKey: episode.id)
        downloadNotes.removeValue(forKey: episode.id)
        downloadProgress[episode.id] = 0
        downloader.download(url: url, key: MediaDownloadKey(kind: .video, ownerID: item.id, episodeID: episode.id))
    }

    /// CENC 解密下载：进度/阶段走 downloadProgress/downloadNotes，
    /// 成功把解密缓存拷进本剧目录成 localFileName。
    private func startDecryptDownload(
        episode: VideoEpisode, in item: VideoSeries,
        descriptor: VideoDecoderDescriptor, media: String
    ) {
        downloadFailed.removeValue(forKey: episode.id)
        downloadProgress[episode.id] = 0
        downloadNotes[episode.id] = "准备解密"
        let seriesID = item.id
        let episodeID = episode.id
        let sourceID = item.sourceID
        decryptDownloadTasks[episodeID]?.cancel()
        decryptDownloadTasks[episodeID] = Task { [weak self] in
            do {
                let cacheURL = try await MediaDecrypt.decryptVideo(
                    descriptor: descriptor, mediaURLString: media,
                    sourceID: sourceID, episodeID: episodeID
                ) { progress in
                    Task { @MainActor in
                        guard let self,
                              self.downloadProgress[episodeID] != nil else { return }
                        self.downloadProgress[episodeID] = progress.fraction ?? 0
                        self.downloadNotes[episodeID] = progress.displayText
                    }
                }
                guard let self, !Task.isCancelled else { return }
                self.finishDecryptDownload(
                    seriesID: seriesID, episodeID: episodeID, cacheURL: cacheURL)
            } catch MediaDecryptError.cancelled {
                guard let self else { return }
                self.downloadProgress.removeValue(forKey: episodeID)
                self.downloadNotes.removeValue(forKey: episodeID)
            } catch {
                guard let self else { return }
                self.downloadProgress.removeValue(forKey: episodeID)
                self.downloadNotes.removeValue(forKey: episodeID)
                self.downloadFailed[episodeID] = error.localizedDescription
            }
            self?.decryptDownloadTasks.removeValue(forKey: episodeID)
        }
    }

    private func finishDecryptDownload(seriesID: UUID, episodeID: UUID, cacheURL: URL) {
        downloadProgress.removeValue(forKey: episodeID)
        downloadNotes.removeValue(forKey: episodeID)
        guard let seriesIndex = series.firstIndex(where: { $0.id == seriesID }),
              let episodeIndex = series[seriesIndex].episodes
                .firstIndex(where: { $0.id == episodeID }) else { return }
        let seriesDir = baseDir.appendingPathComponent(seriesID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: seriesDir, withIntermediateDirectories: true)
        let fileName = "\(episodeID.uuidString).mp4"
        let dest = seriesDir.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: cacheURL, to: dest)
        } catch {
            downloadFailed[episodeID] = "解密视频保存失败：\(error.localizedDescription)"
            return
        }
        series[seriesIndex].episodes[episodeIndex].localFileName = fileName
        downloadFailed.removeValue(forKey: episodeID)
        let item = series[seriesIndex]
        Task {
            let duration = await Self.mediaDuration(of: dest)
            self.updateEpisodeDuration(
                seriesID: item.id, episodeID: episodeID, duration: duration)
        }
        save()
    }

    /// 整本下载：逐集下载还没本地文件的集；本地文件本来就在设备上，不重复下。
    func downloadAll(series: VideoSeries) {
        for episode in series.episodes where episode.localFileName == nil {
            download(episode: episode, in: series)
        }
    }

    /// 失败后重试：有续传数据就接着下，没有就从头下。
    func retryDownload(episodeID: UUID) {
        guard let item = series.first(where: { $0.episodes.contains { $0.id == episodeID } }),
              let episode = item.episodes.first(where: { $0.id == episodeID }) else { return }
        downloadFailed.removeValue(forKey: episodeID)
        download(episode: episode, in: item)
    }

    /// 取消下载：续传数据留着，下次点下载能接着下。
    func cancelDownload(episodeID: UUID) {
        decryptDownloadTasks[episodeID]?.cancel()
        decryptDownloadTasks.removeValue(forKey: episodeID)
        if let item = series.first(where: { $0.episodes.contains { $0.id == episodeID } }) {
            downloader.cancel(key: MediaDownloadKey(kind: .video, ownerID: item.id, episodeID: episodeID))
        }
        downloadProgress.removeValue(forKey: episodeID)
        downloadNotes.removeValue(forKey: episodeID)
    }

    /// 本剧已下载文件总字节数（下载管理页用）。
    func downloadedBytes(seriesID: UUID) -> Int64 {
        let dir = baseDir.appendingPathComponent(seriesID.uuidString, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return 0 }
        return urls.reduce(0) { total, url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    private func finishDownload(episodeID: UUID, fileURL: URL, suggestedName: String?) {
        downloadProgress.removeValue(forKey: episodeID)
        guard let seriesIndex = series.firstIndex(where: { $0.episodes.contains { $0.id == episodeID } }),
              let episodeIndex = series[seriesIndex].episodes.firstIndex(where: { $0.id == episodeID }) else {
            try? FileManager.default.removeItem(at: fileURL)
            downloader.clearPendingFinish(episodeID: episodeID)
            return
        }
        let item = series[seriesIndex]
        let seriesDir = baseDir.appendingPathComponent(item.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: seriesDir, withIntermediateDirectories: true)
        // 落盘文件名尽量带扩展名（建议文件名 > 临时文件名），避免无扩展名文件。
        var fileName = suggestedName ?? fileURL.lastPathComponent
        if fileName.isEmpty { fileName = fileURL.lastPathComponent }
        var dest = seriesDir.appendingPathComponent(fileName)
        var suffix = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            let base = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            dest = seriesDir.appendingPathComponent(ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)")
            suffix += 1
        }
        do {
            try FileManager.default.moveItem(at: fileURL, to: dest)
        } catch {
            return
        }
        series[seriesIndex].episodes[episodeIndex].localFileName = dest.lastPathComponent
        downloader.clearPendingFinish(episodeID: episodeID)
        downloadFailed.removeValue(forKey: episodeID)
        downloadNotes.removeValue(forKey: episodeID)
        Task {
            let duration = await Self.mediaDuration(of: dest)
            self.updateEpisodeDuration(seriesID: item.id, episodeID: episodeID, duration: duration)
        }
        save()
    }

    // MARK: - 本地视频文件导入

    /// 导入一组视频文件成一部剧：多文件按文件名自然排序成集。
    /// 标题：多文件取共同父文件夹名，单文件取文件名（去扩展名）。
    /// 返回新建的剧（失败返回 nil）。
    @discardableResult
    func importVideoFiles(_ urls: [URL]) async -> VideoSeries? {
        let fileURLs = urls.filter {
            Self.videoExtensions.contains($0.pathExtension.lowercased())
        }
        guard !fileURLs.isEmpty else { return nil }
        let sorted = fileURLs.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        let seriesID = UUID()
        let seriesDir = baseDir.appendingPathComponent(seriesID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: seriesDir, withIntermediateDirectories: true)

        let title: String
        if sorted.count > 1 {
            let parents = Set(sorted.map { $0.deletingLastPathComponent().lastPathComponent })
            if parents.count == 1, let parent = parents.first, !parent.isEmpty {
                title = parent
            } else {
                title = sorted[0].deletingPathExtension().lastPathComponent
            }
        } else {
            title = sorted[0].deletingPathExtension().lastPathComponent
        }

        var episodes: [VideoEpisode] = []
        for (index, url) in sorted.enumerated() {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let fileName = url.lastPathComponent
            let dest = seriesDir.appendingPathComponent(fileName)
            // 同名文件已存在时加序号，不覆盖。
            var finalDest = dest
            var suffix = 2
            while FileManager.default.fileExists(atPath: finalDest.path) {
                finalDest = seriesDir.appendingPathComponent(
                    "\(url.deletingPathExtension().lastPathComponent) \(suffix).\(url.pathExtension)")
                suffix += 1
            }
            do {
                try FileManager.default.copyItem(at: url, to: finalDest)
            } catch {
                continue
            }
            let duration = await VideoStore.mediaDuration(of: finalDest)
            episodes.append(VideoEpisode(
                title: url.deletingPathExtension().lastPathComponent,
                duration: duration,
                localFileName: finalDest.lastPathComponent,
                order: index
            ))
        }
        guard !episodes.isEmpty else {
            try? FileManager.default.removeItem(at: seriesDir)
            return nil
        }
        let item = VideoSeries(id: seriesID, title: title, episodes: episodes)
        series.insert(item, at: 0)
        save()
        return item
    }

    /// 读视频文件时长（AVAsset，不播出来）。
    static func mediaDuration(of url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            return seconds.isFinite && seconds > 0 ? seconds : 0
        } catch {
            return 0
        }
    }

    // MARK: - 弹幕文件导入

    /// 给某一集导入弹幕文件（ass/srt），存在本剧 danmaku/ 下。
    /// 返回解析出的弹幕条数（0 = 文件打不开或没有弹幕）。
    @discardableResult
    func importDanmakuFile(seriesID: UUID, episodeID: UUID, url: URL) async -> Int {
        guard Self.danmakuExtensions.contains(url.pathExtension.lowercased()),
              let seriesIndex = series.firstIndex(where: { $0.id == seriesID }),
              let episodeIndex = series[seriesIndex].episodes.firstIndex(where: { $0.id == episodeID }) else { return 0 }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return 0 }
        let comments = DanmakuEngine.parse(data: data, fileExtension: url.pathExtension.lowercased())
        guard !comments.isEmpty else { return 0 }
        let dir = baseDir.appendingPathComponent(seriesID.uuidString, isDirectory: true)
            .appendingPathComponent("danmaku", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileName = "\(episodeID.uuidString).\(url.pathExtension.lowercased())"
        let dest = dir.appendingPathComponent(fileName)
        do {
            try data.write(to: dest, options: .atomic)
        } catch {
            return 0
        }
        series[seriesIndex].episodes[episodeIndex].danmakuFileName = fileName
        save()
        return comments.count
    }

    /// 删一集的弹幕文件（集保留）。
    func deleteDanmakuFile(seriesID: UUID, episodeID: UUID) {
        guard let seriesIndex = series.firstIndex(where: { $0.id == seriesID }),
              let episodeIndex = series[seriesIndex].episodes.firstIndex(where: { $0.id == episodeID }),
              let name = series[seriesIndex].episodes[episodeIndex].danmakuFileName else { return }
        let url = baseDir.appendingPathComponent(seriesID.uuidString, isDirectory: true)
            .appendingPathComponent("danmaku", isDirectory: true)
            .appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        series[seriesIndex].episodes[episodeIndex].danmakuFileName = nil
        save()
    }
}

// MARK: - 六期 书源内容 / 解密注册表

extension VideoStore {
    /// 内存注册表读取：CENC 解密描述（含 key，只进内存）。
    func videoDecoder(episodeID: UUID) -> VideoDecoderDescriptor? {
        videoDecodersByEpisode[episodeID]
    }

    func headers(episodeID: UUID) -> [String: String]? {
        headersByEpisode[episodeID]
    }

    func inlineComments(episodeID: UUID) -> [DpComment] {
        inlineCommentsByEpisode[episodeID] ?? []
    }

    /// 删一集解密缓存（媒体地址已知时）。
    func removeDecryptCache(for episode: VideoEpisode, in item: VideoSeries) {
        let media = videoDecodersByEpisode[episode.id]?.mediaURL
            ?? episode.remoteURL
        guard let media, !media.isEmpty else { return }
        MediaDecrypt.removeCacheFile(MediaDecrypt.videoCacheURL(
            sourceID: item.sourceID, episodeID: episode.id, mediaURL: media))
    }

    /// 应用书源 content 到某集：解析 video/headers/subtitles/
    /// audioVoices/voiceVariants/audioDecoder/videoDecoder/comments/
    /// audioBook/readerButton。全部先解析、失败抛错不写半成品。
    /// videoDecoder 只进内存注册表，落盘仅 needsVideoDecoder 标记；
    /// audioVoices/voiceVariants/audioDecoder 在视频侧只校验格式
    /// 不应用（音色/音频解密归有声侧）。
    func applySourceContent(seriesID: UUID, episodeID: UUID, content: Any) throws {
        guard let seriesIndex = series.firstIndex(where: { $0.id == seriesID }),
              let episodeIndex = series[seriesIndex].episodes
                .firstIndex(where: { $0.id == episodeID }) else {
            throw MediaDecryptError.failed("要应用书源内容的集不存在")
        }
        let dict = try MediaSourceContent.dictionary(from: content)

        var videoURL: String??
        var parsedHeaders: [String: String]?
        if let raw = dict["video"], !(raw is NSNull) {
            if let text = raw as? String {
                videoURL = text.isEmpty ? nil : text
            } else if let videoDict = raw as? [String: Any] {
                videoURL = MediaSourceContent.string(
                    videoDict, ["url", "video", "src"])
                parsedHeaders = MediaSourceContent.headers(videoDict["headers"])
            } else {
                throw MediaDecryptError.failed("video 不是地址字符串，无法应用书源内容")
            }
        } else if dict["video"] is NSNull {
            videoURL = .some(nil)
        }
        if parsedHeaders == nil {
            parsedHeaders = MediaSourceContent.headers(
                dict["headers"] ?? dict["videoHeaders"])
        }
        var subtitles: [AudioSubtitleCue]??
        if let raw = dict["subtitles"], !(raw is NSNull) {
            subtitles = try MediaSourceContent.subtitles(raw)
        } else if dict["subtitles"] is NSNull {
            subtitles = .some(nil)
        }
        if let raw = dict["audioVoices"], !(raw is NSNull) {
            _ = try MediaSourceContent.voices(raw)
        }
        if let raw = dict["voiceVariants"], !(raw is NSNull) {
            _ = try MediaSourceContent.voiceVariants(raw)
        }
        if let raw = dict["audioDecoder"], !(raw is NSNull) {
            _ = try AudioDecoderDescriptor.parse(raw)
        }
        var decoder: VideoDecoderDescriptor??
        if let raw = dict["videoDecoder"], !(raw is NSNull) {
            var parsed = try VideoDecoderDescriptor.parse(raw)
            if parsed.headers == nil, let parsedHeaders {
                parsed.headers = parsedHeaders
            }
            decoder = parsed
        } else if dict["videoDecoder"] is NSNull {
            decoder = .some(nil)
        }
        var commentContext: EpisodeCommentContext??
        var inlineComments: [DpComment]?
        if let raw = dict["commentContext"], !(raw is NSNull) {
            commentContext = try MediaSourceContent.commentContext(raw)
        } else if dict["commentContext"] is NSNull {
            commentContext = .some(nil)
        }
        if let raw = dict["comments"], !(raw is NSNull) {
            if raw is [Any] {
                inlineComments = try MediaSourceContent.inlineComments(raw)
            } else {
                commentContext = try MediaSourceContent.commentContext(raw)
            }
        }
        var audioBook: AudioBookLink??
        if let raw = dict["audioBook"], !(raw is NSNull) {
            audioBook = try MediaSourceContent.audioBookLink(raw)
        } else if dict["audioBook"] is NSNull {
            audioBook = .some(nil)
        }
        var readerButton: ReaderButtonConfig??
        if let raw = dict["readerButton"], !(raw is NSNull) {
            readerButton = try MediaSourceContent.readerButton(raw)
        } else if dict["readerButton"] is NSNull {
            readerButton = .some(nil)
        }

        if let videoURL {
            series[seriesIndex].episodes[episodeIndex].remoteURL = videoURL
        }
        if let subtitles {
            series[seriesIndex].episodes[episodeIndex].subtitles = subtitles
        }
        if let text = MediaSourceContent.string(
            dict, ["subtitleText", "subtitle", "lrc"]) {
            series[seriesIndex].episodes[episodeIndex].subtitleText = text
        }
        if let url = MediaSourceContent.string(
            dict, ["subtitleURL", "subtitleUrl", "subtitlesUrl"]) {
            series[seriesIndex].episodes[episodeIndex].subtitleURL = url
        }
        if let decoder {
            if let descriptor = decoder {
                videoDecodersByEpisode[episodeID] = descriptor
                series[seriesIndex].episodes[episodeIndex]
                    .needsVideoDecoder = true
            } else {
                videoDecodersByEpisode.removeValue(forKey: episodeID)
                series[seriesIndex].episodes[episodeIndex]
                    .needsVideoDecoder = nil
            }
        }
        if let commentContext {
            series[seriesIndex].episodes[episodeIndex].commentContext = commentContext
        }
        if let inlineComments {
            inlineCommentsByEpisode[episodeID] = inlineComments
        }
        if let parsedHeaders {
            headersByEpisode[episodeID] = parsedHeaders
        }
        if let chapterID = MediaSourceContent.string(
            dict, ["sourceChapterID", "chapterId", "chapterID"]) {
            series[seriesIndex].episodes[episodeIndex].sourceChapterID = chapterID
        }
        if let audioBook {
            series[seriesIndex].audioBook = audioBook
        }
        if let readerButton {
            series[seriesIndex].readerButton = readerButton
        }
        if let sourceID = MediaSourceContent.string(
            dict, ["sourceId", "sourceID", "source"]) {
            series[seriesIndex].sourceID = sourceID
        }
        if let commentBookUrl = MediaSourceContent.string(
            dict, ["commentBookUrl", "commentBookURL"]) {
            series[seriesIndex].commentBookUrl = commentBookUrl
        }
        if let commentOrigin = MediaSourceContent.string(dict, ["commentOrigin", "origin"]) {
            series[seriesIndex].commentOrigin = commentOrigin
        }
        save()
    }
}
