import Foundation

/// 下载任务的身份：哪类内容、属于哪本书/剧、哪一集。
/// 写进 URLSessionTask.taskDescription，随后台任务跨启动恢复。
struct MediaDownloadKey: Hashable, Codable {
    enum Kind: String, Codable {
        case audiobook
        case video
    }

    var kind: Kind
    /// 书 id / 剧 id。
    var ownerID: UUID
    var episodeID: UUID
}

/// 下载事件回调：AudiobookStore / VideoStore 按 kind 各注册一份，只收自己那类内容的事件。
struct MediaDownloadHandler {
    var onProgress: (MediaDownloadKey, Double) -> Void = { _, _ in }
    /// 集 id、暂存文件（已搬出系统临时目录）、建议文件名。
    var onFinished: (MediaDownloadKey, URL, String?) -> Void = { _, _, _ in }
    /// 集 id、失败原因（给用户看的短文案）。
    var onFailed: (MediaDownloadKey, String) -> Void = { _, _ in }
    /// 启动时恢复到的进行中任务：集 id、当前进度。
    var onRestored: (MediaDownloadKey, Double) -> Void = { _, _ in }
    /// 断点续传失败：服务端不支持 Range，已自动从头重下。
    var onResumeUnsupported: (MediaDownloadKey) -> Void = { _ in }
}

/// 已下载完、但所属 Store 还没来得及收尾的任务：
/// App 在后台唤醒时下载完成、或 App 被杀后下次启动才发现，
/// 暂存文件 + 记录先落盘，Store 启动时领走。
struct PendingFinish: Codable {
    var kind: MediaDownloadKey.Kind
    var ownerID: UUID
    var episodeID: UUID
    /// 暂存文件的绝对路径。
    var stagedPath: String
    var suggestedName: String?
}

/// 正在下载的任务（落盘）：App 被强制退出后下次启动靠它认出哪些任务丢了。
struct ActiveDownload: Codable {
    var key: MediaDownloadKey
    var url: String
}

/// 共享后台下载引擎：有声书 + 视频共用一个后台 URLSession。
/// 后台会话（background configuration + 标识符）让下载在切后台、锁屏后继续跑；
/// 下载完成时系统会唤醒 App（handleEventsForBackgroundURLSession），
/// App 被杀后下次启动也能从 getAllTasks 里恢复未完成的任务。
/// 线程模型：会话的 delegateQueue 是 .main，两个 Store 都是 @MainActor，
/// 所以本类所有状态只在主线程上碰，不再另加锁。
final class MediaBackgroundDownloader: NSObject {
    static let shared = MediaBackgroundDownloader()

    /// 后台会话标识符：App 每次启动用同一个标识符重建会话，系统才认得出是同一批任务。
    static let sessionIdentifier = "com.panghu.reader.media-download"

    /// 任务描述格式：panghu-media:<audiobook|video>:<书/剧 id>:<集 id>。
    static func taskDescription(for key: MediaDownloadKey) -> String {
        "panghu-media:\(key.kind.rawValue):\(key.ownerID.uuidString):\(key.episodeID.uuidString)"
    }

    static func key(from taskDescription: String?) -> MediaDownloadKey? {
        guard let taskDescription else { return nil }
        let parts = taskDescription.split(separator: ":")
        guard parts.count == 4, parts[0] == "panghu-media",
              let kind = MediaDownloadKey.Kind(rawValue: String(parts[1])),
              let ownerID = UUID(uuidString: String(parts[2])),
              let episodeID = UUID(uuidString: String(parts[3])) else { return nil }
        return MediaDownloadKey(kind: kind, ownerID: ownerID, episodeID: episodeID)
    }

