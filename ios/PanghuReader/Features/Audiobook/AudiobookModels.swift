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
    // 六期 书源协议字段（全部可选，旧 JSON 缺键兼容）：
    /// 内嵌字幕数组（集级）；nil = 书源没给，[] = 明确清除。
    var subtitles: [AudioSubtitleCue]?
    /// 内嵌字幕文本（LRC/SRT/WebVTT）。
    var subtitleText: String?
    /// 字幕地址（拉取只进内存，不落侧车）。
    var subtitleURL: String?
    /// 集级音色列表（覆盖书级）；[] = 清除集级覆盖。
    var audioVoices: [AudioVoice]?
    /// 各音色的音频/字幕变体；只有列表没有变体时不造地址。
    var voiceVariants: [AudioVoiceVariant]?
    /// 音频解密模块描述（config/headers 编码剔除，见 MediaDecrypt）。
    var audioDecoder: AudioDecoderDescriptor?
    /// 单集评论上下文（bookUrl/chapterIndex）；nil = 未配置评论。
    var commentContext: EpisodeCommentContext?
    /// 书源侧章节 id（评论/解密隔离用）。
    var sourceChapterID: String?

    init(id: UUID = UUID(), title: String, duration: Double = 0,
         localFileName: String? = nil, remoteURL: String? = nil,
         played: Bool = false, order: Int = 0,
         subtitles: [AudioSubtitleCue]? = nil, subtitleText: String? = nil,
         subtitleURL: String? = nil, audioVoices: [AudioVoice]? = nil,
         voiceVariants: [AudioVoiceVariant]? = nil,
         audioDecoder: AudioDecoderDescriptor? = nil,
         commentContext: EpisodeCommentContext? = nil,
         sourceChapterID: String? = nil) {
        self.id = id
        self.title = title
        self.duration = duration
        self.localFileName = localFileName
        self.remoteURL = remoteURL
        self.played = played
        self.order = order
        self.subtitles = subtitles
        self.subtitleText = subtitleText
        self.subtitleURL = subtitleURL
        self.audioVoices = audioVoices
        self.voiceVariants = voiceVariants
        self.audioDecoder = audioDecoder
        self.commentContext = commentContext
        self.sourceChapterID = sourceChapterID
    }

    /// 这一集有没有能播的音频（本地/远程/音色变体/解密模块任一）。
    var hasAudio: Bool {
        localFileName != nil || !(remoteURL ?? "").isEmpty
            || audioDecoder != nil
            || (voiceVariants ?? []).contains {
                !($0.audioURL ?? "").isEmpty || $0.audioDecoder != nil
            }
    }
    var isDownloaded: Bool { localFileName != nil }
    /// 是否加密集（有解密模块且无本地文件时走解密链）。
    var needsAudioDecrypt: Bool {
        audioDecoder != nil
            || (voiceVariants ?? []).contains { $0.audioDecoder != nil }
    }
    /// 是否带字幕来源（内嵌/文本/地址任一，变体也算）。
    var hasSubtitleSource: Bool {
        !(subtitles ?? []).isEmpty || !(subtitleText ?? "").isEmpty
            || !(subtitleURL ?? "").isEmpty
            || (voiceVariants ?? []).contains {
                !($0.subtitles ?? []).isEmpty
                    || !($0.subtitleText ?? "").isEmpty
                    || !($0.subtitleURL ?? "").isEmpty
            }
    }

    func voiceVariant(voiceID: String?) -> AudioVoiceVariant? {
        guard let voiceID else { return nil }
        return voiceVariants?.first { $0.voiceID == voiceID }
    }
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
    // 六期 书源协议字段（全部可选，旧 JSON 缺键兼容）：
    /// 书级音色列表；集级 audioVoices 非空时覆盖，集级 [] 清除覆盖。
    var audioVoices: [AudioVoice]?
    /// 每书记住的选中音色 id；nil = 默认音色。
    var selectedVoiceID: String?
    /// 关联有声书（audioBook）：播放页入口按 sourceID 在库中直达。
    var audioBook: AudioBookLink?
    /// 阅读按钮配置（readerButton，书源给的入口文案/动作）。
    var readerButton: ReaderButtonConfig?
    /// 书源 id（解密缓存隔离/关联匹配）。
    var sourceID: String?
    /// 单集评论的书标识（集级 commentContext 缺 bookUrl 时兜底）。
    var commentBookUrl: String?
    /// 单集评论来源（书源 origin）。
    var commentOrigin: String?

    init(id: UUID = UUID(), title: String, author: String = "", coverURL: String = "",
         episodes: [AudiobookEpisode] = [], currentEpisodeIndex: Int = 0,
         currentPosition: Double = 0, updatedAt: TimeInterval = Date().timeIntervalSince1970,
         audioVoices: [AudioVoice]? = nil, selectedVoiceID: String? = nil,
         audioBook: AudioBookLink? = nil, readerButton: ReaderButtonConfig? = nil,
         sourceID: String? = nil, commentBookUrl: String? = nil,
         commentOrigin: String? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.episodes = episodes
        self.currentEpisodeIndex = currentEpisodeIndex
        self.currentPosition = currentPosition
        self.updatedAt = updatedAt
        self.audioVoices = audioVoices
        self.selectedVoiceID = selectedVoiceID
        self.audioBook = audioBook
        self.readerButton = readerButton
        self.sourceID = sourceID
        self.commentBookUrl = commentBookUrl
        self.commentOrigin = commentOrigin
    }

    /// 某集生效的音色列表：集级非空覆盖书级；集级 [] 清除覆盖后
    /// 回落书级；都没有 = 无音色入口。
    func effectiveVoices(for episode: AudiobookEpisode?) -> [AudioVoice] {
        if let episodeVoices = episode?.audioVoices, !episodeVoices.isEmpty {
            return episodeVoices
        }
        return audioVoices ?? []
    }

    var selectedVoiceName: String? {
        guard let selectedVoiceID else { return nil }
        let all = (audioVoices ?? [])
            + episodes.flatMap { $0.audioVoices ?? [] }
        return all.first { $0.id == selectedVoiceID }?.name ?? selectedVoiceID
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

// MARK: - 六期 书源协议类型

/// 一个音色：id（书源标识）+ 显示名。
struct AudioVoice: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var desc: String?

    init(id: String, name: String, desc: String? = nil) {
        self.id = id
        self.name = name
        self.desc = desc
    }

    private enum CodingKeys: String, CodingKey {
        case id, voiceId, voiceID, value, name, title, label
        case desc, description, detail
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ keys: [CodingKeys]) -> String? {
            for key in keys {
                if let value = try? container.decodeIfPresent(String.self, forKey: key),
                   let value, !value.isEmpty {
                    return value
                }
            }
            return nil
        }
        id = string([.id, .voiceId, .voiceID, .value, .name, .title]) ?? ""
        name = string([.name, .title, .label]) ?? id
        desc = string([.desc, .description, .detail])
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(desc, forKey: .desc)
    }
}

