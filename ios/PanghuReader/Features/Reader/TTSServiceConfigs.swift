import Foundation

/// 三路 TTS（HttpTTS / CustomTTS / MiMoTTS）的配置与存储。
///
/// 模板 Cay 里这三路的协议定义在包内文档中没有写明（MCP.md 只提到
/// listen.* 开关；二进制符号只给了 MiMo 的端点与模型名），所以按
/// 通用约定实现，不照抄模板的配置格式：
/// - HttpTTS：URL 模板 + 方法，地址里 `{{text}}` 换成待读文本，返回原始音频；
/// - CustomTTS：URL + 方法 + 附加请求头 + 请求体模板 + 响应解析，比 HttpTTS 更自由；
/// - MiMoTTS：小米 MiMo 的 OpenAI 兼容 chat completions 音频接口（公开接口），
///   模型 mimo-v2.5-tts，返回 choices[0].message.audio.data（base64 音频）。
/// 地址、Key、token 全部由用户在设置里输入，不写进代码、不进仓库。
/// 用户输入的配置存在 UserDefaults（与现有 tts.* 设置同一口径）。

// MARK: - 附加请求头

struct TTSHTTPHeader: Codable, Equatable, Identifiable {
    var name: String
    var value: String
    var id: String { name }
}

// MARK: - HttpTTS

struct HttpTTSConfig: Codable, Equatable {
    /// 地址模板，占位符：`{{text}}` 待读文本（URL 编码后填入）、`{{voice}}` 音色。
    var urlTemplate: String = ""
    var method: String = "GET" // GET / POST
    /// 音色名，供 `{{voice}}` 替换；留空时替换为空字符串。
    var voice: String = ""
    /// 对话音色（对话区分开启且段落含引号时用）；留空时用主音色。
    var dialogueVoice: String = ""

    static let placeholderHint = "{{text}} 待读文本，{{voice}} 音色"

    var isConfigured: Bool {
        !urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && URL(string: expandedURL(for: "测试", voice: voice)) != nil
    }

    func expandedURL(for text: String, voice: String) -> String {
        var url = urlTemplate
            .replacingOccurrences(of: "{{text}}", with: text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
            .replacingOccurrences(of: "{{voice}}", with: voice.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
        // 没写占位符时按 GET 习惯把文本拼到后面，避免用户配了裸地址却拿不到文本。
        if !urlTemplate.contains("{{text}}"), method == "GET" {
            let sep = url.contains("?") ? "&" : "?"
            url += "\(sep)text=\(text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
        }
        return url
    }
}

// MARK: - CustomTTS

enum CustomTTSResponseMode: String, Codable, CaseIterable {
    case rawAudio = "raw"        // 响应体就是音频字节
    case jsonBase64 = "json"     // JSON 里某个字段是 base64 音频
    var displayName: String {
        switch self {
        case .rawAudio: return "原始音频"
        case .jsonBase64: return "JSON 里的 Base64 音频"
        }
    }
}

struct CustomTTSConfig: Codable, Equatable {
    var url: String = ""
    var method: String = "POST" // GET / POST
    var headers: [TTSHTTPHeader] = []
    /// 请求体模板，占位符：`{{text}}` 待读文本、`{{voice}}` 音色、`{{rate}}` 语速（0.30–0.80）。
    /// GET 时忽略；POST 且留空时默认发 `{"text": "..."}`。
    var bodyTemplate: String = ""
    var responseMode: CustomTTSResponseMode = .rawAudio
    /// JSON 模式时音频字段的路径，点号分隔，如 `data` 或 `audio.data`。
    var jsonAudioKey: String = "data"

    static let placeholderHint = "{{text}} 待读文本，{{voice}} 音色，{{rate}} 语速"
    static let defaultBodyTemplate = "{\"text\": \"{{text}}\", \"voice\": \"{{voice}}\", \"rate\": {{rate}}}"

    var voice: String = ""
    /// 对话音色（对话区分开启且段落含引号时用）；留空时用主音色。
    var dialogueVoice: String = ""

    var isConfigured: Bool {
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && URL(string: url) != nil
    }

    func expandedBody(for text: String, voice: String, rate: Double) -> String {
        let template = bodyTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultBodyTemplate : bodyTemplate
        return template
            .replacingOccurrences(of: "{{text}}", with: Self.jsonEscape(text))
            .replacingOccurrences(of: "{{voice}}", with: Self.jsonEscape(voice))
            .replacingOccurrences(of: "{{rate}}", with: String(format: "%.2f", rate))
    }

    private static func jsonEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }
}

// MARK: - MiMoTTS

struct MiMoTTSConfig: Codable, Equatable {
    /// 用户自己在设置里填的 API Key，不写进代码、不进仓库。
    var apiKey: String = ""
    var baseURL: String = "https://api.xiaomimimo.com/v1/chat/completions"
    var model: String = "mimo-v2.5-tts"
    /// 音色名；模板二进制里的默认值为 mimo_default。
    var voice: String = "mimo_default"
    /// 对话音色；留空时用主音色。
    var dialogueVoice: String = ""
    var format: String = "mp3" // mp3 / wav