    private var handlers: [MediaDownloadKey.Kind: MediaDownloadHandler] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        // 用户主动点的下载要立刻开始，别等系统挑 Wi-Fi/充电时机。
        config.isDiscretionary = false
        // 下载完成时唤醒 App 收尾。
        config.sessionSendsLaunchEvents = true
        // 没网时等网络恢复而不是立刻失败。
        config.waitsForConnectivity = true
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    /// 任务 id → 任务对象（取消要用对象）。
    private var liveTasks: [Int: URLSessionDownloadTask] = [:]
    /// 任务 id → 任务身份。
    private var taskKeys: [Int: MediaDownloadKey] = [:]
    /// 用续传数据起的任务 id：再失败说明服务端不支持 Range，改从头下。
    private var resumedTaskIDs: Set<Int> = []
    /// 进行中的任务（内存 + active.json 两份，启动时从磁盘恢复）。
    private var activeEntries: [MediaDownloadKey: String] = [:]
    /// 后台唤醒时系统给的收尾回调，urlSessionDidFinishEvents 里调。
    private var backgroundCompletionHandler: (() -> Void)?

    private override init() {
        super.init()
        activeEntries = Dictionary(
            uniqueKeysWithValues: loadActive().map { ($0.key, $0.url) }
        )
    }

    // MARK: - 目录

    private var downloadsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PanghuReader/Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var resumeDir: URL {
        downloadsDir.appendingPathComponent("resume", isDirectory: true)
    }

    private var stagingDir: URL {
        downloadsDir.appendingPathComponent("staging", isDirectory: true)
    }

    private var pendingFileURL: URL { downloadsDir.appendingPathComponent("pending.json") }
    private var activeFileURL: URL { downloadsDir.appendingPathComponent("active.json") }

    // MARK: - 注册与后台唤醒

    func registerHandler(_ kind: MediaDownloadKey.Kind, handler: MediaDownloadHandler) {
        handlers[kind] = handler
    }

    /// 系统在后台唤醒 App 处理下载完成事件时调：存下收尾回调并强制创建会话，
    /// 系统随即把挂起的代理事件派发出来。
    func setBackgroundCompletionHandler(_ handler: @escaping () -> Void, for identifier: String) {
        guard identifier == Self.sessionIdentifier else {
            // 不是我们的会话，别卡住系统。
            handler()
            return
        }
        backgroundCompletionHandler = handler
        _ = session
    }

    // MARK: - 下载 / 取消

    /// 开始下载一集：已有续传数据就断点续传，没有就从头下。
    /// 同一集已有进行中的任务时直接跳过（不重复建任务）。
    func download(url: URL, key: MediaDownloadKey) {
        if activeEntries[key] != nil || taskKeys.values.contains(key) { return }
        let task: URLSessionDownloadTask
        if let resumeData = loadResumeData(for: key.episodeID) {
            task = session.downloadTask(withResumeData: resumeData)
            resumedTaskIDs.insert(task.taskIdentifier)
            // 旧续传数据已用掉：这次无论成败都重新生成（成功后删，失败时再取）。
            removeResumeData(for: key.episodeID)
        } else {
            task = session.downloadTask(with: url)
        }
        task.taskDescription = Self.taskDescription(for: key)
        liveTasks[task.taskIdentifier] = task
        taskKeys[task.taskIdentifier] = key
        recordActive(key, url: url.absoluteString)
        task.resume()
    }

    /// 取消下载：用 cancel(byProducingResumeData:) 留下续传数据，下次点重试能接着下。
    func cancel(key: MediaDownloadKey) {
        guard let task = task(for: key) else {
            removeActive(key)
            return
        }
        task.cancel(byProducingResumeData: { [weak self] data in
            if let data { self?.saveResumeData(data, for: key.episodeID) }
        })
        liveTasks.removeValue(forKey: task.taskIdentifier)
        taskKeys.removeValue(forKey: task.taskIdentifier)
        resumedTaskIDs.remove(task.taskIdentifier)
        removeActive(key)
    }

