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
        series[seriesIndex].episodes[episodeIndex].localFileName = nil
        save()
    }

    // MARK: - 下载（远程流的整本/单集下载，走共享后台会话）

    /// 下载一集（远程地址的集；本地已有的直接跳过）。
    /// 后台会话：已有续传数据就断点续传，没有就从头下。
    func download(episode: VideoEpisode, in item: VideoSeries) {
        guard episode.localFileName == nil,
              let remote = episode.remoteURL, !remote.isEmpty,
              let url = URL(string: remote) else { return }
        guard downloadProgress[episode.id] == nil else { return }
        downloadFailed.removeValue(forKey: episode.id)
        downloadNotes.removeValue(forKey: episode.id)
        downloadProgress[episode.id] = 0
        downloader.download(url: url, key: MediaDownloadKey(kind: .video, ownerID: item.id, episodeID: episode.id))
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
