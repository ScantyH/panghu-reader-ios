import AVFoundation
import Foundation

/// 有声书数据：书目 + 进度落盘，音频文件落在 Application Support。
/// 目录与 CustomReaderThemeStore（PanghuReader/CustomThemes）同口径：
/// Application Support/PanghuReader/Audiobooks/audiobooks.json，
/// 每本书的音频在 Audiobooks/<书 id>/ 下。
@MainActor
final class AudiobookStore: ObservableObject {
    static let shared = AudiobookStore()

    @Published private(set) var books: [Audiobook] = []
    /// 下载进度：集 id → 0...1（下载中才有值）。
    @Published private(set) var downloadProgress: [UUID: Double] = [:]
    /// 下载失败的集：集 id → 原因（点重试可再下）。
    @Published private(set) var downloadFailed: [UUID: String] = [:]
    /// 下载中的提示（如“服务器不支持断点续传，已从头下载”），成功/失败/取消后清除。
    @Published private(set) var downloadNotes: [UUID: String] = [:]

    /// 导入支持的音频扩展名（与 DocumentImportCenter 共用）。
    static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "flac", "wav", "ogg", "opus"]

    private let downloader = MediaBackgroundDownloader.shared
    private var saveTask: Task<Void, Never>?

    private var baseDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PanghuReader/Audiobooks", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var fileURL: URL { baseDir.appendingPathComponent("audiobooks.json") }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([Audiobook].self, from: data) {
            books = decoded
        }
        // 1.9.111：下载走共享后台会话（切后台继续下、杀 App 可恢复、断点续传）。
        downloader.registerHandler(.audiobook, handler: MediaDownloadHandler(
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
        for pending in downloader.drainPendingFinishes(for: .audiobook) {
            finishDownload(episodeID: pending.episodeID, fileURL: URL(fileURLWithPath: pending.stagedPath), suggestedName: pending.suggestedName)
        }
        downloader.restoreTasks()
    }

    func book(id: UUID) -> Audiobook? {
        books.first { $0.id == id }
    }

    /// 最近在听的那本（有进度且没听完），书架“继续听”用它。
    var continueListeningBook: Audiobook? {
        books
            .filter { !$0.episodes.isEmpty && ($0.currentPosition > 1 || $0.currentEpisodeIndex > 0) && !$0.isFinished }
            .max { $0.updatedAt < $1.updatedAt }
    }

    /// 某集的本地音频文件 URL（已下载/已导入才有）。
    func localFileURL(for episode: AudiobookEpisode, in book: Audiobook) -> URL? {
        guard let name = episode.localFileName else { return nil }
        let url = baseDir.appendingPathComponent(book.id.uuidString, isDirectory: true)
            .appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 落盘

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(books) else { return }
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

    func updateProgress(bookID: UUID, episodeIndex: Int, position: Double) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[index].currentEpisodeIndex = episodeIndex
        books[index].currentPosition = position
        books[index].updatedAt = Date().timeIntervalSince1970
        saveProgressDebounced()
    }

    func updateEpisodeDuration(bookID: UUID, episodeID: UUID, duration: Double) {
        guard duration > 0,
              let bookIndex = books.firstIndex(where: { $0.id == bookID }),
              let episodeIndex = books[bookIndex].episodes.firstIndex(where: { $0.id == episodeID }) else { return }
        // 只回填未知时长，不覆盖已有值。
        guard books[bookIndex].episodes[episodeIndex].duration <= 0 else { return }
        books[bookIndex].episodes[episodeIndex].duration = duration
        save()
    }

    func markEpisodePlayed(bookID: UUID, episodeID: UUID) {
        guard let bookIndex = books.firstIndex(where: { $0.id == bookID }),
              let episodeIndex = books[bookIndex].episodes.firstIndex(where: { $0.id == episodeID }) else { return }
        books[bookIndex].episodes[episodeIndex].played = true
        save()
    }

    func deleteBook(id: UUID) {
        books.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: baseDir.appendingPathComponent(id.uuidString, isDirectory: true))
        save()
    }

    /// 删一集已下载的音频文件（集保留，远程地址还在就能流式播）。
    func deleteDownloadedFile(bookID: UUID, episodeID: UUID) {
        guard let bookIndex = books.firstIndex(where: { $0.id == bookID }),
              let episodeIndex = books[bookIndex].episodes.firstIndex(where: { $0.id == episodeID }),
              let name = books[bookIndex].episodes[episodeIndex].localFileName else { return }
        let book = books[bookIndex]
        let url = baseDir.appendingPathComponent(book.id.uuidString, isDirectory: true)
            .appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        books[bookIndex].episodes[episodeIndex].localFileName = nil
        save()
    }

    // MARK: - 本地音频文件导入

    /// 导入一组音频文件成一本有声书：多文件按文件名自然排序成集。
    /// 标题：多文件取共同父文件夹名，单文件取文件名（去扩展名）。
    /// 返回新建的书（失败返回 nil）。
    @discardableResult
    func importAudioFiles(_ urls: [URL]) async -> Audiobook? {
        let fileURLs = urls.filter {
            Self.audioExtensions.contains($0.pathExtension.lowercased())
        }
        guard !fileURLs.isEmpty else { return nil }
        let sorted = fileURLs.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        let bookID = UUID()
        let bookDir = baseDir.appendingPathComponent(bookID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: bookDir, withIntermediateDirectories: true)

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

        var episodes: [AudiobookEpisode] = []
        for (index, url) in sorted.enumerated() {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let fileName = url.lastPathComponent
            let dest = bookDir.appendingPathComponent(fileName)
            // 同名文件已存在时加序号，不覆盖。
            var finalDest = dest
            var suffix = 2
            while FileManager.default.fileExists(atPath: finalDest.path) {
                finalDest = bookDir.appendingPathComponent(
                    "\(url.deletingPathExtension().lastPathComponent) \(suffix).\(url.pathExtension)")
                suffix += 1
            }
            do {
                try FileManager.default.copyItem(at: url, to: finalDest)
            } catch {
                continue
            }
            let duration = await AudiobookStore.audioDuration(of: finalDest)
            episodes.append(AudiobookEpisode(
                title: url.deletingPathExtension().lastPathComponent,
                duration: duration,
                localFileName: finalDest.lastPathComponent,
                order: index
            ))
        }
        guard !episodes.isEmpty else {
            try? FileManager.default.removeItem(at: bookDir)
            return nil
        }
        let book = Audiobook(id: bookID, title: title, episodes: episodes)
        books.insert(book, at: 0)
        save()
        return book
    }

    /// 读音频文件时长（AVAsset，不播出来）。
    static func audioDuration(of url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            return seconds.isFinite && seconds > 0 ? seconds : 0
        } catch {
            return 0
        }
    }

    // MARK: - 下载

    /// 下载一集（远程地址的集；本地已有的直接跳过）。
    /// 后台会话：已有续传数据就断点续传，没有就从头下。
    func download(episode: AudiobookEpisode, in book: Audiobook) {
        guard episode.localFileName == nil,
              let remote = episode.remoteURL, !remote.isEmpty,
              let url = URL(string: remote) else { return }
        guard downloadProgress[episode.id] == nil else { return }
        downloadFailed.removeValue(forKey: episode.id)
        downloadNotes.removeValue(forKey: episode.id)
        downloadProgress[episode.id] = 0
        downloader.download(url: url, key: MediaDownloadKey(kind: .audiobook, ownerID: book.id, episodeID: episode.id))
    }

    /// 整本缓存：逐集下载还没本地文件的集。
    func downloadAll(book: Audiobook) {
        for episode in book.episodes where episode.localFileName == nil {
            download(episode: episode, in: book)
        }
    }

    /// 失败后重试：有续传数据就接着下，没有就从头下。
    func retryDownload(episodeID: UUID) {
        guard let book = books.first(where: { $0.episodes.contains { $0.id == episodeID } }),
              let episode = book.episodes.first(where: { $0.id == episodeID }) else { return }
        downloadFailed.removeValue(forKey: episodeID)
        download(episode: episode, in: book)
    }

    /// 取消下载：续传数据留着，下次点下载能接着下。
    func cancelDownload(episodeID: UUID) {
        if let book = books.first(where: { $0.episodes.contains { $0.id == episodeID } }) {
            downloader.cancel(key: MediaDownloadKey(kind: .audiobook, ownerID: book.id, episodeID: episodeID))
        }
        downloadProgress.removeValue(forKey: episodeID)
        downloadNotes.removeValue(forKey: episodeID)
    }

    /// 已下载（可重新下载）音频总字节：只有带远程地址的集才算缓存，
    /// 本地导入的集是用户数据，不统计、不清理。
    var downloadedAudioBytes: Int64 {
        var total: Int64 = 0
        for book in books {
            for episode in book.episodes {
                guard let remote = episode.remoteURL, !remote.isEmpty,
                      let name = episode.localFileName else { continue }
                let url = baseDir.appendingPathComponent(book.id.uuidString, isDirectory: true)
                    .appendingPathComponent(name)
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// 三分类清理之「音频」：删已下载集的本地文件并清 localFileName
    /// （集与远程地址保留，可重新下载/流式播）；本地导入集不动。
    /// 正在下载的集先取消，避免清完又落盘。返回释放字节。
    @discardableResult
    func clearDownloadedAudio() -> Int64 {
        var freed: Int64 = 0
        var changed = false
        for bookIndex in books.indices {
            for episodeIndex in books[bookIndex].episodes.indices {
                let episode = books[bookIndex].episodes[episodeIndex]
                guard let remote = episode.remoteURL, !remote.isEmpty else { continue }
                if downloadProgress[episode.id] != nil {
                    cancelDownload(episodeID: episode.id)
                }
                guard let name = episode.localFileName else { continue }
                let url = baseDir.appendingPathComponent(
                    books[bookIndex].id.uuidString, isDirectory: true
                ).appendingPathComponent(name)
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    freed += Int64(size)
                }
                try? FileManager.default.removeItem(at: url)
                books[bookIndex].episodes[episodeIndex].localFileName = nil
                changed = true
            }
        }
        if changed { save() }
        return freed
    }

    /// 本书已下载文件总字节数（下载管理页用）。
    func downloadedBytes(bookID: UUID) -> Int64 {
        let dir = baseDir.appendingPathComponent(bookID.uuidString, isDirectory: true)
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
        guard let bookIndex = books.firstIndex(where: { $0.episodes.contains { $0.id == episodeID } }),
              let episodeIndex = books[bookIndex].episodes.firstIndex(where: { $0.id == episodeID }) else {
            try? FileManager.default.removeItem(at: fileURL)
            downloader.clearPendingFinish(episodeID: episodeID)
            return
        }
        let book = books[bookIndex]
        let bookDir = baseDir.appendingPathComponent(book.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: bookDir, withIntermediateDirectories: true)
        // 落盘文件名尽量带扩展名（建议文件名 > 临时文件名），避免无扩展名文件。
        var fileName = suggestedName ?? fileURL.lastPathComponent
        if fileName.isEmpty { fileName = fileURL.lastPathComponent }
        var dest = bookDir.appendingPathComponent(fileName)
        var suffix = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            let base = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            dest = bookDir.appendingPathComponent(ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)")
            suffix += 1
        }
        do {
            try FileManager.default.moveItem(at: fileURL, to: dest)
        } catch {
            return
        }
        books[bookIndex].episodes[episodeIndex].localFileName = dest.lastPathComponent
        downloader.clearPendingFinish(episodeID: episodeID)
        downloadFailed.removeValue(forKey: episodeID)
        downloadNotes.removeValue(forKey: episodeID)
        Task {
            let duration = await Self.audioDuration(of: dest)
            self.updateEpisodeDuration(bookID: book.id, episodeID: episodeID, duration: duration)
        }
        save()
    }
}