    /// 启动时恢复：把后台会话里还没跑完的任务重新挂到回调上；
    /// active 里有、但既没有活任务、也没有待收尾记录的 = App 被强制退出时中断的，报失败可重试。
    func restoreTasks() {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            var liveKeys = Set<MediaDownloadKey>()
            for task in tasks {
                guard let downloadTask = task as? URLSessionDownloadTask,
                      let key = Self.key(from: downloadTask.taskDescription) else { continue }
                self.liveTasks[downloadTask.taskIdentifier] = downloadTask
                self.taskKeys[downloadTask.taskIdentifier] = key
                liveKeys.insert(key)
                let expected = downloadTask.countOfBytesExpectedToReceive
                let received = downloadTask.countOfBytesReceived
                let progress: Double = expected > 0 ? Double(received) / Double(expected) : 0
                self.handlers[key.kind]?.onRestored(key, progress)
            }
            let lost = self.activeEntries.keys.filter {
                !liveKeys.contains($0) && !self.hasPendingFinish(for: $0)
            }
            for key in lost {
                self.removeActive(key)
                self.handlers[key.kind]?.onFailed(key, "下载中断，请重试")
            }
        }
    }

    // MARK: - 待收尾记录

    /// Store 启动时领走属于自己的、已下载完但还没收尾的任务。
    func drainPendingFinishes(for kind: MediaDownloadKey.Kind) -> [PendingFinish] {
        var pending = loadPending()
        let mine = pending.filter { $0.kind == kind }
        guard !mine.isEmpty else { return [] }
        pending.removeAll { $0.kind == kind }
        savePending(pending)
        return mine
    }

    /// Store 收尾成功后清掉对应记录（后台唤醒路径靠它防重复收尾）。
    func clearPendingFinish(episodeID: UUID) {
        var pending = loadPending()
        let before = pending.count
        pending.removeAll { $0.episodeID == episodeID }
        if pending.count != before { savePending(pending) }
    }

    private func hasPendingFinish(for key: MediaDownloadKey) -> Bool {
        loadPending().contains { $0.episodeID == key.episodeID }
    }

    private func recordPendingFinish(key: MediaDownloadKey, stagedFileName: String, suggestedName: String?) {
        var pending = loadPending()
        pending.removeAll { $0.episodeID == key.episodeID }
        pending.append(PendingFinish(
            kind: key.kind, ownerID: key.ownerID, episodeID: key.episodeID,
            stagedPath: stagingDir.appendingPathComponent(stagedFileName).path,
            suggestedName: suggestedName
        ))
        savePending(pending)
    }

    // MARK: - 续传数据与进行中记录（落盘）

    private func resumeDataURL(for episodeID: UUID) -> URL {
        resumeDir.appendingPathComponent("\(episodeID.uuidString).resume")
    }

    private func loadResumeData(for episodeID: UUID) -> Data? {
        try? Data(contentsOf: resumeDataURL(for: episodeID))
    }

    private func saveResumeData(_ data: Data, for episodeID: UUID) {
        try? FileManager.default.createDirectory(at: resumeDir, withIntermediateDirectories: true)
        try? data.write(to: resumeDataURL(for: episodeID), options: .atomic)
    }

    private func removeResumeData(for episodeID: UUID) {
        try? FileManager.default.removeItem(at: resumeDataURL(for: episodeID))
    }

    private func loadActive() -> [ActiveDownload] {
        guard let data = try? Data(contentsOf: activeFileURL),
              let decoded = try? JSONDecoder().decode([ActiveDownload].self, from: data) else { return [] }
        return decoded
    }

    private func saveActive() {
        let entries = activeEntries.map { ActiveDownload(key: $0.key, url: $0.value) }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: activeFileURL, options: .atomic)
    }

    private func recordActive(_ key: MediaDownloadKey, url: String) {
        activeEntries[key] = url
        saveActive()
    }

    private func removeActive(_ key: MediaDownloadKey) {
        guard activeEntries.removeValue(forKey: key) != nil else { return }
        saveActive()
    }

    private func loadPending() -> [PendingFinish] {
        guard let data = try? Data(contentsOf: pendingFileURL),
              let decoded = try? JSONDecoder().decode([PendingFinish].self, from: data) else { return [] }
        return decoded
    }

    private func savePending(_ pending: [PendingFinish]) {
        guard let data = try? JSONEncoder().encode(pending) else { return }
        try? data.write(to: pendingFileURL, options: .atomic)
    }

    // MARK: - 内部工具

    private func task(for key: MediaDownloadKey) -> URLSessionDownloadTask? {
        guard let taskID = taskKeys.first(where: { $0.value == key })?.key else { return nil }
        return liveTasks[taskID]
    }

    /// 系统临时目录里的下载文件只在本次回调内有效，立刻搬到暂存目录。
    private func stageDownloadedFile(from location: URL, key: MediaDownloadKey, suggestedName: String?) -> URL? {
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let rawName = suggestedName ?? location.lastPathComponent
        var fileName = "\(key.episodeID.uuidString)-\(rawName)"
        if fileName.isEmpty { fileName = key.episodeID.uuidString }
        var dest = stagingDir.appendingPathComponent(fileName)
        var suffix = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            let base = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            dest = stagingDir.appendingPathComponent(ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)")
            suffix += 1
        }
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    private static func reason(for error: NSError) -> String {
        switch error.code {
        case NSURLErrorNotConnectedToInternet: return "无网络连接"
        case NSURLErrorTimedOut: return "连接超时"
        case NSURLErrorNetworkConnectionLost: return "网络中断"
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost: return "连不上服务器"
        default: return "下载失败"
        }
    }
}