    var isConfigured: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && URL(string: baseURL) != nil
    }
}

// MARK: - 存储

/// 三路配置的读写口径：UserDefaults 存 JSON，与现有 tts.* 设置一致。
/// 设置页用 @Published 包装做双向绑定；引擎只在创建时读一次快照。
final class TTSServiceStore: ObservableObject {
    @Published var http: HttpTTSConfig {
        didSet { save(http, key: Self.httpKey) }
    }
    @Published var custom: CustomTTSConfig {
        didSet { save(custom, key: Self.customKey) }
    }
    @Published var mimo: MiMoTTSConfig {
        didSet { save(mimo, key: Self.mimoKey) }
    }

    static let httpKey = "tts.httpConfig"
    static let customKey = "tts.customConfig"
    static let mimoKey = "tts.mimoConfig"

    init() {
        self.http = Self.load(HttpTTSConfig.self, key: Self.httpKey) ?? HttpTTSConfig()
        self.custom = Self.load(CustomTTSConfig.self, key: Self.customKey) ?? CustomTTSConfig()
        self.mimo = Self.load(MiMoTTSConfig.self, key: Self.mimoKey) ?? MiMoTTSConfig()
    }

    /// 从 UserDefaults 重新读一份（比如从设置页回来时刷新配置状态）。
    func reload() {
        http = Self.load(HttpTTSConfig.self, key: Self.httpKey) ?? HttpTTSConfig()
        custom = Self.load(CustomTTSConfig.self, key: Self.customKey) ?? CustomTTSConfig()
        mimo = Self.load(MiMoTTSConfig.self, key: Self.mimoKey) ?? MiMoTTSConfig()
    }

    static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func loadHttp() -> HttpTTSConfig {
        load(HttpTTSConfig.self, key: httpKey) ?? HttpTTSConfig()
    }

    static func loadCustom() -> CustomTTSConfig {
        load(CustomTTSConfig.self, key: customKey) ?? CustomTTSConfig()
    }

    static func loadMiMo() -> MiMoTTSConfig {
        load(MiMoTTSConfig.self, key: mimoKey) ?? MiMoTTSConfig()
    }
}

// MARK: - 错误

enum TTSServiceError: Error, LocalizedError {
    case notConfigured(String)
    case missingAPIKey
    case invalidURL
    case httpStatus(Int)
    case emptyAudio
    case invalidResponse(String)
    case timeout
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notConfigured(let what): return "\(what)尚未配置"
        case .missingAPIKey: return "请先填写 MiMo API Key"
        case .invalidURL: return "语音服务地址无效"
        case .httpStatus(let code): return "语音服务返回 HTTP \(code)"
        case .emptyAudio: return "语音服务未返回音频"
        case .invalidResponse(let what): return "语音服务返回异常：\(what)"
        case .timeout: return "语音服务请求超时"
        case .cancelled: return "语音请求已取消"
        }
    }
}
