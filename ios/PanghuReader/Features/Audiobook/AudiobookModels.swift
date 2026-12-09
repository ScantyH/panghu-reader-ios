import Foundation

/// 有声书一集：本地音频文件，或书源给的远程音频地址（以后接书源用）。
struct AudiobookEpisode: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    /// 秒；导入时读不到时长先记 0，播放器第一次播到时回填。
    var duration: Double
    /// 本书目录下的相对文件名，有值 = 已下载/已在本地，可离线听。
    var localFileName: String?
    /// 书源给的音频地址（远程流）；本地文件优先。
    var remoteURL: String?
    var played: Bool
    var order: Int

    init(id: UUID = UUID(), title: String, duration: Double = 0,
         localFileName: String? = nil, remoteURL: String? = nil,
         played: Bool = false, order: Int = 0) {
        self.id = id
        self.title = title
        self.duration = duration
        self.localFileName = localFileName
        self.remoteURL = remoteURL
        self.played = played
        self.order = order
    }

    /// 这一集有没有能播的音频（本地文件或远程地址）。
    var hasAudio: Bool { localFileName != nil || !(remoteURL ?? "").isEmpty }
    var isDownloaded: Bool { localFileName != nil }
}

/// 一本有声书：若干集 + 听到哪集、听到第几秒。
struct Audiobook: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    var author: String
    var coverURL: String
    var episodes: [AudiobookEpisode]
    var currentEpisodeIndex: Int
    /// 当前集已听秒数。
    var currentPosition: Double
    /// 最近一次听的时间戳（“继续听”按它排序）。
    var updatedAt: TimeInterval

    init(id: UUID = UUID(), title: String, author: String = "", coverURL: String = "",
         episodes: [AudiobookEpisode] = [], currentEpisodeIndex: Int = 0,
         currentPosition: Double = 0, updatedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.id = id
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.episodes = episodes
        self.currentEpisodeIndex = currentEpisodeIndex
        self.currentPosition = currentPosition
        self.updatedAt = updatedAt
    }

    var currentEpisode: AudiobookEpisode? {
        guard episodes.indices.contains(currentEpisodeIndex) else { return nil }
        return episodes[currentEpisodeIndex]
    }

    /// 全本总时长（未知时长的集按 0 计）。
    var totalDuration: Double { episodes.reduce(0) { $0 + $1.duration } }

    /// 已听秒数：播完的集按整集时长算 + 当前集进度。
    var listenedSeconds: Double {
        var total = 0.0
        for episode in episodes {
            if episode.played { total += episode.duration }
        }
        if let current = currentEpisode, !current.played {
            total += currentPosition
        }
        return total
    }

    var progressFraction: Double {
        guard totalDuration > 0 else { return 0 }
        return min(1, max(0, listenedSeconds / totalDuration))
    }

    /// 是否整本听完。
    var isFinished: Bool {
        !episodes.isEmpty && episodes.allSatisfy { $0.played }
    }

    /// 书架/列表上显示的进度文案，如“第 3 集 · 12:34 / 45:00”。
    var progressText: String {
        guard let current = currentEpisode else { return "未开始" }
        if isFinished { return "已听完" }
        return "第 \(currentEpisodeIndex + 1) 集 · \(AudiobookTimeFormatter.string(from: currentPosition)) / \(AudiobookTimeFormatter.string(from: current.duration))"
    }
}

/// 秒数 → “12:34” / “1:02:03”。
enum AudiobookTimeFormatter {
    static func string(from seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
