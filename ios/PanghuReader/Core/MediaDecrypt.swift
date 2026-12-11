import CommonCrypto
import CryptoKit
import Foundation

/// 六期 解密宿主接口：audioDecoder（书源 JS 模块变换）+ CENC videoDecoder。
///
/// 边界（文档明示不给真实密钥/算法/密封授权构造，本文件不编造）：
/// - audioDecoder：书源在 content 里给模块地址 + 固定 SHA-256 + ABI + config，
///   App 下载校验后在 ScriptRuntime 沙箱（allowHTTP=false）里分块变换整集，
///   落缓存后本地播放。密封授权（signed-audio-module-v1 的 endpoint/
///   keyEndpoint/签名域）构造未公开：descriptor 带这类字段但没给可执行
///   config 时明确报不可用，不猜签名拼接。
/// - CENC：书源给 {type:"cenc", key:"32 位 hex"}，App 原生 AES-128-CTR
///   解密非分片 MP4 落缓存（等长同偏移、不转码）后本地播放。key 只进内存
///   （VideoStore 注册表），descriptor 不做 Codable、永不落盘/进日志。
/// - 无脚本/无密钥/字段缺失一律明确提示不可用，不造假数据、不静默降级。

enum MediaDecryptError: LocalizedError {
    /// audioDecoder 侧不可用（缺模块/ABI 不符/config 缺失等）。
    case audioUnavailable(String)
    /// videoDecoder 侧不可用（缺密钥/格式错/重启后密钥不在本地等）。
    case videoUnavailable(String)
    /// 执行期失败（下载/校验/变换/解析），文案可直接给用户看。
    case failed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .audioUnavailable(let reason):
            return "该集需要书源提供解密模块，当前不可用（\(reason)）"
        case .videoUnavailable(let reason):
            return "该集需要书源提供解密密钥，当前不可用（\(reason)）"
        case .failed(let message):
            return message
        case .cancelled:
            return "已取消解密"
        }
    }
}

/// 解密进度（播放页/下载行/迷你播放器共用）：阶段文案 + 0...1（未知为 nil）。
struct MediaDecryptProgress: Equatable {
    var stage: String
    var fraction: Double?

    var displayText: String {
        if let fraction {
            return "\(stage) \(Int((min(1, max(0, fraction)) * 100).rounded()))%"
        }
        return stage
    }
}