extension MediaBackgroundDownloader: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let key = taskKeys[downloadTask.taskIdentifier],
              totalBytesExpectedToWrite > 0 else { return }
        handlers[key.kind]?.onProgress(key, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let key = taskKeys[downloadTask.taskIdentifier] else { return }
        liveTasks.removeValue(forKey: downloadTask.taskIdentifier)
        taskKeys.removeValue(forKey: downloadTask.taskIdentifier)
        resumedTaskIDs.remove(downloadTask.taskIdentifier)
        removeResumeData(for: key.episodeID)
        removeActive(key)
        guard let staged = stageDownloadedFile(
            from: location, key: key, suggestedName: downloadTask.response?.suggestedFilename
        ) else {
            handlers[key.kind]?.onFailed(key, "下载完成但文件保存失败")
            return
        }
        // 先记 pending 再通知：通知后 App 被杀也能在下次启动恢复。
        recordPendingFinish(
            key: key, stagedFileName: staged.lastPathComponent,
            suggestedName: downloadTask.response?.suggestedFilename
        )
        handlers[key.kind]?.onFinished(key, staged, downloadTask.response?.suggestedFilename)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let key = taskKeys[task.taskIdentifier] else { return }
        liveTasks.removeValue(forKey: task.taskIdentifier)
        taskKeys.removeValue(forKey: task.taskIdentifier)
        // 没错 = 成功，didFinishDownloadingTo 已处理。
        guard let error = error as NSError? else { return }
        // 用户取消：续传数据已在 cancel 回调里存好，不算失败。
        if error.code == NSURLErrorCancelled { return }
        // 保存新的续传数据（服务端支持 Range 时才有）。
        if let resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            saveResumeData(resumeData, for: key.episodeID)
        }
        if resumedTaskIDs.contains(task.taskIdentifier) {
            // 用续传数据起的任务又失败了：服务端不支持断点续传，改从头下一次。
            resumedTaskIDs.remove(task.taskIdentifier)
            removeResumeData(for: key.episodeID)
            handlers[key.kind]?.onResumeUnsupported(key)
            if let urlString = activeEntries[key], let url = URL(string: urlString) {
                // 先清掉进行中记录再重下，否则 download(url:key:) 会因“已有任务”直接跳过。
                removeActive(key)
                download(url: url, key: key)
            } else {
                removeActive(key)
                handlers[key.kind]?.onFailed(key, "下载失败")
            }
            return
        }
        removeActive(key)
        handlers[key.kind]?.onFailed(key, Self.reason(for: error))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard session.configuration.identifier == Self.sessionIdentifier else { return }
        if let handler = backgroundCompletionHandler {
            backgroundCompletionHandler = nil
            handler()
        }
    }
}
