import CryptoKit
import Foundation

/// 微软 Edge 在线语音（Read Aloud 协议）：无账号、无密钥，
/// Sec-MS-GEC token 由客户端时钟 + 公开常量算出（公开协议做法）。
/// 每段一个 WebSocket 连接，取回整段 MP3；失败由调用方回落系统语音。
enum EdgeTTSError: Error, LocalizedError {
    case timeout
    case connectionFailed
    case emptyAudio
    case cancelled

    var errorDescription: String? {
        switch self {
        case .timeout: return "在线语音请求超时"
        case .connectionFailed: return "在线语音连接失败"
        case .emptyAudio: return "在线语音未返回音频"
        case .cancelled: return "在线语音请求已取消"
        }
    }
}

struct EdgeVoice: Identifiable, Hashable {
    let name: String        // zh-CN-XiaoxiaoNeural
    let displayName: String // 晓晓
    let detail: String      // 女 · 温柔自然
    var id: String { name }
}

final class EdgeTTSClient {
    // 端点不硬编码完整 URL：主机、路径、token 分段存放，运行时拼接，
    // 完整带 token 的 URL 和 token 本身不以明文躺在二进制里。
    // token 是微软朗读服务的公开通用值，不是个人密钥。
    private static let endpointHost = "speech.platform.bing.com"
    private static let endpointPath = "/consumer/speech/synthesize/readaloud/edge/v1"
    private static let tokenParts = ["6A5AA1D4", "EAFF4E9F", "B9BDEC76", "CAFC5CD"]
    private static var trustedClientToken: String { tokenParts.joined() }
    static let endpoint: URL = {
        URL(string: "wss://\(endpointHost)\(endpointPath)?TrustedClientToken=\(trustedClientToken)")!
    }()
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0"
    static let gecVersion = "1-132.0.0.0"
    static let fetchTimeoutSeconds: UInt64 = 20

    static let chineseVoices: [EdgeVoice] = [
        EdgeVoice(name: "zh-CN-XiaoxiaoNeural", displayName: "晓晓", detail: "女 · 温柔自然"),
        EdgeVoice(name: "zh-CN-YunyangNeural", displayName: "云扬", detail: "男 · 沉稳"),
        EdgeVoice(name: "zh-CN-XiaohanNeural", displayName: "晓涵", detail: "女 · 清晰"),
        EdgeVoice(name: "zh-CN-YunjianNeural", displayName: "云健", detail: "男 · 洪亮"),
        EdgeVoice(name: "zh-CN-YunxiNeural", displayName: "云希", detail: "男 · 年轻"),
        EdgeVoice(name: "zh-CN-XiaomengNeural", displayName: "晓梦", detail: "女 · 甜美"),
        EdgeVoice(name: "zh-CN-XiaoyouNeural", displayName: "晓悠", detail: "女 · 童声"),
        EdgeVoice(name: "zh-CN-YunyeNeural", displayName: "云野", detail: "男 · 浑厚"),
    ]

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Sec-MS-GEC token（公开算法：时钟 ticks + 常量做 SHA-256）

