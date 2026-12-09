import Foundation

/// 有声书下载器：URLSession 下载任务，进度与完成回调给 AudiobookStore。
/// 注意：这是前台会话（default），App 切后台后下载可能被系统挂起；
/// 真后台下载要换 background 会话 + AppDelegate 回调，留给以后一版。
final class AudiobookDownloader: NSObject {
    var onProgress: ((UUID, Double) -> Void)?
    /// 集 id、临时文件、建议文件名（带扩展名）。
    var onFinished: ((UUID, URL, String?) -> Void)?
    var onFailed: ((UUID) -> Void)?

    private lazy var session: URLSession = {
        URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    }()

    /// 下载任务 id → 集 id。
    private var episodeIDs: [Int: UUID] = [:]

    func download(url: URL, episodeID: UUID) {
        let task = session.downloadTask(with: url)
        episodeIDs[task.taskIdentifier] = episodeID
        task.resume()
    }

    func cancel(episodeID: UUID) {
        session.getAllTasks { tasks in
            for task in tasks where self.episodeIDs[task.taskIdentifier] == episodeID {
                task.cancel()
            }
        }
        episodeIDs = episodeIDs.filter { $0.value != episodeID }
    }
}

extension AudiobookDownloader: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let episodeID = episodeIDs[downloadTask.taskIdentifier],
              totalBytesExpectedToWrite > 0 else { return }
        onProgress?(episodeID, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let episodeID = episodeIDs[downloadTask.taskIdentifier] else { return }
        episodeIDs.removeValue(forKey: downloadTask.taskIdentifier)
        onFinished?(episodeID, location, downloadTask.response?.suggestedFilename)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let episodeID = episodeIDs[task.taskIdentifier] else { return }
        // 取消也算失败的一种：调用方按失败清理进度即可。
        episodeIDs.removeValue(forKey: task.taskIdentifier)
        _ = error
        onFailed?(episodeID)
    }
}