/// JSON 兼容值（audioDecoder config 用）：可 Codable/Hashable，
/// 但 descriptor 编码时整体剔除 config，见 AudioDecoderDescriptor。
enum MediaJSONValue: Codable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([MediaJSONValue])
    case object([String: MediaJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MediaJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: MediaJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "不支持的 JSON 值")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    /// 从 JSONSerialization 的 Any 树转换；非 JSON 类型返回 nil。
    static func from(any value: Any) -> MediaJSONValue? {
        switch value {
        case is NSNull:
            return .null
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            // JSONSerialization 的 Bool 也是 NSNumber，靠 objCType 区分。
            if String(cString: number.objCType) == "c" {
                return .bool(number.boolValue)
            }
            return .number(number.doubleValue)
        case let bool as Bool:
            return .bool(bool)
        case let array as [Any]:
            var result: [MediaJSONValue] = []
            for item in array {
                guard let converted = from(any: item) else { return nil }
                result.append(converted)
            }
            return .array(result)
        case let dict as [String: Any]:
            var result: [String: MediaJSONValue] = [:]
            for (key, item) in dict {
                guard let converted = from(any: item) else { return nil }
                result[key] = converted
            }
            return .object(result)
        default:
            return nil
        }
    }

    /// 转回喂给 ScriptRuntime ctx 的 JSON 兼容 Any。
    var anyValue: Any {
        switch self {
        case .string(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .array(let value): return value.map { $0.anyValue }
        case .object(let value): return value.mapValues { $0.anyValue }
        case .null: return NSNull()
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

// MARK: - audioDecoder descriptor

/// 书源给的音频解密模块描述。落盘只存模块地址/摘要/ABI/媒体地址与
/// 「曾经带过 config/headers」标记；config（含可能的 keyHex）与 headers
/// 编码时剔除，只活在内存里，重启后需书源重新给 content。
struct AudioDecoderDescriptor: Codable, Hashable {
    static let panghuABI = "panghu-audio-transform-v1"
    static let cayABI = "cay-audio-block-v1"

    var moduleURL: String
    var sha256: String
    /// nil = 按 panghu-audio-transform-v1 约定（transform/decoder 入口）。
    var abi: String?
    /// 加密音频地址；nil 时用集的 remoteURL / 音色变体地址。
    var mediaURL: String?
    /// 只进内存：Codable 编码剔除。
    var config: [String: MediaJSONValue]?
    /// 只进内存：Codable 编码剔除。下载加密音频时带上。
    var headers: [String: String]?
    /// 落盘标记：书源曾经给过 config，重启后 config 不在本地时明确不可用，
    /// 不拿空 config 瞎变换出坏文件。
    var hadConfig: Bool
    var hadHeaders: Bool

    init(moduleURL: String, sha256: String, abi: String? = nil,
         mediaURL: String? = nil, config: [String: MediaJSONValue]? = nil,
         headers: [String: String]? = nil,
         hadConfig: Bool = false, hadHeaders: Bool = false) {
        self.moduleURL = moduleURL
        self.sha256 = sha256
        self.abi = abi
        self.mediaURL = mediaURL
        self.config = config
        self.headers = headers
        self.hadConfig = hadConfig || config != nil
        self.hadHeaders = hadHeaders || headers != nil
    }

    private enum CodingKeys: String, CodingKey {
        case moduleURL, sha256, abi, mediaURL, hadConfig, hadHeaders
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        moduleURL = try container.decode(String.self, forKey: .moduleURL)
        sha256 = try container.decode(String.self, forKey: .sha256)
        abi = try container.decodeIfPresent(String.self, forKey: .abi)
        mediaURL = try container.decodeIfPresent(String.self, forKey: .mediaURL)
        hadConfig = try container.decodeIfPresent(Bool.self, forKey: .hadConfig) ?? false
        hadHeaders = try container.decodeIfPresent(Bool.self, forKey: .hadHeaders) ?? false
        config = nil
        headers = nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(moduleURL, forKey: .moduleURL)
        try container.encode(sha256, forKey: .sha256)
        try container.encodeIfPresent(abi, forKey: .abi)
        try container.encodeIfPresent(mediaURL, forKey: .mediaURL)
        try container.encode(hadConfig, forKey: .hadConfig)
        try container.encode(hadHeaders, forKey: .hadHeaders)
        // config / headers 故意不编码：密钥类材料不落盘。
    }

    var effectiveABI: String { abi ?? Self.panghuABI }

    /// 解析书源 content 的 audioDecoder 值（孤岛式与扁平式都认）：
    /// - 孤岛式 {module:{url,sha256,abi}, config:{...}, audio/mediaUrl, headers}
    /// - 扁平式 {moduleUrl|url, sha256, abi, config, mediaUrl|audio, headers}
    ///   （扁平式同时给 url 与 mediaUrl/audio 时 url 是模块地址；
    ///    只给 url 时 url 是模块地址，加密音频地址走集的 remoteURL）
    /// 字段缺失/格式错/ABI 不匹配抛 audioUnavailable，文案带原因。
    static func parse(_ value: Any) throws -> AudioDecoderDescriptor {
        guard let dict = value as? [String: Any] else {
            throw MediaDecryptError.audioUnavailable("audioDecoder 不是对象")
        }
        // 密封授权形态（signed-audio-module-v1 + endpoint/keyEndpoint）：
        // 密码学构造文档未给，不编造；带可执行 config 的照常走模块链，
        // 只有授权端点、没有 config 的明确不可用。
        let type = MediaSourceContent.string(dict, ["type"])
        let module = dict["module"] as? [String: Any]
        let moduleURL = module.flatMap { MediaSourceContent.string($0, ["url", "moduleUrl", "moduleURL"]) }
            ?? MediaSourceContent.string(dict, ["moduleUrl", "moduleURL", "scriptUrl", "url"])
        let sha = module.flatMap { MediaSourceContent.string($0, ["sha256", "sha", "digest"]) }
            ?? MediaSourceContent.string(dict, ["sha256", "moduleSha256", "sha", "digest"])
        let abi = module.flatMap { MediaSourceContent.string($0, ["abi"]) }
            ?? MediaSourceContent.string(dict, ["abi"])
        guard let moduleURL, !moduleURL.isEmpty else {
            throw MediaDecryptError.audioUnavailable("缺少解密模块地址")
        }
        guard let moduleURLValue = URL(string: moduleURL),
              let scheme = moduleURLValue.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw MediaDecryptError.audioUnavailable("解密模块地址不是 http/https")
        }
        guard let sha, MediaDecrypt.isHex(sha, length: 64) else {
            throw MediaDecryptError.audioUnavailable("缺少模块 SHA-256 摘要或格式不对")
        }
        if let abi, abi != panghuABI, abi != cayABI {
            throw MediaDecryptError.audioUnavailable("ABI \(abi) 不支持")
        }
        var config: [String: MediaJSONValue]?
        if let rawConfig = dict["config"] {
            guard let configDict = rawConfig as? [String: Any],
                  let converted = MediaJSONValue.from(any: configDict),
                  case .object(let object) = converted else {
                throw MediaDecryptError.audioUnavailable("config 不是 JSON 对象")
            }
            config = object
        }
        if type == "signed-audio-module-v1", config == nil {
            throw MediaDecryptError.audioUnavailable(
                "书源只给了密封授权端点，授权构造未公开，无法换取解密配置")
        }
        if abi == cayABI {
            let keyHex = config?["keyHex"]?.stringValue
            guard let keyHex, !keyHex.isEmpty, MediaDecrypt.isHex(keyHex) else {
                throw MediaDecryptError.audioUnavailable(
                    "cay-audio-block-v1 需要 config.keyHex，书源未提供")
            }
        }
        let mediaURL = MediaSourceContent.string(
            dict, ["mediaUrl", "mediaURL", "audio", "audioUrl", "src"])
        let headers = MediaSourceContent.headers(dict["headers"])
        return AudioDecoderDescriptor(
            moduleURL: moduleURL, sha256: sha.lowercased(), abi: abi,
            mediaURL: mediaURL, config: config, headers: headers)
    }

    /// 播放/下载前复检（落盘恢复的 descriptor config 已剔除）。
    func validateForUse() throws {
        if let abi, abi != Self.panghuABI, abi != Self.cayABI {
            throw MediaDecryptError.audioUnavailable("ABI \(abi) 不支持")
        }
        if effectiveABI == Self.cayABI {
            let keyHex = config?["keyHex"]?.stringValue
            guard let keyHex, !keyHex.isEmpty, MediaDecrypt.isHex(keyHex) else {
                throw MediaDecryptError.audioUnavailable(
                    "config.keyHex 不在本地（不落盘保存），需重新获取该集内容")
            }
        } else if hadConfig, config == nil {
            throw MediaDecryptError.audioUnavailable(
                "解密配置不在本地（不落盘保存），需重新获取该集内容")
        }
    }
}

// MARK: - videoDecoder descriptor（只进内存）

/// CENC 解密描述：{type:"cenc", key:"32 位 hex"}。
/// 故意不做 Codable：key 只活在 VideoStore 内存注册表，
/// 落盘只有 VideoEpisode.needsVideoDecoder 标记。
struct VideoDecoderDescriptor: Hashable {
    /// 32 位十六进制（AES-128 密钥），小写归一。永不落盘/进日志。
    var keyHex: String
    var mediaURL: String?
    var headers: [String: String]?

    static func parse(_ value: Any) throws -> VideoDecoderDescriptor {
        guard let dict = value as? [String: Any] else {
            throw MediaDecryptError.videoUnavailable("videoDecoder 不是对象")
        }
        let type = MediaSourceContent.string(dict, ["type"])?.lowercased()
        guard type == "cenc" else {
            throw MediaDecryptError.videoUnavailable(
                "videoDecoder type \(type ?? "缺失") 不支持，只认 cenc")
        }
        guard let key = MediaSourceContent.string(dict, ["key", "keyHex"]),
              MediaDecrypt.isHex(key, length: 32) else {
            throw MediaDecryptError.videoUnavailable("缺少 32 位十六进制密钥或格式不对")
        }
        return VideoDecoderDescriptor(
            keyHex: key.lowercased(),
            mediaURL: MediaSourceContent.string(
                dict, ["mediaUrl", "mediaURL", "video", "videoUrl", "src"]),
            headers: MediaSourceContent.headers(dict["headers"]))
    }
}

// MARK: - 书源 content 解析工具

/// applySourceContent 共用：content 可为 [String: Any] / JSON Data / JSON 字符串。
/// 所有字段先解析成临时值、全部成功才由 Store 落到模型，失败抛错不写半成品。
enum MediaSourceContent {
    static func dictionary(from content: Any) throws -> [String: Any] {
        if let dict = content as? [String: Any] { return dict }
        let data: Data?
        if let raw = content as? Data {
            data = raw
        } else if let text = content as? String {
            data = Data(text.utf8)
        } else {
            data = nil
        }
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            throw MediaDecryptError.failed("书源内容不是 JSON 对象，无法应用")
        }
        return dict
    }

    static func has(_ dict: [String: Any], _ keys: [String]) -> Bool {
        keys.contains { dict[$0] != nil && !(dict[$0] is NSNull) }
    }

    static func isNull(_ dict: [String: Any], _ keys: [String]) -> Bool {
        keys.contains { dict[$0] is NSNull }
    }

    static func string(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let value = dict[key] as? NSNumber {
                return value.stringValue
            }
        }
        return nil
    }

    static func int(_ dict: [String: Any], _ keys: [String]) -> Int? {
        for key in keys {
            if let value = dict[key] as? NSNumber { return value.intValue }
            if let value = dict[key] as? String, let parsed = Int(value) { return parsed }
        }
        return nil
    }

    /// headers：{名: 值} 对象；值非字符串的条目丢弃，整体非对象返回 nil。
    static func headers(_ value: Any?) -> [String: String]? {
        guard let dict = value as? [String: Any] else { return nil }
        var result: [String: String] = [:]
        for (key, item) in dict {
            if let string = item as? String {
                result[key] = string
            } else if let number = item as? NSNumber {
                result[key] = number.stringValue
            }
        }
        return result.isEmpty ? nil : result
    }

    /// audioVoices：[{id,name}] 或 ["音色名"]；空数组 = 清除（返回 []）。
    /// 形态不对抛错，不写半成品。
    static func voices(_ value: Any) throws -> [AudioVoice] {
        guard let array = value as? [Any] else {
            throw MediaDecryptError.failed("audioVoices 不是数组，无法应用书源内容")
        }
        var result: [AudioVoice] = []
        for item in array {
            if let name = item as? String, !name.isEmpty {
                result.append(AudioVoice(id: name, name: name))
            } else if let dict = item as? [String: Any],
                      let id = string(dict, ["id", "voiceId", "voiceID", "value", "name", "title"]) {
                let name = string(dict, ["name", "title", "label"]) ?? id
                result.append(AudioVoice(
                    id: id, name: name,
                    desc: string(dict, ["desc", "description", "detail"])))
            } else {
                throw MediaDecryptError.failed("audioVoices 条目缺少 id/name，无法应用书源内容")
            }
        }
        return result
    }

    /// voiceVariants：[{voiceId, audio, subtitles, subtitleText,
    /// subtitleURL, audioDecoder, headers}] 或 {voiceId: {...}} 对象形态。
    static func voiceVariants(_ value: Any) throws -> [AudioVoiceVariant] {
        var items: [[String: Any]] = []
        if let array = value as? [Any] {
            for item in array {
                guard let dict = item as? [String: Any] else {
                    throw MediaDecryptError.failed("voiceVariants 条目不是对象，无法应用书源内容")
                }
                items.append(dict)
            }
        } else if let dict = value as? [String: Any] {
            for (voiceID, item) in dict {
                guard var entry = item as? [String: Any] else {
                    throw MediaDecryptError.failed("voiceVariants 条目不是对象，无法应用书源内容")
                }
                if entry["voiceId"] == nil { entry["voiceId"] = voiceID }
                items.append(entry)
            }
            items.sort {
                (string($0, ["voiceId"]) ?? "") < (string($1, ["voiceId"]) ?? "")
            }
        } else {
            throw MediaDecryptError.failed("voiceVariants 不是数组/对象，无法应用书源内容")
        }
        var result: [AudioVoiceVariant] = []
        for dict in items {
            guard let voiceID = string(dict, ["voiceId", "voiceID", "id", "voice"]) else {
                throw MediaDecryptError.failed("voiceVariants 条目缺少 voiceId，无法应用书源内容")
            }
            var decoder: AudioDecoderDescriptor?
            if let raw = dict["audioDecoder"], !(raw is NSNull) {
                decoder = try AudioDecoderDescriptor.parse(raw)
                if decoder?.headers == nil {
                    let parsedHeaders = headers(dict["headers"] ?? dict["audioHeaders"])
                    decoder?.headers = parsedHeaders
                    decoder?.hadHeaders = parsedHeaders != nil
                }
            }
            var cues: [AudioSubtitleCue]?
            if let raw = dict["subtitles"], !(raw is NSNull) {
                cues = try subtitles(raw)
            }
            result.append(AudioVoiceVariant(
                voiceID: voiceID,
                audioURL: string(dict, ["audio", "audioUrl", "url", "src"]),
                subtitleURL: string(dict, ["subtitleURL", "subtitleUrl", "subtitlesUrl"]),
                subtitles: cues,
                subtitleText: string(dict, ["subtitleText", "subtitle", "lrc"]),
                audioDecoder: decoder))
        }
        return result
    }

    /// subtitles：[{start,end,text}] 数组或 LRC/SRT/WebVTT 文本。
    static func subtitles(_ value: Any) throws -> [AudioSubtitleCue] {
        if let text = value as? String {
            return AudioSubtitleParser.parseText(text)
        }
        guard value is [Any] else {
            throw MediaDecryptError.failed("subtitles 不是数组/文本，无法应用书源内容")
        }
        return AudioSubtitleParser.parseArray(value)
    }

    /// comments / commentContext：对象 = 评论上下文；
    /// 数组 = 内嵌评论（DpComment 形态），解析失败抛错。
    static func commentContext(_ value: Any) throws -> EpisodeCommentContext {
        guard let dict = value as? [String: Any] else {
            throw MediaDecryptError.failed("comments/commentContext 不是对象，无法应用书源内容")
        }
        return EpisodeCommentContext(
            bookUrl: string(dict, ["bookUrl", "bookURL", "url"]),
            chapterIndex: int(dict, ["chapterIndex", "index", "chapter"]),
            chapterID: string(dict, ["chapterId", "chapterID", "sourceChapterID", "id"]))
    }

    static func inlineComments(_ value: Any) throws -> [DpComment] {
        guard value is [Any],
              let data = try? JSONSerialization.data(withJSONObject: value),
              let decoded = try? JSONDecoder().decode([DpComment].self, from: data) else {
            throw MediaDecryptError.failed("comments 数组不是评论形态，无法应用书源内容")
        }
        return DpComment.normalized(decoded)
    }

    /// audioBook：对象 {sourceId, bookUrl, title} 或字符串（当 sourceId）。
    static func audioBookLink(_ value: Any) throws -> AudioBookLink {
        if let text = value as? String, !text.isEmpty {
            return AudioBookLink(sourceID: text)
        }
        guard let dict = value as? [String: Any] else {
            throw MediaDecryptError.failed("audioBook 不是对象/字符串，无法应用书源内容")
        }
        return AudioBookLink(
            sourceID: string(dict, ["sourceId", "sourceID", "source", "id"]),
            bookUrl: string(dict, ["bookUrl", "bookURL", "url"]),
            title: string(dict, ["title", "name"]))
    }

    /// readerButton：对象 {title, action, url} 或字符串（当标题）。
    static func readerButton(_ value: Any) throws -> ReaderButtonConfig {
        if let text = value as? String, !text.isEmpty {
            return ReaderButtonConfig(title: text)
        }
        guard let dict = value as? [String: Any] else {
            throw MediaDecryptError.failed("readerButton 不是对象/字符串，无法应用书源内容")
        }
        return ReaderButtonConfig(
            title: string(dict, ["title", "name", "label", "text"]),
            action: string(dict, ["action", "type"]),
            url: string(dict, ["url", "link"]))
    }
}

// MARK: - 带进度/上限的整文件下载（解密链专用，前台会话）

/// 解密链的下载：模块（≤240KB）与加密媒体整集下载。
/// 不走 MediaBackgroundDownloader：解密要等整集下完才能变换，
/// 且取消/进度要跟播放页解密状态机绑在一起。
final class MediaDecryptDownloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var progressHandler: ((Double?) -> Void)?
    private var maxBytes: Int64 = 0
    private var pendingError: Error?
    private var finishedFile: URL?
    private let lock = NSLock()

    func download(url: URL, headers: [String: String]?,
                  maxBytes: Int64 = 0,
                  progress: @escaping (Double?) -> Void) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        if let headers {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        self.maxBytes = maxBytes
        self.progressHandler = progress
        let session = URLSession(
            configuration: .ephemeral, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.downloadTask(with: request)
        self.task = task
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func resume(with result: Result<URL, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        session?.invalidateAndCancel()
        session = nil
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if maxBytes > 0, totalBytesWritten > maxBytes {
            pendingError = MediaDecryptError.failed(
                "下载内容超过上限（\(maxBytes / 1024)KB），已拒绝")
            downloadTask.cancel()
            return
        }
        if totalBytesExpectedToWrite > 0 {
            progressHandler?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        } else {
            progressHandler?(nil)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(response.statusCode) {
            pendingError = MediaDecryptError.failed(
                "下载失败（HTTP \(response.statusCode)）")
            return
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("panghu-decrypt-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            finishedFile = dest
        } catch {
            pendingError = MediaDecryptError.failed("下载文件保存失败：\(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let pendingError {
            if let finishedFile { try? FileManager.default.removeItem(at: finishedFile) }
            resume(with: .failure(pendingError))
            return
        }
        if let error {
            if let finishedFile { try? FileManager.default.removeItem(at: finishedFile) }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                resume(with: .failure(MediaDecryptError.cancelled))
            } else {
                resume(with: .failure(MediaDecryptError.failed(
                    "下载失败：\(error.localizedDescription)")))
            }
            return
        }
        if let finishedFile {
            resume(with: .success(finishedFile))
        } else {
            resume(with: .failure(MediaDecryptError.failed("下载失败：没有拿到文件")))
        }
    }
}

// MARK: - 解密服务

enum MediaDecrypt {
    /// 模块大小上限 240KB（ScriptRuntime 脚本上限 256KB，留驱动代码余量）。
    static let maxModuleBytes = 240 * 1024
    /// 分块变换块大小 192KB。
    static let transformChunkBytes = 192 * 1024

    static func isHex(_ text: String, length: Int? = nil) -> Bool {
        if let length, text.count != length { return false }
        if text.isEmpty || text.count % 2 != 0 { return false }
        return text.allSatisfy { $0.isHexDigit }
    }

    static func hexData(_ hex: String) -> Data? {
        guard isHex(hex) else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }

    private static var cacheRoot: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent(
            "PanghuReader/MediaDecryptCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 音频解密缓存：源 + 集 + 模块摘要 + 媒体地址哈希隔离，
    /// 同一集换模块/换地址不会串缓存。config 不进哈希（不落盘）。
    static func audioCacheURL(sourceID: String?, episodeID: UUID,
                              descriptor: AudioDecoderDescriptor,
                              mediaURL: String) -> URL {
        let key = [sourceID ?? "", episodeID.uuidString,
                   descriptor.sha256, mediaURL].joined(separator: "|")
        let dir = cacheRoot.appendingPathComponent("audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(sha256Hex(key)).audio")
    }

    static func cachedAudioURL(sourceID: String?, episodeID: UUID,
                               descriptor: AudioDecoderDescriptor,
                               mediaURL: String) -> URL? {
        let url = audioCacheURL(sourceID: sourceID, episodeID: episodeID,
                                descriptor: descriptor, mediaURL: mediaURL)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 视频解密缓存：源 + 集 + 媒体地址哈希隔离。
    /// key 不进哈希/文件名（不落盘）；同地址换 key 时旧缓存需删下载后重下。
    static func videoCacheURL(sourceID: String?, episodeID: UUID,
                              mediaURL: String) -> URL {
        let key = [sourceID ?? "", episodeID.uuidString, mediaURL]
            .joined(separator: "|")
        let dir = cacheRoot.appendingPathComponent("video", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(sha256Hex(key)).mp4")
    }

    static func cachedVideoURL(sourceID: String?, episodeID: UUID,
                               mediaURL: String) -> URL? {
        let url = videoCacheURL(sourceID: sourceID, episodeID: episodeID,
                                mediaURL: mediaURL)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 删一集的解密缓存（删下载/清缓存连带）：音频按集 id 无法反查哈希，
    /// 由调用方传已知缓存 URL；这里提供按文件删与整目录字节统计。
    static func removeCacheFile(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static var cacheBytes: Int64 {
        var total: Int64 = 0
        let enumerator = FileManager.default.enumerator(
            at: cacheRoot, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    /// .audio 缓存文件给 AVPlayer 播：扩展名推不出类型时按文件头嗅探，
    /// 在同目录建带正确扩展名的硬链接（失败回退原文件）。
    static func playableURL(forCacheFile url: URL) -> URL {
        let ext = sniffedAudioExtension(url) ?? "m4a"
        if url.pathExtension.lowercased() == ext { return url }
        let link = url.deletingPathExtension().appendingPathExtension(ext)
        if FileManager.default.fileExists(atPath: link.path) { return link }
        do {
            try FileManager.default.linkItem(at: url, to: link)
            return link
        } catch {
            return url
        }
    }

    static func sniffedAudioExtension(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        let bytes = [UInt8](head)
        guard bytes.count >= 4 else { return nil }
        if bytes.starts(with: [0x49, 0x44, 0x33]) { return "mp3" } // ID3
        if bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 {
            // ADTS AAC 与 MP3 帧头相近：layer bits 为 0 是 AAC。
            return (bytes[1] & 0x06) == 0 ? "aac" : "mp3"
        }
        if bytes.count >= 8, Array(bytes[4..<8]) == [0x66, 0x74, 0x79, 0x70] {
            return "m4a" // ftyp
        }
        if bytes.starts(with: [0x66, 0x4C, 0x61, 0x43]) { return "flac" } // fLaC
        if bytes.starts(with: [0x52, 0x49, 0x46, 0x46]) { return "wav" } // RIFF
        if bytes.starts(with: [0x4F, 0x67, 0x67, 0x53]) { return "ogg" } // OggS
        return nil
    }
}

// MARK: - audioDecoder 链

extension MediaDecrypt {
    /// 整集解密：下载模块 → SHA-256 校验 → 下载加密音频 →
    /// ScriptRuntime 沙箱 192KB 分块变换 → 落缓存，返回缓存文件 URL。
    /// progress 在任意线程回调，调用方自行切主线程。
    static func decryptAudio(
        descriptor: AudioDecoderDescriptor,
        mediaURLString: String,
        sourceID: String?,
        episodeID: UUID,
        progress: @escaping (MediaDecryptProgress) -> Void
    ) async throws -> URL {
        try descriptor.validateForUse()
        let cacheURL = audioCacheURL(
            sourceID: sourceID, episodeID: episodeID,
            descriptor: descriptor, mediaURL: mediaURLString)
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            progress(MediaDecryptProgress(stage: "已解密（缓存）", fraction: 1))
            return cacheURL
        }
        guard let moduleURL = URL(string: descriptor.moduleURL) else {
            throw MediaDecryptError.audioUnavailable("解密模块地址无效")
        }
        guard let mediaURL = URL(string: mediaURLString),
              let scheme = mediaURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw MediaDecryptError.audioUnavailable("缺少加密音频地址")
        }

        // 1) 下载模块（≤240KB，不带 headers：headers 是给媒体 CDN 的）。
        progress(MediaDecryptProgress(stage: "下载解密模块", fraction: nil))
        let moduleDownloader = MediaDecryptDownloader()
        let moduleFile = try await moduleDownloader.download(
            url: moduleURL, headers: nil,
            maxBytes: Int64(maxModuleBytes)) { fraction in
            progress(MediaDecryptProgress(stage: "下载解密模块", fraction: fraction))
        }
        defer { try? FileManager.default.removeItem(at: moduleFile) }
        let moduleData = try Data(contentsOf: moduleFile)
        guard moduleData.count <= maxModuleBytes else {
            throw MediaDecryptError.failed(
                "解密模块超过 240KB 上限，已拒绝执行")
        }
        // 2) SHA-256 校验，不符拒绝执行（模块被换/损坏都不能跑）。
        progress(MediaDecryptProgress(stage: "校验解密模块", fraction: nil))
        guard sha256Hex(moduleData) == descriptor.sha256.lowercased() else {
            throw MediaDecryptError.failed(
                "解密模块校验失败（SHA-256 与书源声明不符），已拒绝执行")
        }
        guard let moduleSource = String(data: moduleData, encoding: .utf8) else {
            throw MediaDecryptError.failed("解密模块不是 UTF-8 脚本，已拒绝执行")
        }
        if Task.isCancelled { throw MediaDecryptError.cancelled }

        // 3) 下载加密音频整集（等长变换不支持 Range 流式，整集下完再变）。
        progress(MediaDecryptProgress(stage: "下载加密音频", fraction: 0))
        let mediaDownloader = MediaDecryptDownloader()
        let encryptedFile = try await mediaDownloader.download(
            url: mediaURL, headers: descriptor.headers) { fraction in
            progress(MediaDecryptProgress(stage: "下载加密音频", fraction: fraction))
        }
        defer { try? FileManager.default.removeItem(at: encryptedFile) }
        if Task.isCancelled { throw MediaDecryptError.cancelled }

        // 4) 分块变换写临时文件，全部成功才搬进缓存（不留半成品）。
        let outputFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("panghu-decrypt-out-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: outputFile) }
        try transformAudioFile(
            input: encryptedFile, output: outputFile,
            moduleSource: moduleSource, descriptor: descriptor,
            progress: progress)
        if Task.isCancelled { throw MediaDecryptError.cancelled }
        try? FileManager.default.removeItem(at: cacheURL)
        try FileManager.default.moveItem(at: outputFile, to: cacheURL)
        progress(MediaDecryptProgress(stage: "解密完成", fraction: 1))
        return cacheURL
    }

    /// 192KB 分块变换。每块一次 ScriptRuntime.evaluate（allowHTTP=false）：
    /// 模块源码 + 驱动代码同脚本求值，块数据/config 走 ctx，
    /// 不拼进脚本字符串（模块 240KB + 块 base64 会超脚本上限）。
    /// 入口约定：
    /// - panghu-audio-transform-v1（abi 可省略）：
    ///   transform(base64, offset, isFinal, config) -> base64
    ///   （或同签名 decoder）
    /// - cay-audio-block-v1：
    ///   cayAudioInit(config) -> "cay-audio-block-v1"，
    ///   cayAudioDecrypt(hex, offset, final) -> 等长 hex
    /// 每块新建沙箱、重新 init：变换必须只依赖 (块, offset, config)，
    /// 跨块状态不保留（与 offset 入参的无状态约定一致）。
    private static func transformAudioFile(
        input: URL, output: URL, moduleSource: String,
        descriptor: AudioDecoderDescriptor,
        progress: @escaping (MediaDecryptProgress) -> Void
    ) throws {
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        let totalSize = (try? input.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let configAny: [String: Any] = (descriptor.config ?? [:])
            .mapValues { $0.anyValue }
        let isCay = descriptor.effectiveABI == AudioDecoderDescriptor.cayABI
        let driver = isCay
            ? """
            ;
            return (function () {
              if (typeof cayAudioInit !== 'function' || typeof cayAudioDecrypt !== 'function') {
                throw new Error('模块未提供 cayAudioInit/cayAudioDecrypt 入口');
              }
              var init = cayAudioInit(ctx.config);
              if (init !== 'cay-audio-block-v1') {
                throw new Error('cayAudioInit 返回值不匹配');
              }
              var r = cayAudioDecrypt(ctx.chunk, ctx.offset, ctx.isFinal);
              if (typeof r !== 'string') {
                throw new Error('cayAudioDecrypt 返回值不是 hex 字符串');
              }
              return r;
            })();
            """
            : """
            ;
            return (function () {
              var f = (typeof transform === 'function') ? transform
                : ((typeof decoder === 'function') ? decoder : null);
              if (!f) { throw new Error('模块未提供 transform/decoder 入口'); }
              var r = f(ctx.chunk, ctx.offset, ctx.isFinal, ctx.config);
              if (typeof r !== 'string') {
                throw new Error('transform 返回值不是 base64 字符串');
              }
              return r;
            })();
            """
        let script = moduleSource + driver
        var offset: Int64 = 0
        var pending = try reader.read(upToCount: transformChunkBytes) ?? Data()
        if pending.isEmpty {
            throw MediaDecryptError.failed("加密音频是空文件，无法解密")
        }
        while !pending.isEmpty {
            if Task.isCancelled { throw MediaDecryptError.cancelled }
            let next = try reader.read(upToCount: transformChunkBytes) ?? Data()
            let isFinal = next.isEmpty
            let chunkText = isCay
                ? pending.map { String(format: "%02x", $0) }.joined()
                : pending.base64EncodedString()
            let ctx: [String: Any] = [
                "chunk": chunkText,
                "offset": NSNumber(value: offset),
                "isFinal": isFinal,
                "config": configAny,
            ]
            let result: Any?
            do {
                result = try ScriptRuntime.evaluate(
                    script: script, ctx: ctx, timeout: 30, allowHTTP: false)
            } catch {
                // 脚本错误文案可能带模块自报信息，不含宿主密钥材料。
                throw MediaDecryptError.failed(
                    "解密模块执行失败：\(error.localizedDescription)")
            }
            guard let text = result as? String else {
                throw MediaDecryptError.failed("解密模块返回值不是字符串")
            }
            let plain: Data
            if isCay {
                guard let decoded = hexData(text), decoded.count == pending.count else {
                    throw MediaDecryptError.failed(
                        "cayAudioDecrypt 返回的不是等长 hex，已拒绝")
                }
                plain = decoded
            } else {
                guard let decoded = Data(base64Encoded: text) else {
                    throw MediaDecryptError.failed(
                        "transform 返回的不是合法 base64，已拒绝")
                }
                plain = decoded
            }
            try writer.write(contentsOf: plain)
            offset += Int64(pending.count)
            if totalSize > 0 {
                progress(MediaDecryptProgress(
                    stage: "解密音频",
                    fraction: Double(offset) / Double(totalSize)))
            } else {
                progress(MediaDecryptProgress(stage: "解密音频", fraction: nil))
            }
            pending = next
        }
        try writer.synchronize()
    }
}

// MARK: - CENC（AES-128-CTR）解密

extension MediaDecrypt {
    /// 整集 CENC 解密：下载加密 MP4 → 解析 moov/trak/.../senc →
    /// 逐样本 AES-128-CTR 解密 protected 区段（等长同偏移、不转码）→
    /// encv/enca 改回 frma 原始格式，sinf/senc/saio/saiz/pssh 改 free →
    /// 落缓存返回。key 只在内存参数里，不落盘/不进日志/不进缓存文件名。
    /// 不支持并明确报错：cbcs/cens 等非 cenc 方案、分片 MP4（moof）、
    /// 常量 IV、多样本描述、IV 非 8/16 字节、缺 senc、图案加密。
    static func decryptVideo(
        descriptor: VideoDecoderDescriptor,
        mediaURLString: String,
        sourceID: String?,
        episodeID: UUID,
        progress: @escaping (MediaDecryptProgress) -> Void
    ) async throws -> URL {
        guard let key = hexData(descriptor.keyHex), key.count == 16 else {
            throw MediaDecryptError.videoUnavailable("缺少 32 位十六进制密钥或格式不对")
        }
        let cacheURL = videoCacheURL(
            sourceID: sourceID, episodeID: episodeID, mediaURL: mediaURLString)
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            progress(MediaDecryptProgress(stage: "已解密（缓存）", fraction: 1))
            return cacheURL
        }
        guard let mediaURL = URL(string: mediaURLString),
              let scheme = mediaURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw MediaDecryptError.videoUnavailable("缺少加密视频地址")
        }
        progress(MediaDecryptProgress(stage: "下载加密视频", fraction: 0))
        let downloader = MediaDecryptDownloader()
        let encryptedFile = try await downloader.download(
            url: mediaURL, headers: descriptor.headers) { fraction in
            progress(MediaDecryptProgress(stage: "下载加密视频", fraction: fraction))
        }
        defer { try? FileManager.default.removeItem(at: encryptedFile) }
        if Task.isCancelled { throw MediaDecryptError.cancelled }
        // 在下载临时文件上原地解密，成功才搬进缓存。
        let decryptor = try CENCMP4Decryptor(fileURL: encryptedFile, key: key)
        try decryptor.decrypt(progress: progress)
        if Task.isCancelled { throw MediaDecryptError.cancelled }
        try? FileManager.default.removeItem(at: cacheURL)
        try FileManager.default.moveItem(at: encryptedFile, to: cacheURL)
        progress(MediaDecryptProgress(stage: "解密完成", fraction: 1))
        return cacheURL
    }
}

/// AES-128-CTR 密钥流（CENC 口径）：计数器块 = IV（8 字节时后补
/// 8 字节大端计数器，16 字节时整块大端递增）；ECB 加密计数器得密钥流。
/// clear 区段不消费密钥流，protected 区段按序拼接消费。
private struct CENCKeyStream {
    private let key: Data
    private var counter: [UInt8]
    private var block: [UInt8] = []
    private var position = 0

    init(key: Data, iv: Data) {
        self.key = key
        if iv.count == 8 {
            counter = [UInt8](iv) + [UInt8](repeating: 0, count: 8)
        } else {
            counter = [UInt8](iv)
        }
    }

    mutating func xor(_ data: Data) -> Data {
        var result = [UInt8](data)
        for index in result.indices {
            if position >= block.count {
                block = Self.encryptBlock(key: key, counter: counter)
                Self.increment(&counter)
                position = 0
            }
            result[index] ^= block[position]
            position += 1
        }
        return Data(result)
    }

    private static func increment(_ counter: inout [UInt8]) {
        var index = counter.count - 1
        while index >= 0 {
            counter[index] &+= 1
            if counter[index] != 0 { break }
            index -= 1
        }
    }

    private static func encryptBlock(key: Data, counter: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 16)
        let outputCount = output.count
        var moved = 0
        let status = key.withUnsafeBytes { keyBytes in
            counter.withUnsafeBytes { counterBytes in
                output.withUnsafeMutableBytes { outputBytes in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBytes.baseAddress, key.count,
                        nil,
                        counterBytes.baseAddress, counter.count,
                        outputBytes.baseAddress, outputCount,
                        &moved)
                }
            }
        }
        // 密钥/块长已在调用前校验，CCCrypt 失败只可能是系统异常；
        // 返回零块会产出坏文件，所以这里直接终止并让上层无从误判——
        // 实际不可达（key 恒 16 字节、块恒 16 字节）。
        precondition(status == kCCSuccess && moved == 16, "AES-ECB 密钥流生成失败")
        return output
    }
}

/// 非分片 MP4 的 CENC 解密器：box 解析 + 样本定位 + 原地解密/改写。
/// 全程 FileHandle 随机读写，不把整集视频读进内存。
private final class CENCMP4Decryptor {
    private struct Box {
        var type: String
        var start: Int64
        var size: Int64
        var headerSize: Int64
        var contentStart: Int64 { start + headerSize }
        var end: Int64 { start + size }
        var contentSize: Int64 { size - headerSize }
    }

    private struct SencEntry {
        var iv: Data
        /// nil = 整样本 protected；非 nil = (clear, protected) 区段序列。
        var subsamples: [(clear: UInt32, protected: UInt32)]?
    }

    private struct Track {
        var entryBox: Box?
        var entryType: String = ""
        var frmaType: String?
        var isProtected = false
        var ivSize = 0
        var sampleSizes: [UInt32] = []
        var chunkOffsets: [Int64] = []
        var sampleToChunk: [(firstChunk: UInt32, samplesPerChunk: UInt32)] = []
        var senc: [SencEntry] = []
        var hasSenc = false
    }

    private let handle: FileHandle
    private let fileSize: Int64
    private let key: Data
    /// 要改成 free 的 box（sinf/senc/saio/saiz/pssh）。
    private var freeBoxes: [Box] = []
    private var tracks: [Track] = []

    init(fileURL: URL, key: Data) throws {
        self.key = key
        handle = try FileHandle(forUpdating: fileURL)
        fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            .map(Int64.init) ?? 0
        guard fileSize > 0 else {
            throw MediaDecryptError.failed("加密视频是空文件，无法解密")
        }
        try parse()
    }

    deinit { try? handle.close() }

    // MARK: 解析

    private func parse() throws {
        let top = try children(from: 0, to: fileSize)
        if top.contains(where: { $0.type == "moof" }) {
            throw MediaDecryptError.failed(
                "分片 MP4（moof）暂不支持 CENC 解密，当前不可用")
        }
        freeBoxes.append(contentsOf: top.filter { $0.type == "pssh" })
        guard let moov = top.first(where: { $0.type == "moov" }) else {
            throw MediaDecryptError.failed("不是 MP4 文件（缺 moov），无法 CENC 解密")
        }
        let moovChildren = try children(from: moov.contentStart, to: moov.end)
        freeBoxes.append(contentsOf: moovChildren.filter { $0.type == "pssh" })
        for trak in moovChildren where trak.type == "trak" {
            tracks.append(try parseTrack(trak))
        }
        let protected = tracks.filter { $0.isProtected }
        guard !protected.isEmpty else {
            throw MediaDecryptError.failed(
                "文件里没有 CENC 加密轨道（缺 sinf/schm），无法按 videoDecoder 解密")
        }
        for track in protected where !track.hasSenc {
            throw MediaDecryptError.failed(
                "加密轨道缺 senc（样本 IV 表），暂不支持解密，当前不可用")
        }
    }

    private func parseTrack(_ trak: Box) throws -> Track {
        var track = Track()
        var sencBox: Box?
        let trakChildren = try children(from: trak.contentStart, to: trak.end)
        var stbl: Box?
        for child in trakChildren {
            switch child.type {
            case "mdia":
                for mdiaChild in try children(from: child.contentStart, to: child.end)
                where mdiaChild.type == "minf" {
                    for minfChild in try children(
                        from: mdiaChild.contentStart, to: mdiaChild.end)
                    where minfChild.type == "stbl" {
                        stbl = minfChild
                    }
                }
            case "senc", "saio", "saiz":
                if let found = collectEncryptionBox(child, into: &track) {
                    sencBox = found
                }
            default:
                break
            }
        }
        guard let stbl else {
            throw MediaDecryptError.failed("MP4 轨道缺 stbl，无法解析样本表")
        }
        for child in try children(from: stbl.contentStart, to: stbl.end) {
            switch child.type {
            case "stsd":
                try parseStsd(child, into: &track)
            case "stsz":
                track.sampleSizes = try parseStsz(child)
            case "stco":
                track.chunkOffsets = try parseChunkOffsets(child, wide: false)
            case "co64":
                track.chunkOffsets = try parseChunkOffsets(child, wide: true)
            case "stsc":
                track.sampleToChunk = try parseStsc(child)
            case "senc", "saio", "saiz":
                if let found = collectEncryptionBox(child, into: &track) {
                    sencBox = found
                }
            default:
                break
            }
        }
        if track.isProtected {
            if let sencBox {
                track.senc = try parseSenc(sencBox, ivSize: track.ivSize)
            }
            guard !track.sampleSizes.isEmpty, !track.chunkOffsets.isEmpty,
                  !track.sampleToChunk.isEmpty else {
                throw MediaDecryptError.failed(
                    "加密轨道缺 stsz/stco/stsc 样本表，无法定位样本")
            }
            if track.hasSenc, track.senc.count != track.sampleSizes.count {
                throw MediaDecryptError.failed(
                    "senc 样本数与 stsz 不符，文件可能损坏，无法解密")
            }
        }
        return track
    }

    /// 收集 senc/saio/saiz：都登记改 free；senc 返回 box 本体，
    /// 等 stsd/tenc 给出 IV 长度后在 parseTrack 末尾统一解析。
    private func collectEncryptionBox(_ box: Box, into track: inout Track) -> Box? {
        freeBoxes.append(box)
        if box.type == "senc" {
            track.hasSenc = true
            return box
        }
        return nil
    }

    private func parseStsd(_ stsd: Box, into track: inout Track) throws {
        let head = try read(at: stsd.contentStart, count: 8)
        guard head.count == 8 else {
            throw MediaDecryptError.failed("stsd 损坏，无法解析样本描述")
        }
        let entryCount = Self.u32(head, at: 4)
        guard entryCount == 1 else {
            throw MediaDecryptError.failed(
                "多样本描述（stsd 有 \(entryCount) 条）暂不支持 CENC 解密，当前不可用")
        }
        let entries = try children(from: stsd.contentStart + 8, to: stsd.end)
        guard let entry = entries.first else {
            throw MediaDecryptError.failed("stsd 没有样本描述条目，无法解密")
        }
        track.entryBox = entry
        track.entryType = entry.type
        guard let sinf = try findSinf(in: entry) else {
            // 无 sinf：明文轨道（或加密信息不在样本描述里），不解密。
            return
        }
        freeBoxes.append(sinf)
        var scheme: String?
        var tenc: Box?
        for child in try children(from: sinf.contentStart, to: sinf.end) {
            switch child.type {
            case "frma":
                let data = try read(at: child.contentStart, count: 4)
                if data.count == 4 {
                    track.frmaType = String(bytes: Array(data), encoding: .ascii)
                }
            case "schm":
                let data = try read(at: child.contentStart, count: 12)
                guard data.count >= 8 else {
                    throw MediaDecryptError.failed("schm 损坏，无法确认加密方案")
                }
                scheme = String(bytes: Array(data[4..<8]), encoding: .ascii)
            case "schi":
                for schiChild in try children(from: child.contentStart, to: child.end)
                where schiChild.type == "tenc" {
                    tenc = schiChild
                }
            default:
                break
            }
        }
        guard let scheme else {
            throw MediaDecryptError.failed("sinf 缺 schm，无法确认加密方案")
        }
        guard scheme == "cenc" else {
            throw MediaDecryptError.failed(
                "\(scheme) 加密方案暂不支持（只支持 cenc AES-CTR），当前不可用")
        }
        guard let tenc else {
            throw MediaDecryptError.failed("sinf 缺 tenc，无法确认 IV 长度")
        }
        let data = try read(at: tenc.contentStart, count: 24)
        guard data.count >= 24 else {
            throw MediaDecryptError.failed("tenc 损坏，无法确认 IV 长度")
        }
        let version = data[0]
        let cryptSkip = data[5]
        if version > 0, cryptSkip != 0 {
            throw MediaDecryptError.failed(
                "图案加密（crypt/skip byte block）暂不支持，当前不可用")
        }
        let isProtected = data[6]
        let ivSize = Int(data[7])
        guard isProtected == 1 else {
            track.isProtected = false
            return
        }
        guard ivSize != 0 else {
            throw MediaDecryptError.failed(
                "常量 IV（per-sample IV 长度为 0）暂不支持，当前不可用")
        }
        guard ivSize == 8 || ivSize == 16 else {
            throw MediaDecryptError.failed(
                "IV 长度 \(ivSize) 字节暂不支持（只支持 8/16），当前不可用")
        }
        track.isProtected = true
        track.ivSize = ivSize
        if track.entryType == "encv" || track.entryType == "enca" {
            guard let frma = track.frmaType, frma.count == 4 else {
                throw MediaDecryptError.failed(
                    "sinf 缺 frma 原始格式，解密后无法还原样本类型")
            }
        }
    }

    /// 在样本描述条目里找 sinf：先按视觉/音频条目头长度定位子 box，
    /// 定位不到再在条目内扫描 sinf 签名（校验 box 尺寸落在条目内）。
    private func findSinf(in entry: Box) throws -> Box? {
        let headerLengths: [Int64]
        switch entry.type {
        case "encv", "avc1", "hev1", "hvc1", "mp4v", "vp09", "av01":
            headerLengths = [86]
        case "enca", "mp4a", "ac-3", "ec-3":
            let versionData = try read(at: entry.contentStart + 8, count: 2)
            let version = versionData.count == 2
                ? Int(Self.u16(versionData, at: 0)) : 0
            // 音频条目：基础 28 字节内容头（不含 size/type 的 8 字节），
            // v1 多 16、v2 多 36；加 8 字节 box 头即子 box 起点。
            let contentHeader: Int64 = version == 1 ? 44 : (version == 2 ? 64 : 28)
            headerLengths = [8 + contentHeader, 36, 52, 72]
        default:
            headerLengths = [86, 36, 52, 72]
        }
        for header in headerLengths {
            let start = entry.start + header
            guard start < entry.end else { continue }
            if let boxes = try? children(from: start, to: entry.end),
               let sinf = boxes.first(where: { $0.type == "sinf" }) {
                return sinf
            }
        }
        // 扫描兜底：条目通常不大，整读后找 'sinf' 且尺寸合法。
        guard entry.size <= 1024 * 1024 else { return nil }
        let data = try read(at: entry.start, count: Int(entry.size))
        let signature: [UInt8] = [0x73, 0x69, 0x6E, 0x66] // sinf
        var index = 4
        while index + 4 <= data.count {
            if Array(data[index..<(index + 4)]) == signature {
                let size = Int64(Self.u32(data, at: index - 4))
                if size >= 8, Int64(index - 4) + size <= entry.size {
                    return Box(type: "sinf", start: entry.start + Int64(index - 4),
                               size: size, headerSize: 8)
                }
            }
            index += 1
        }
        return nil
    }

    private func parseStsz(_ box: Box) throws -> [UInt32] {
        let head = try read(at: box.contentStart, count: 12)
        guard head.count == 12 else {
            throw MediaDecryptError.failed("stsz 损坏，无法解析样本大小")
        }
        let sampleSize = Self.u32(head, at: 4)
        let sampleCount = Int(Self.u32(head, at: 8))
        guard sampleCount >= 0, sampleCount <= 20_000_000 else {
            throw MediaDecryptError.failed("stsz 样本数异常，无法解密")
        }
        if sampleSize != 0 {
            return [UInt32](repeating: sampleSize, count: sampleCount)
        }
        let table = try read(at: box.contentStart + 12, count: sampleCount * 4)
        guard table.count == sampleCount * 4 else {
            throw MediaDecryptError.failed("stsz 表截断，无法解析样本大小")
        }
        return (0..<sampleCount).map { Self.u32(table, at: $0 * 4) }
    }

    private func parseChunkOffsets(_ box: Box, wide: Bool) throws -> [Int64] {
        let head = try read(at: box.contentStart, count: 8)
        guard head.count == 8 else {
            throw MediaDecryptError.failed("stco/co64 损坏，无法解析 chunk 偏移")
        }
        let count = Int(Self.u32(head, at: 4))
        let width = wide ? 8 : 4
        guard count >= 0, count <= 20_000_000 else {
            throw MediaDecryptError.failed("chunk 数异常，无法解密")
        }
        let table = try read(at: box.contentStart + 8, count: count * width)
        guard table.count == count * width else {
            throw MediaDecryptError.failed("stco/co64 表截断，无法解析 chunk 偏移")
        }
        return (0..<count).map { index in
            wide ? Int64(bitPattern: Self.u64(table, at: index * 8))
                : Int64(Self.u32(table, at: index * 4))
        }
    }

    private func parseStsc(_ box: Box) throws -> [(firstChunk: UInt32, samplesPerChunk: UInt32)] {
        let head = try read(at: box.contentStart, count: 8)
        guard head.count == 8 else {
            throw MediaDecryptError.failed("stsc 损坏，无法解析样本分布")
        }
        let count = Int(Self.u32(head, at: 4))
        guard count >= 0, count <= 1_000_000 else {
            throw MediaDecryptError.failed("stsc 条目数异常，无法解密")
        }
        let table = try read(at: box.contentStart + 8, count: count * 12)
        guard table.count == count * 12 else {
            throw MediaDecryptError.failed("stsc 表截断，无法解析样本分布")
        }
        return (0..<count).map { index in
            (firstChunk: Self.u32(table, at: index * 12),
             samplesPerChunk: Self.u32(table, at: index * 12 + 4))
        }
    }

    private func parseSenc(_ box: Box, ivSize: Int) throws -> [SencEntry] {
        let head = try read(at: box.contentStart, count: 8)
        guard head.count == 8 else {
            throw MediaDecryptError.failed("senc 损坏，无法解析样本 IV")
        }
        let flags = (UInt32(head[1]) << 16) | (UInt32(head[2]) << 8) | UInt32(head[3])
        let hasSubsamples = flags & 0x000002 != 0
        let sampleCount = Int(Self.u32(head, at: 4))
        guard sampleCount >= 0, sampleCount <= 20_000_000 else {
            throw MediaDecryptError.failed("senc 样本数异常，无法解密")
        }
        // senc 载荷整读（每样本 IV + 子样本表），上限 256MB 防爆内存。
        guard box.contentSize <= 256 * 1024 * 1024 else {
            throw MediaDecryptError.failed("senc 过大，无法解密")
        }
        let payload = try read(at: box.contentStart, count: Int(box.contentSize))
        guard payload.count == Int(box.contentSize) else {
            throw MediaDecryptError.failed("senc 截断，无法解析样本 IV")
        }
        var cursor = 8
        var entries: [SencEntry] = []
        entries.reserveCapacity(sampleCount)
        for _ in 0..<sampleCount {
            guard cursor + ivSize <= payload.count else {
                throw MediaDecryptError.failed("senc IV 表截断，无法解密")
            }
            let iv = payload.subdata(in: cursor..<(cursor + ivSize))
            cursor += ivSize
            var subsamples: [(clear: UInt32, protected: UInt32)]?
            if hasSubsamples {
                guard cursor + 2 <= payload.count else {
                    throw MediaDecryptError.failed("senc 子样本表截断，无法解密")
                }
                let count = Int(Self.u16(payload, at: cursor))
                cursor += 2
                var list: [(clear: UInt32, protected: UInt32)] = []
                for _ in 0..<count {
                    guard cursor + 6 <= payload.count else {
                        throw MediaDecryptError.failed("senc 子样本表截断，无法解密")
                    }
                    let clear = UInt32(Self.u16(payload, at: cursor))
                    let protected = Self.u32(payload, at: cursor + 2)
                    cursor += 6
                    list.append((clear: clear, protected: protected))
                }
                subsamples = list
            }
            entries.append(SencEntry(iv: iv, subsamples: subsamples))
        }
        return entries
    }

    // MARK: 解密执行

    func decrypt(progress: @escaping (MediaDecryptProgress) -> Void) throws {
        let protectedTracks = tracks.filter { $0.isProtected }
        let totalSamples = protectedTracks.reduce(0) { $0 + $1.sampleSizes.count }
        var doneSamples = 0
        progress(MediaDecryptProgress(stage: "解密视频", fraction: 0))
        for track in protectedTracks {
            let offsets = try sampleOffsets(track)
            for index in track.sampleSizes.indices {
                if Task.isCancelled { throw MediaDecryptError.cancelled }
                let size = Int64(track.sampleSizes[index])
                let start = offsets[index]
                guard start >= 0, start + size <= fileSize else {
                    throw MediaDecryptError.failed(
                        "样本偏移超出文件范围，文件可能损坏，无法解密")
                }
                let entry = track.senc[index]
                var stream = CENCKeyStream(key: key, iv: entry.iv)
                if let subsamples = entry.subsamples {
                    var cursor = start
                    var consumed: Int64 = 0
                    for subsample in subsamples {
                        cursor += Int64(subsample.clear)
                        consumed += Int64(subsample.clear)
                        let protected = Int64(subsample.protected)
                        guard consumed + protected <= size else {
                            throw MediaDecryptError.failed(
                                "senc 子样本长度超过样本大小，无法解密")
                        }
                        try decryptRange(
                            at: cursor, length: protected, stream: &stream)
                        cursor += protected
                        consumed += protected
                    }
                    // 子样本总长小于样本时尾部按明文保留（不消费密钥流）。
                } else {
                    try decryptRange(at: start, length: size, stream: &stream)
                }
                doneSamples += 1
                if totalSamples > 0, doneSamples % 16 == 0 || doneSamples == totalSamples {
                    progress(MediaDecryptProgress(
                        stage: "解密视频",
                        fraction: Double(doneSamples) / Double(totalSamples)))
                }
            }
        }
        // 改写 box 类型（等长）：加密标记全部抹掉，样本类型还原 frma。
        for box in freeBoxes {
            try writeType("free", at: box.start + 4)
        }
        for track in protectedTracks {
            if let entry = track.entryBox,
               track.entryType == "encv" || track.entryType == "enca",
               let frma = track.frmaType {
                try writeType(frma, at: entry.start + 4)
            }
        }
        try handle.synchronize()
    }

    /// stsc + stco/co64 + stsz 推每个样本的文件偏移。
    private func sampleOffsets(_ track: Track) throws -> [Int64] {
        var offsets: [Int64] = []
        offsets.reserveCapacity(track.sampleSizes.count)
        var sampleIndex = 0
        for chunkIndex in track.chunkOffsets.indices {
            let chunkNumber = UInt32(chunkIndex + 1)
            var samplesPerChunk: UInt32 = 0
            for entry in track.sampleToChunk where entry.firstChunk <= chunkNumber {
                samplesPerChunk = entry.samplesPerChunk
            }
            guard samplesPerChunk > 0 else {
                throw MediaDecryptError.failed(
                    "stsc 没有覆盖第 \(chunkNumber) 个 chunk，无法定位样本")
            }
            var cursor = track.chunkOffsets[chunkIndex]
            for _ in 0..<samplesPerChunk {
                guard sampleIndex < track.sampleSizes.count else {
                    throw MediaDecryptError.failed(
                        "stsc/stco 推出的样本数超过 stsz，无法解密")
                }
                offsets.append(cursor)
                cursor += Int64(track.sampleSizes[sampleIndex])
                sampleIndex += 1
            }
        }
        guard sampleIndex == track.sampleSizes.count else {
            throw MediaDecryptError.failed(
                "stsc/stco 推出的样本数与 stsz 不符，无法解密")
        }
        return offsets
    }

    private func decryptRange(at start: Int64, length: Int64,
                              stream: inout CENCKeyStream) throws {
        var remaining = length
        var cursor = start
        while remaining > 0 {
            let chunk = Int(min(Int64(256 * 1024), remaining))
            let data = try read(at: cursor, count: chunk)
            guard data.count == chunk else {
                throw MediaDecryptError.failed("读取加密样本失败，文件可能截断")
            }
            let plain = stream.xor(data)
            try handle.seek(toOffset: UInt64(cursor))
            try handle.write(contentsOf: plain)
            cursor += Int64(chunk)
            remaining -= Int64(chunk)
        }
    }

    private func writeType(_ type: String, at offset: Int64) throws {
        let bytes = Array(type.utf8.prefix(4))
        guard bytes.count == 4 else { return }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: Data(bytes))
    }

    // MARK: box 基础读写

    private func children(from start: Int64, to end: Int64) throws -> [Box] {
        var boxes: [Box] = []
        var cursor = start
        while cursor + 8 <= end {
            let head = try read(at: cursor, count: 8)
            guard head.count == 8 else { break }
            var size = Int64(Self.u32(head, at: 0))
            let type = String(bytes: Array(head[4..<8]), encoding: .ascii) ?? ""
            var headerSize: Int64 = 8
            if size == 1 {
                let large = try read(at: cursor + 8, count: 8)
                guard large.count == 8 else {
                    throw MediaDecryptError.failed("MP4 box 头截断，无法解析")
                }
                size = Int64(bitPattern: Self.u64(large, at: 0))
                headerSize = 16
            } else if size == 0 {
                size = end - cursor
            }
            guard size >= headerSize, cursor + size <= end else {
                throw MediaDecryptError.failed(
                    "MP4 box（\(type)）尺寸异常，无法解析")
            }
            boxes.append(Box(type: type, start: cursor, size: size,
                             headerSize: headerSize))
            cursor += size
        }
        return boxes
    }

    private func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: count) ?? Data()
    }

    private static func u16(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func u32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }

    private static func u64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(u32(data, at: offset)) << 32) | UInt64(u32(data, at: offset + 4))
    }
}