    static func secMsGecToken(date: Date = Date()) -> String {
        let seconds = date.timeIntervalSince1970
        let whole = Int64(seconds)
        let fraction = Int64((seconds - Double(whole)) * 10_000_000)
        let ticks = whole * 10_000_000 + fraction + 621355968000000000
        let input = "\(ticks)\(Self.trustedClientToken)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - SSML

    /// 对话区分：含中文引号的段按引号切成多段，引用内用对话音色，其余用主音色。
    static func ssml(for text: String, voice: String, dialogueVoice: String?, dialogueDistinction: Bool, rate: Double) -> String {
        let percent = min(100, max(-50, Int((rate - 0.5) * 200)))
        let rateText = percent >= 0 ? "+\(percent)%" : "\(percent)%"
        let body: String
        if dialogueDistinction, let dialogueVoice, dialogueVoice != voice, text.contains("“") {
            body = dialogueRuns(in: text).map { run in
                let name = run.isDialogue ? dialogueVoice : voice
                return "<voice name=\"\(name)\"><prosody rate=\"\(rateText)\">\(escape(run.text))</prosody></voice>"
            }.joined()
        } else {
            body = "<voice name=\"\(voice)\"><prosody rate=\"\(rateText)\">\(escape(text))</prosody></voice>"
        }
        return "<speak version=\"1.0\" xmlns=\"http://www.w3.org/2001/10/synthesis\" xml:lang=\"zh-CN\">\(body)</speak>"
    }

    private struct DialogueRun { let text: String; let isDialogue: Bool }

    /// 按 “…” 切分；不成对的引号按普通文本处理。
    private static func dialogueRuns(in text: String) -> [DialogueRun] {
        var runs: [DialogueRun] = []
        var current = ""
        var inQuote = false
        for ch in text {
            if ch == "“" {
                if !current.isEmpty { runs.append(DialogueRun(text: current, isDialogue: inQuote)); current = "" }
                inQuote = true
                current.append(ch)
            } else if ch == "”" {
                current.append(ch)
                runs.append(DialogueRun(text: current, isDialogue: true))
                current = ""
                inQuote = false
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { runs.append(DialogueRun(text: current, isDialogue: inQuote)) }
        return runs.filter { !$0.text.isEmpty }
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - 拉取一段音频

    func fetchAudio(ssml: String) async throws -> Data {
        try await withTimeout(seconds: Self.fetchTimeoutSeconds) {
            try await self.fetchAudioInner(ssml: ssml)
        }
    }

    private func fetchAudioInner(ssml: String) async throws -> Data {
        var request = URLRequest(url: Self.endpoint)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.secMsGecToken(), forHTTPHeaderField: "Sec-MS-GEC")
        request.setValue(Self.gecVersion, forHTTPHeaderField: "Sec-MS-GEC-Version")
        request.setValue("chrome-extension://jdicclbpgajgdhjlfckjglepdmhgghfh", forHTTPHeaderField: "Origin")
        let task = session.webSocketTask(with: request)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let requestId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let timestamp = Self.xTimestamp()
        let config = "X-Timestamp: \(timestamp)\r\nContent-Type: application/json; charset=utf-8\r\nPath: speech.config\r\n\r\n{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"true\"},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}"
        do {
            try await task.send(.string(config))
            try await task.send(.string("X-RequestId: \(requestId)\r\nContent-Type: application/ssml+xml\r\nX-Timestamp: \(timestamp)\r\nPath: ssml\r\n\r\n\(ssml)"))
        } catch {
            throw EdgeTTSError.connectionFailed
        }
        var audio = Data()
        while true {
            try Task.checkCancellation()
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                if Task.isCancelled { throw EdgeTTSError.cancelled }
                throw EdgeTTSError.connectionFailed
            }
            switch message {
            case .string(let text):
                if text.contains("Path: turn.end") {
                    guard !audio.isEmpty else { throw EdgeTTSError.emptyAudio }
                    return audio
                }
            case .data(let data):
                if let chunk = Self.audioChunk(from: data) { audio.append(chunk) }
            @unknown default:
                break
            }
        }
    }

    /// 二进制消息：前 2 字节大端头部长度，接着头部文本，剩下的是音频。
    private static func audioChunk(from data: Data) -> Data? {
        guard data.count >= 2 else { return nil }
        let headerLength = Int(data[0]) << 8 | Int(data[1])
        let payloadStart = 2 + headerLength
        guard payloadStart <= data.count else { return nil }
        let header = String(data: data.subdata(in: 2..<payloadStart), encoding: .utf8) ?? ""
        guard header.contains("Path: audio") else { return nil }
        return data.subdata(in: payloadStart..<data.count)
    }

    private static func xTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM dd yyyy HH:mm:ss 'GMT+0000 (Coordinated Universal Time)'"
        return formatter.string(from: Date())
    }

    private func withTimeout<T>(seconds: UInt64, operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                throw EdgeTTSError.timeout
            }
            guard let result = try await group.next() else { throw EdgeTTSError.timeout }
            group.cancelAll()
            return result
        }
    }
}
