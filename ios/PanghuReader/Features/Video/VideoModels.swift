import Foundation

/// 视频一集：本地视频文件，或书源给的远程视频地址（以后接书源用）。
struct VideoEpisode: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    /// 秒；导入时读不到时长先记 0，播放器第一次播到时回填。
    var duration: Double
    /// 本剧目录下的相对文件名，有值 = 已在本地，可离线看。
    var localFileName: String?
    /// 书源给的视频地址（远程流）；本地文件优先。
    var remoteURL: String?
    /// 弹幕文件相对文件名（ass/srt，存在本剧目录 danmaku/ 下），没有 = 无弹幕。
    var danmakuFileName: String?
    var played: Bool
    var order: Int
    // 六期 书源协议字段（全部可选，旧 JSON 缺键兼容）：
    /// 需要 CENC 解密的标记。密钥只进 VideoStore 内存注册表、永不落盘；
    /// 重启后只有此标记时明确提示需要书源重新提供密钥。
    var needsVideoDecoder: Bool?
    /// 单集评论上下文（与有声同口径，视频页暂不展示评论 tab）。
    var commentContext: EpisodeCommentContext?
    var sourceChapterID: String?
    /// 书源内嵌字幕（视频字幕渲染未做，先存模型不丢数据）。
    var subtitles: [AudioSubtitleCue]?
    var subtitleText: String?
    var subtitleURL: String?

    init(id: UUID = UUID(), title: String, duration: Double = 0,
         localFileName: String? = nil, remoteURL: String? = nil,
         danmakuFileName: String? = nil, played: Bool = false, order: Int = 0,
         needsVideoDecoder: Bool? = nil,
         commentContext: EpisodeCommentContext? = nil,
         sourceChapterID: String? = nil,
         subtitles: [AudioSubtitleCue]? = nil, subtitleText: String? = nil,
         subtitleURL: String? = nil) {
        self.id = id
        self.title = title
        self.duration = duration
        self.localFileName = localFileName
        self.remoteURL = remoteURL
        self.danmakuFileName = danmakuFileName
        self.played = played
        self.order = order
        self.needsVideoDecoder = needsVideoDecoder
        self.commentContext = commentContext
        self.sourceChapterID = sourceChapterID
        self.subtitles = subtitles
        self.subtitleText = subtitleText
        self.subtitleURL = subtitleURL
    }

    /// 这一集有没有能播的视频（本地文件或远程地址）。
    var hasVideo: Bool { localFileName != nil || !(remoteURL ?? "").isEmpty }
    var isEncrypted: Bool { needsVideoDecoder == true }
    /// 已下载 = 本地已有文件（与 AudiobookEpisode 同口径）。
    var isDownloaded: Bool { localFileName != nil }
    var isLocal: Bool { localFileName != nil }
    var hasDanmaku: Bool { !(danmakuFileName ?? "").isEmpty }
}

/// 一部视频剧集：若干集 + 看到哪集、看到第几秒。
struct VideoSeries: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    var author: String
    var coverURL: String
    var episodes: [VideoEpisode]
    var currentEpisodeIndex: Int
    /// 当前集已看秒数。
    var currentPosition: Double
    /// 最近一次看的时间戳（“继续看”按它排序）。
    var updatedAt: TimeInterval
    // 六期 书源协议字段（全部可选，旧 JSON 缺键兼容）：
    var sourceID: String?
    var commentBookUrl: String?
    var commentOrigin: String?
    var audioBook: AudioBookLink?
    var readerButton: ReaderButtonConfig?

    init(id: UUID = UUID(), title: String, author: String = "", coverURL: String = "",
         episodes: [VideoEpisode] = [], currentEpisodeIndex: Int = 0,
         currentPosition: Double = 0, updatedAt: TimeInterval = Date().timeIntervalSince1970,
         sourceID: String? = nil, commentBookUrl: String? = nil,
         commentOrigin: String? = nil, audioBook: AudioBookLink? = nil,
         readerButton: ReaderButtonConfig? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.episodes = episodes
        self.currentEpisodeIndex = currentEpisodeIndex
        self.currentPosition = currentPosition
        self.updatedAt = updatedAt
        self.sourceID = sourceID
        self.commentBookUrl = commentBookUrl
        self.commentOrigin = commentOrigin
        self.audioBook = audioBook
        self.readerButton = readerButton
    }

    var currentEpisode: VideoEpisode? {
        guard episodes.indices.contains(currentEpisodeIndex) else { return nil }
        return episodes[currentEpisodeIndex]
    }

    /// 全剧总时长（未知时长的集按 0 计）。
    var totalDuration: Double { episodes.reduce(0) { $0 + $1.duration } }

    /// 已看秒数：看完的集按整集时长算 + 当前集进度。
    var watchedSeconds: Double {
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
        return min(1, max(0, watchedSeconds / totalDuration))
    }

    /// 是否整部看完。
    var isFinished: Bool {
        !episodes.isEmpty && episodes.allSatisfy { $0.played }
    }

    /// 书架/列表上显示的进度文案，如“第 3 集 · 12:34 / 45:00”。
    var progressText: String {
        guard let current = currentEpisode else { return "未开始" }
        if isFinished { return "已看完" }
        return "第 \(currentEpisodeIndex + 1) 集 · \(VideoTimeFormatter.string(from: currentPosition)) / \(VideoTimeFormatter.string(from: current.duration))"
    }
}

/// 秒数 → “12:34” / “1:02:03”。
enum VideoTimeFormatter {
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

// MARK: - 弹幕

/// 弹幕在屏幕上的位置模式（全局设置，三种取其一）。
enum DanmakuPosition: String, Codable, CaseIterable {
    case scroll  // 漂浮：从右向左飘过
    case top     // 顶部：固定在顶部，淡入淡出
    case bottom  // 底部：固定在底部，淡入淡出

    var displayName: String {
        switch self {
        case .scroll: return "漂浮"
        case .top: return "顶部"
        case .bottom: return "底部"
        }
    }
}

/// 一条弹幕：出现时间（视频内秒数）+ 文字 + 颜色。
/// 颜色是文件里带的（ass 的 \c 颜色 / srt 默认白）；“书源原色”关时统一白色。
struct DanmakuComment: Identifiable, Hashable {
    let id: UUID
    var time: Double
    var text: String
    /// #RRGGBB；nil = 白色。
    var colorHex: String?
    /// 文件里声明的模式（ass 样式名带 top/bottom 时）；默认漂浮。
    /// 注意：播放时以全局 DanmakuSettings.position 为准，文件模式只作备用。
    var position: DanmakuPosition

    init(id: UUID = UUID(), time: Double, text: String,
         colorHex: String? = nil, position: DanmakuPosition = .scroll) {
        self.id = id
        self.time = time
        self.text = text
        self.colorHex = colorHex
        self.position = position
    }
}

/// 弹幕设置（全 App 一份，UserDefaults 存 JSON）。
struct DanmakuSettings: Codable, Equatable {
    var enabled: Bool
    var position: DanmakuPosition
    /// false = 同一轨道上一条没飘完就不放下一条（宁可丢弹幕也不重叠）。
    var allowOverlap: Bool
    /// true = 用弹幕文件里的颜色；false = 全部白色。
    var useSourceColor: Bool

    static let defaults = DanmakuSettings(
        enabled: true, position: .scroll, allowOverlap: true, useSourceColor: true)

    private static let defaultsKey = "video.danmakuSettings"

    static func load() -> DanmakuSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(DanmakuSettings.self, from: data) else {
            return .defaults
        }
        return decoded
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }
}
