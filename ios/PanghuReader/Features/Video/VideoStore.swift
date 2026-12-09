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

    /// 导入支持的视频扩展名（与 DocumentImportCenter 共用）。
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "flv", "wmv", "webm", "3gp"]
    /// 导入支持的弹幕扩展名。
    static let danmakuExtensions: Set<String> = ["ass", "srt"]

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
