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
    /// 六期 只进内存的注册表：明文/解密下载 headers、内嵌评论。
    /// headers 可能带鉴权，永不落盘；重启后需书源重新给 content。
    private var headersByEpisode: [UUID: [String: String]] = [:]
    private var inlineCommentsByEpisode: [UUID: [DpComment]] = [:]
    /// 解密下载任务（集 id → 任务），取消下载时一并取消。
    private var decryptDownloadTasks: [UUID: Task<Void, Never>] = [:]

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
        if let book = book(id: id) {
            for episode in book.episodes {
                decryptDownloadTasks[episode.id]?.cancel()
                decryptDownloadTasks.removeValue(forKey: episode.id)
                headersByEpisode.removeValue(forKey: episode.id)
                inlineCommentsByEpisode.removeValue(forKey: episode.id)
            }
        }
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
        // 六期：字幕侧车与解密缓存连带清（按音色隔离的侧车全删）。
        _ = deleteSubtitleSidecars(bookID: bookID, episodeID: episodeID)
        recordDownloadedVoice(episodeID: episodeID, voiceID: nil, clear: true)
        removeDecryptCache(for: books[bookIndex].episodes[episodeIndex], in: book)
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
    /// 六期：选中音色有明文变体下变体地址；有 audioDecoder 走解密链
    /// （下载模块校验→下加密音频→分块变换→落本地文件）；选中音色
    /// 没有变体明确失败提示，不拿默认音色冒充。
    func download(episode: AudiobookEpisode, in book: Audiobook) {
        guard episode.localFileName == nil else { return }
        guard downloadProgress[episode.id] == nil else { return }
        let variant = episode.voiceVariant(voiceID: book.selectedVoiceID)
        if book.selectedVoiceID != nil, variant == nil,
           episode.voiceVariants != nil || episode.audioDecoder != nil
            || !(episode.remoteURL ?? "").isEmpty {
            // 书源给了音色体系但本集没给该音色变体：不造地址。
            if !(book.effectiveVoices(for: episode).isEmpty) {
                downloadFailed[episode.id] =
                    "书源只提供了音色列表，没有提供该音色的音频地址，本集无法下载"
                return
            }
        }
        if let variant, variant.audioDecoder == nil,
           let audio = variant.audioURL, !audio.isEmpty,
           let url = URL(string: audio) {
            downloadFailed.removeValue(forKey: episode.id)
            downloadNotes.removeValue(forKey: episode.id)
            downloadProgress[episode.id] = 0
            downloader.download(url: url, key: MediaDownloadKey(kind: .audiobook, ownerID: book.id, episodeID: episode.id))
            return
        }
        if let descriptor = variant?.audioDecoder ?? episode.audioDecoder {
            let media = variant?.audioURL ?? descriptor.mediaURL ?? episode.remoteURL
            guard let media, !media.isEmpty else {
                downloadFailed[episode.id] =
                    "该集需要书源提供解密模块，当前不可用（缺少加密音频地址）"
                return
            }
            startDecryptDownload(
                episode: episode, in: book, descriptor: descriptor, media: media)
            return
        }
        guard let remote = episode.remoteURL, !remote.isEmpty,
              let url = URL(string: remote) else { return }
        downloadFailed.removeValue(forKey: episode.id)
        downloadNotes.removeValue(forKey: episode.id)
        downloadProgress[episode.id] = 0
        downloader.download(url: url, key: MediaDownloadKey(kind: .audiobook, ownerID: book.id, episodeID: episode.id))
    }

    /// 解密下载：进度/阶段走 downloadProgress/downloadNotes，
    /// 成功把解密缓存拷进本书目录成 localFileName 并写字幕侧车。
    private func startDecryptDownload(
        episode: AudiobookEpisode, in book: Audiobook,
        descriptor: AudioDecoderDescriptor, media: String
    ) {
        downloadFailed.removeValue(forKey: episode.id)
        downloadProgress[episode.id] = 0
        downloadNotes[episode.id] = "准备解密"
        let bookID = book.id
        let episodeID = episode.id
        let sourceID = book.sourceID
        decryptDownloadTasks[episodeID]?.cancel()
        decryptDownloadTasks[episodeID] = Task { [weak self] in
            do {
                let cacheURL = try await MediaDecrypt.decryptAudio(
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
                    bookID: bookID, episodeID: episodeID, cacheURL: cacheURL)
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

    private func finishDecryptDownload(bookID: UUID, episodeID: UUID, cacheURL: URL) {
        downloadProgress.removeValue(forKey: episodeID)
        downloadNotes.removeValue(forKey: episodeID)
        guard let bookIndex = books.firstIndex(where: { $0.id == bookID }),
              let episodeIndex = books[bookIndex].episodes
                .firstIndex(where: { $0.id == episodeID }) else { return }
        let bookDir = baseDir.appendingPathComponent(bookID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: bookDir, withIntermediateDirectories: true)
        let ext = MediaDecrypt.sniffedAudioExtension(cacheURL) ?? "m4a"
        let fileName = "\(episodeID.uuidString).\(ext)"
        let dest = bookDir.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: cacheURL, to: dest)
        } catch {
            downloadFailed[episodeID] = "解密音频保存失败：\(error.localizedDescription)"
            return
        }
        books[bookIndex].episodes[episodeIndex].localFileName = fileName
        recordDownloadedVoice(episodeID: episodeID,
                              voiceID: books[bookIndex].selectedVoiceID)
        downloadFailed.removeValue(forKey: episodeID)
        writeSubtitleSidecarIfNeeded(
            book: books[bookIndex],
            episode: books[bookIndex].episodes[episodeIndex])
        let book = books[bookIndex]
        Task {
            let duration = await Self.audioDuration(of: dest)
            self.updateEpisodeDuration(
                bookID: book.id, episodeID: episodeID, duration: duration)
        }
        save()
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
        decryptDownloadTasks[episodeID]?.cancel()
        decryptDownloadTasks.removeValue(forKey: episodeID)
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
                let downloadable = !(episode.remoteURL ?? "").isEmpty
                    || episode.needsAudioDecrypt
                guard downloadable,
                      let name = episode.localFileName else { continue }
                let url = baseDir.appendingPathComponent(book.id.uuidString, isDirectory: true)
                    .appendingPathComponent(name)
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(size)
                }
            }
            // 六期：字幕侧车字节计入音频缓存。
            total += subtitleSidecarBytes(bookID: book.id)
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
                let downloadable = !(episode.remoteURL ?? "").isEmpty
                    || episode.needsAudioDecrypt
                guard downloadable else { continue }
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
                // 六期：字幕侧车 + 解密缓存连带清，字节计入释放量。
                freed += deleteSubtitleSidecars(
                    bookID: books[bookIndex].id, episodeID: episode.id)
                recordDownloadedVoice(episodeID: episode.id, voiceID: nil, clear: true)
                removeDecryptCache(for: episode, in: books[bookIndex])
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
        let topLevel = urls.reduce(Int64(0)) { total, url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
        // 六期：字幕侧车（subtitles/ 子目录）计入本书下载字节。
        return topLevel + subtitleSidecarBytes(bookID: bookID)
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
        recordDownloadedVoice(episodeID: episodeID,
                              voiceID: books[bookIndex].selectedVoiceID)
        // 六期：离线集同存字幕侧车（按当前音色隔离）。
        writeSubtitleSidecarIfNeeded(
            book: books[bookIndex],
            episode: books[bookIndex].episodes[episodeIndex])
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

// MARK: - 六期 书源内容 / 音色 / 字幕侧车

extension AudiobookStore {
    /// 内存注册表读取：明文播放/下载 headers（不落盘）。
    func headers(episodeID: UUID) -> [String: String]? {
        headersByEpisode[episodeID]
    }

    /// 内存注册表读取：书源内嵌评论（comments 数组形态）。
    func inlineComments(episodeID: UUID) -> [DpComment] {
        inlineCommentsByEpisode[episodeID] ?? []
    }

    /// 已下载文件属于哪个音色（UserDefaults 小表；nil = 默认/未知）。
    /// 切音色后本地文件与选中音色不一致时播放器改走变体地址，
    /// 不拿旧音色文件冒充新音色。
    func downloadedVoiceID(episodeID: UUID) -> String? {
        let map = UserDefaults.standard.dictionary(
            forKey: "audiobook.downloadedVoice") as? [String: String] ?? [:]
        return map[episodeID.uuidString]
    }

    func recordDownloadedVoice(episodeID: UUID, voiceID: String?,
                               clear: Bool = false) {
        var map = UserDefaults.standard.dictionary(
            forKey: "audiobook.downloadedVoice") as? [String: String] ?? [:]
        if clear {
            map.removeValue(forKey: episodeID.uuidString)
        } else if let voiceID {
            map[episodeID.uuidString] = voiceID
        } else {
            map.removeValue(forKey: episodeID.uuidString)
        }
        UserDefaults.standard.set(map, forKey: "audiobook.downloadedVoice")
    }

    /// 每书记住选中音色（nil = 默认音色）。
    func setSelectedVoice(bookID: UUID, voiceID: String?) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[index].selectedVoiceID = voiceID
        save()
    }

    /// 库中按 sourceID 找关联有声书（audioBook 入口直达用）。
    func book(sourceID: String) -> Audiobook? {
        books.first { $0.sourceID == sourceID }
    }

    /// 内嵌字幕（音色变体 > 集级；数组优先于文本），无内嵌返回空。
    func embeddedSubtitleCues(book: Audiobook, episode: AudiobookEpisode) -> [AudioSubtitleCue] {
        let variant = episode.voiceVariant(voiceID: book.selectedVoiceID)
        if let cues = variant?.subtitles, !cues.isEmpty {
            return AudioSubtitleParser.normalize(cues)
        }
        if let text = variant?.subtitleText, !text.isEmpty {
            let cues = AudioSubtitleParser.parseText(text)
            if !cues.isEmpty { return cues }
        }
        if let cues = episode.subtitles, !cues.isEmpty {
            return AudioSubtitleParser.normalize(cues)
        }
        if let text = episode.subtitleText, !text.isEmpty {
            return AudioSubtitleParser.parseText(text)
        }
        return []
    }

    // MARK: 字幕侧车（离线同存，按音色隔离）

    private func subtitlesDir(bookID: UUID) -> URL {
        let dir = baseDir.appendingPathComponent(bookID.uuidString, isDirectory: true)
            .appendingPathComponent("subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sidecarURL(bookID: UUID, episodeID: UUID, voiceID: String?) -> URL {
        let voiceHash = String(
            MediaDecrypt.sha256Hex(voiceID ?? "default").prefix(16))
        return subtitlesDir(bookID: bookID)
            .appendingPathComponent("\(episodeID.uuidString)-\(voiceHash).json")
    }

    /// 写侧车：含音色元数据；文件名 subtitles/<集id>-<音色哈希>.json。
    func saveSubtitleSidecar(book: Audiobook, episode: AudiobookEpisode,
                             cues: [AudioSubtitleCue]) {
        guard !cues.isEmpty else { return }
        let sidecar = AudioSubtitleSidecar(
            episodeID: episode.id.uuidString,
            voiceID: book.selectedVoiceID,
            voiceName: book.selectedVoiceName,
            cues: cues,
            savedAt: Date().timeIntervalSince1970)
        guard let data = try? JSONEncoder().encode(sidecar) else { return }
        try? data.write(
            to: sidecarURL(bookID: book.id, episodeID: episode.id,
                           voiceID: book.selectedVoiceID),
            options: .atomic)
    }

    /// 读侧车：只认当前音色的文件，且元数据 voiceID 必须一致。
    func loadSubtitleSidecar(book: Audiobook, episode: AudiobookEpisode) -> [AudioSubtitleCue]? {
        let url = sidecarURL(bookID: book.id, episodeID: episode.id,
                             voiceID: book.selectedVoiceID)
        guard let data = try? Data(contentsOf: url),
              let sidecar = try? JSONDecoder().decode(
                AudioSubtitleSidecar.self, from: data),
              sidecar.episodeID == episode.id.uuidString,
              sidecar.voiceID == book.selectedVoiceID,
              !sidecar.cues.isEmpty else {
            return nil
        }
        return AudioSubtitleParser.normalize(sidecar.cues)
    }

    /// 已下载集有内嵌字幕时同存侧车（下载完成/解密完成时调）。
    func writeSubtitleSidecarIfNeeded(book: Audiobook, episode: AudiobookEpisode) {
        guard episode.isDownloaded else { return }
        let cues = embeddedSubtitleCues(book: book, episode: episode)
        if !cues.isEmpty {
            saveSubtitleSidecar(book: book, episode: episode, cues: cues)
        }
    }

    /// 删一集全部音色的侧车，返回释放字节。
    @discardableResult
    func deleteSubtitleSidecars(bookID: UUID, episodeID: UUID) -> Int64 {
        let dir = subtitlesDir(bookID: bookID)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var freed: Int64 = 0
        for url in urls where url.lastPathComponent.hasPrefix(episodeID.uuidString) {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                freed += Int64(size)
            }
            try? FileManager.default.removeItem(at: url)
        }
        return freed
    }

    func subtitleSidecarBytes(bookID: UUID) -> Int64 {
        let dir = subtitlesDir(bookID: bookID)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        return urls.reduce(0) { total, url in
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    /// 删一集解密缓存（含嗅探扩展名硬链接）。
    func removeDecryptCache(for episode: AudiobookEpisode, in book: Audiobook) {
        let variant = episode.voiceVariant(voiceID: book.selectedVoiceID)
        guard let descriptor = variant?.audioDecoder ?? episode.audioDecoder,
              let media = variant?.audioURL ?? descriptor.mediaURL
                ?? episode.remoteURL else { return }
        let cacheURL = MediaDecrypt.audioCacheURL(
            sourceID: book.sourceID, episodeID: episode.id,
            descriptor: descriptor, mediaURL: media)
        MediaDecrypt.removeCacheFile(cacheURL)
        for ext in ["mp3", "m4a", "aac", "flac", "wav", "ogg"] {
            MediaDecrypt.removeCacheFile(
                cacheURL.deletingPathExtension().appendingPathExtension(ext))
        }
    }

    // MARK: applySourceContent

    /// 应用书源 content 到某集：解析 audio/headers/subtitles/
    /// audioVoices/voiceVariants/audioDecoder/videoDecoder/comments/
    /// audioBook/readerButton（及 sourceID/评论书标识等）。
    /// 全部字段先解析、任一失败抛错且不写半成品；键缺失不改旧值，
    /// 空数组清除对应字段，null 清除。videoDecoder 在有声侧只校验
    /// 格式不应用（视频密钥归 VideoStore 内存注册表）。
    func applySourceContent(bookID: UUID, episodeID: UUID, content: Any) throws {
        guard let bookIndex = books.firstIndex(where: { $0.id == bookID }),
              let episodeIndex = books[bookIndex].episodes
                .firstIndex(where: { $0.id == episodeID }) else {
            throw MediaDecryptError.failed("要应用书源内容的集不存在")
        }
        let dict = try MediaSourceContent.dictionary(from: content)

        // —— 先全部解析到临时值 ——
        var audioURL: String??
        var parsedHeaders: [String: String]?
        if let raw = dict["audio"], !(raw is NSNull) {
            if let text = raw as? String {
                audioURL = text.isEmpty ? nil : text
            } else if let audioDict = raw as? [String: Any] {
                audioURL = MediaSourceContent.string(
                    audioDict, ["url", "audio", "src"])
                parsedHeaders = MediaSourceContent.headers(audioDict["headers"])
            } else {
                throw MediaDecryptError.failed("audio 不是地址字符串，无法应用书源内容")
            }
        } else if dict["audio"] is NSNull {
            audioURL = .some(nil)
        }
        if parsedHeaders == nil {
            parsedHeaders = MediaSourceContent.headers(
                dict["headers"] ?? dict["audioHeaders"])
        }

        var subtitles: [AudioSubtitleCue]??
        if let raw = dict["subtitles"], !(raw is NSNull) {
            subtitles = try MediaSourceContent.subtitles(raw)
        } else if dict["subtitles"] is NSNull {
            subtitles = .some(nil)
        }
        var voices: [AudioVoice]??
        if let raw = dict["audioVoices"], !(raw is NSNull) {
            voices = try MediaSourceContent.voices(raw)
        } else if dict["audioVoices"] is NSNull {
            voices = .some(nil)
        }
        var bookVoices: [AudioVoice]??
        if let raw = dict["bookAudioVoices"], !(raw is NSNull) {
            bookVoices = try MediaSourceContent.voices(raw)
        }
        var variants: [AudioVoiceVariant]??
        if let raw = dict["voiceVariants"], !(raw is NSNull) {
            variants = try MediaSourceContent.voiceVariants(raw)
        } else if dict["voiceVariants"] is NSNull {
            variants = .some(nil)
        }
        var decoder: AudioDecoderDescriptor??
        if let raw = dict["audioDecoder"], !(raw is NSNull) {
            var parsed = try AudioDecoderDescriptor.parse(raw)
            if parsed.headers == nil, let parsedHeaders {
                parsed.headers = parsedHeaders
                parsed.hadHeaders = true
            }
            decoder = parsed
        } else if dict["audioDecoder"] is NSNull {
            decoder = .some(nil)
        }
        if let raw = dict["videoDecoder"], !(raw is NSNull) {
            _ = try VideoDecoderDescriptor.parse(raw)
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

        // —— 全部解析成功才落模型 ——
        if let audioURL {
            books[bookIndex].episodes[episodeIndex].remoteURL = audioURL
        }
        if let subtitles {
            books[bookIndex].episodes[episodeIndex].subtitles = subtitles
        }
        if let text = MediaSourceContent.string(
            dict, ["subtitleText", "subtitle", "lrc"]) {
            books[bookIndex].episodes[episodeIndex].subtitleText = text
        }
        if let url = MediaSourceContent.string(
            dict, ["subtitleURL", "subtitleUrl", "subtitlesUrl"]) {
            books[bookIndex].episodes[episodeIndex].subtitleURL = url
        }
        if let voices {
            // 集级音色：空数组清除集级覆盖（回落书级）。
            books[bookIndex].episodes[episodeIndex].audioVoices =
                (voices?.isEmpty == true) ? nil : voices
        }
        if let bookVoices {
            books[bookIndex].audioVoices =
                (bookVoices?.isEmpty == true) ? nil : bookVoices
        } else if dict["audioVoices"] != nil,
                  books[bookIndex].audioVoices == nil,
                  let voices, let voiceList = voices, !voiceList.isEmpty {
            // 书源只在集 content 给音色时，同步一份到书级，
            // 让其它集也能选音色（变体仍按集）。
            books[bookIndex].audioVoices = voiceList
        }
        if let variants {
            books[bookIndex].episodes[episodeIndex].voiceVariants =
                (variants?.isEmpty == true) ? nil : variants
        }
        if let decoder {
            books[bookIndex].episodes[episodeIndex].audioDecoder = decoder
        }
        if let commentContext {
            books[bookIndex].episodes[episodeIndex].commentContext = commentContext
        }
        if let inlineComments {
            inlineCommentsByEpisode[episodeID] = inlineComments
        }
        if let parsedHeaders {
            headersByEpisode[episodeID] = parsedHeaders
        }
        if let chapterID = MediaSourceContent.string(
            dict, ["sourceChapterID", "chapterId", "chapterID"]) {
            books[bookIndex].episodes[episodeIndex].sourceChapterID = chapterID
        }
        if let audioBook {
            books[bookIndex].audioBook = audioBook
        }
        if let readerButton {
            books[bookIndex].readerButton = readerButton
        }
        if let sourceID = MediaSourceContent.string(
            dict, ["sourceId", "sourceID", "source"]) {
            books[bookIndex].sourceID = sourceID
        }
        if let commentBookUrl = MediaSourceContent.string(
            dict, ["commentBookUrl", "commentBookURL"]) {
            books[bookIndex].commentBookUrl = commentBookUrl
        }
        if let commentOrigin = MediaSourceContent.string(dict, ["commentOrigin", "origin"]) {
            books[bookIndex].commentOrigin = commentOrigin
        }
        if let selected = MediaSourceContent.string(
            dict, ["selectedVoiceId", "selectedVoiceID"]) {
            books[bookIndex].selectedVoiceID = selected
        }
        save()
    }
}