/// 某音色在某集的变体：音频地址/解密模块 + 该音色字幕。
/// 书源只给音色列表没给变体时，切换明确提示、不造地址。
struct AudioVoiceVariant: Codable, Hashable {
    var voiceID: String
    var audioURL: String?
    var subtitleURL: String?
    var subtitles: [AudioSubtitleCue]?
    var subtitleText: String?
    var audioDecoder: AudioDecoderDescriptor?

    init(voiceID: String, audioURL: String? = nil, subtitleURL: String? = nil,
         subtitles: [AudioSubtitleCue]? = nil, subtitleText: String? = nil,
         audioDecoder: AudioDecoderDescriptor? = nil) {
        self.voiceID = voiceID
        self.audioURL = audioURL
        self.subtitleURL = subtitleURL
        self.subtitles = subtitles
        self.subtitleText = subtitleText
        self.audioDecoder = audioDecoder
    }

    private enum CodingKeys: String, CodingKey {
        case voiceID, voiceId, id, voice
        case audioURL, audio, audioUrl, url, src
        case subtitleURL, subtitleUrl, subtitles, subtitleText, subtitle, lrc
        case audioDecoder
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ keys: [CodingKeys]) -> String? {
            for key in keys {
                if let value = try? container.decodeIfPresent(String.self, forKey: key),
                   let value, !value.isEmpty {
                    return value
                }
            }
            return nil
        }
        voiceID = string([.voiceID, .voiceId, .id, .voice]) ?? ""
        audioURL = string([.audioURL, .audio, .audioUrl, .url, .src])
        subtitleURL = string([.subtitleURL, .subtitleUrl])
        subtitles = try container.decodeIfPresent(
            [AudioSubtitleCue].self, forKey: .subtitles)
        subtitleText = string([.subtitleText, .subtitle, .lrc])
        audioDecoder = try container.decodeIfPresent(
            AudioDecoderDescriptor.self, forKey: .audioDecoder)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(voiceID, forKey: .voiceID)
        try container.encodeIfPresent(audioURL, forKey: .audioURL)
        try container.encodeIfPresent(subtitleURL, forKey: .subtitleURL)
        try container.encodeIfPresent(subtitles, forKey: .subtitles)
        try container.encodeIfPresent(subtitleText, forKey: .subtitleText)
        try container.encodeIfPresent(audioDecoder, forKey: .audioDecoder)
    }

    var hasAudio: Bool {
        !(audioURL ?? "").isEmpty || audioDecoder != nil
    }
}

/// 单集评论上下文：评论通道按 bookUrl + chapterIndex 拉本集评论。
struct EpisodeCommentContext: Codable, Hashable {
    var bookUrl: String?
    var chapterIndex: Int?
    var chapterID: String?

    init(bookUrl: String? = nil, chapterIndex: Int? = nil,
         chapterID: String? = nil) {
        self.bookUrl = bookUrl
        self.chapterIndex = chapterIndex
        self.chapterID = chapterID
    }
}

/// 关联有声书（audioBook）：sourceID 在有声书库中匹配直达，
/// 匹配不到明确提示，不造入口。
struct AudioBookLink: Codable, Hashable {
    var sourceID: String?
    var bookUrl: String?
    var title: String?

    init(sourceID: String? = nil, bookUrl: String? = nil, title: String? = nil) {
        self.sourceID = sourceID
        self.bookUrl = bookUrl
        self.title = title
    }
}

/// 阅读按钮配置（readerButton）：书源给的入口文案/动作/链接。
struct ReaderButtonConfig: Codable, Hashable {
    var title: String?
    var action: String?
    var url: String?

    init(title: String? = nil, action: String? = nil, url: String? = nil) {
        self.title = title
        self.action = action
        self.url = url
    }
}
