import Foundation

/// 三路 TTS 的音频拉取客户端：每段返回一段音频字节。
/// 超时、失败都抛错，由控制器回落系统语音；客户端本身不切换引擎。

/// EdgeTTSClient 里同款的超时包装（它是 private 的，这里单独一份）。
func ttsWithTimeout<T>(seconds: UInt64, operation: @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            throw TTSServiceError.timeout
        }
        guard let result = try await group.next() else { throw TTSServiceError.timeout }
        group.cancelAll()
        return result
    }
}

private func checkAudioResponse(data: Data, response: URLResponse) throws -> Data {
    guard let http = response as? HTTPURLResponse else { throw TTSServiceError.invalidResponse("无 HTTP 响应") }
    guard (200..<300).contains(http.statusCode) else { throw TTSServiceError.httpStatus(http.statusCode) }
    guard !data.isEmpty else { throw TTSServiceError.emptyAudio }
    // 服务返回了 JSON 文本而不是音频：直接报出来，别让播放器去猜。
    if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
       contentType.contains("json"),
       let text = String(data: data, encoding: .utf8) {
        throw TTSServiceError.invalidResponse(String(text.prefix(120)))
    }
    return data
}

// MARK: - HttpTTS

enum HttpTTSClient {
    static let fetchTimeoutSeconds: UInt64 = 20

    static func fetchAudio(text: String, voice: String, config: HttpTTSConfig) async throws -> Data {
        guard config.isConfigured else { throw TTSServiceError.notConfigured("HTTP 语音") }
        guard let url = URL(string: config.expandedURL(for: text, voice: voice)) else { throw TTSServiceError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = config.method.uppercased() == "POST" ? "POST" : "GET"
        if request.httpMethod == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text])
        }
        return try await ttsWithTimeout(seconds: fetchTimeoutSeconds) {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                return try checkAudioResponse(data: data, response: response)
            } catch let error as TTSServiceError {
                throw error
            } catch is CancellationError {
                throw TTSServiceError.cancelled
            } catch {
                throw TTSServiceError.invalidResponse(error.localizedDescription)
            }
        }
    }
}

// MARK: - CustomTTS

enum CustomTTSClient {
    static let fetchTimeoutSeconds: UInt64 = 20

    static func fetchAudio(text: String, voice: String, config: CustomTTSConfig, rate: Double) async throws -> Data {
        guard config.isConfigured else { throw TTSServiceError.notConfigured("自定义语音") }
        guard let url = URL(string: config.url) else { throw TTSServiceError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = config.method.uppercased() == "GET" ? "GET" : "POST"
        for header in config.headers where !header.name.isEmpty {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        if request.httpMethod == "POST" {
            let body = config.expandedBody(for: text, voice: voice, rate: rate)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        return try await ttsWithTimeout(seconds: fetchTimeoutSeconds) {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw TTSServiceError.invalidResponse("无 HTTP 响应")
                }
                guard (200..<300).contains(http.statusCode) else { throw TTSServiceError.httpStatus(http.statusCode) }
                guard !data.isEmpty else { throw TTSServiceError.emptyAudio }
                switch config.responseMode {
                case .rawAudio:
                    return data
                case .jsonBase64:
                    return try audioFromJSON(data: data, keyPath: config.jsonAudioKey)
                }
            } catch let error as TTSServiceError {
                throw error
            } catch is CancellationError {
                throw TTSServiceError.cancelled
            } catch {
                throw TTSServiceError.invalidResponse(error.localizedDescription)
            }
        }
    }

    /// 按点号路径从 JSON 里取 base64 音频，如 `data` 或 `audio.data`。
    static func audioFromJSON(data: Data, keyPath: String) throws -> Data {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TTSServiceError.invalidResponse("响应不是 JSON")
        }
        var current: Any? = json
        for key in keyPath.split(separator: ".").map(String.init) {
            current = (current as? [String: Any])?[key]
        }
        guard let base64 = current as? String,
              let audio = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              !audio.isEmpty else {
            throw TTSServiceError.invalidResponse("JSON 里没有找到音频字段 \(keyPath)")
        }
        return audio
    }
}

// MARK: - MiMoTTS

/// 小米 MiMo 语音：OpenAI 兼容的 chat completions 音频接口（公开接口）。
/// POST {baseURL}，Bearer API Key，body 里 modalities 带 audio；
/// 返回 choices[0].message.audio.data（base64 音频）。
/// 模型默认 mimo-v2.5-tts，音色默认 mimo_default（模板二进制里的默认值）。
enum MiMoTTSClient {
    static let fetchTimeoutSeconds: UInt64 = 30

    static func fetchAudio(text: String, voice: String, config: MiMoTTSConfig) async throws -> Data {
        guard !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TTSServiceError.missingAPIKey
        }
        guard let url = URL(string: config.baseURL) else { throw TTSServiceError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": config.model,
            "messages": [["role": "user", "content": text]],
            "modalities": ["text", "audio"],
            "audio": ["voice": voice, "format": config.format],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return try await ttsWithTimeout(seconds: fetchTimeoutSeconds) {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw TTSServiceError.invalidResponse("无 HTTP 响应")
                }
                if http.statusCode == 401 || http.statusCode == 403 {
                    throw TTSServiceError.invalidResponse("MiMo API Key 无效或无权限")
                }
                guard (200..<300).contains(http.statusCode) else { throw TTSServiceError.httpStatus(http.statusCode) }
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let message = choices.first?["message"] as? [String: Any],
                      let audio = message["audio"] as? [String: Any],
                      let base64 = audio["data"] as? String,
                      let audioData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
                      !audioData.isEmpty else {
                    throw TTSServiceError.invalidResponse("响应里没有音频数据")
                }
                return audioData
            } catch let error as TTSServiceError {
                throw error
            } catch is CancellationError {
                throw TTSServiceError.cancelled
            } catch {
                throw TTSServiceError.invalidResponse(error.localizedDescription)
            }
        }
    }
}
