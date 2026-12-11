import AVFoundation
import Foundation

/// 五期：自定义朗读源导入（开源阅读 Legado HttpTTS 兼容）。
///
/// 与现有 HTTP / 自定义 / MiMo 三路配置并存、互不迁移：导入源是多源列表，
/// 在听书页选「导入朗读源」引擎时用当前选中的那一个；导入内容只存本机
/// Application Support，绝不进仓库。朗读源与书源是两种文件，导入入口在
/// 语音服务设置里，不进书源列表。
///
/// 字段兼容 Legado HttpTTS：id / name / url（可含 `@js:` 前缀、`{{}}`
/// 模板或 JS 表达式）、method / header / body、contentType、
/// concurrentRate、loginUrl / loginUi（只存不执行，见下）、parse
/// （JSON 路径取音频 URL / base64）、voices、enabled。
/// loginUrl / loginUi / loginCheckJs 只原样保存与导出，本期不执行任何
/// 登录流程——需要登录态的源请自行在 header 里带好凭据。
/// 模板占位：`{{text}}` / `{{speakText}}` 待读文本、`{{voice}}` 音色、
/// `{{rate}}` 语速倍率（1.00 为正常）、`{{speakSpeed}}` 语速整数
/// （10 为正常，Legado 口径）；其余 `{{表达式}}` 按 JS 求值。

// MARK: - 模型

struct ImportedTTSSource: Codable, Identifiable, Equatable {
    /// Legado 的 id 是数字，导出也可能是字符串；内部统一存字符串，
    /// 同 id 导入覆盖旧的。
    var id: String
    var name: String
    /// 地址：http/https 模板、`@js:` 脚本（返回地址或地址+选项）、
    /// 或 JS 表达式；可带 Legado 风格的 `,{method:..,body:..,headers:{..}}` 后缀。
    var url: String
    /// GET / POST；空表示按有没有 body 推断。
    var method: String = ""
    /// 请求头（Legado 的 header 字段是 JSON 字符串，导入时拆成字典存）。
    var headers: [String: String] = [:]
    /// 请求体模板（POST 用），占位符同 url；空时默认发 JSON 文本。
    var body: String = ""
    var contentType: String = ""
    /// 并发上限原文，如 "3" 或 Legado 的 "3/1000"（3 次/1000ms，只取次数）。
    var concurrentRate: String = ""
    /// 只存不执行：登录地址与登录界面定义。
    var loginUrl: String = ""
    var loginUi: String = ""
    var loginCheckJs: String = ""
    /// 响应解析：JSON 路径（如 `data.url`）或 JSON 对象
    /// （如 `{"audioUrl":"data.url"}` / `{"base64":"data"}`）；空表示自动判断。
    var parse: String = ""
    /// 可选音色列表与当前选中音色；对话音色留空跟主音色。
    var voices: [String] = []
    var voice: String = ""
    var dialogueVoice: String = ""
    /// 语速模式：auto（模板里有 {{rate}}/{{speakSpeed}} 就传给服务，
    /// 否则播放变速）/ url（只传模板）/ playback（只播放变速）。
    var speedMode: String = "auto"
    /// JS 公共库（Legado jsLib），求值前拼在脚本前面。
    var jsLib: String = ""
    var enabled: Bool = true

    /// 并发上限：解析 concurrentRate 的次数部分，夹在 1–8，缺省 4。
    var concurrencyLimit: Int {
        let head = concurrentRate.split(separator: "/").first.map(String.init) ?? ""
        let value = Int(head.trimmingCharacters(in: .whitespaces)) ?? 4
        return min(8, max(1, value))
    }

    /// 主音色：选中音色优先，其次音色表第一个。
    var primaryVoice: String {
        voice.isEmpty ? (voices.first ?? "") : voice
    }

    /// 模板是否自己接管语速（决定 auto 模式走哪条）。
    var templateHandlesSpeed: Bool {
        [url, body].contains { $0.contains("{{rate}}") || $0.contains("{{speakSpeed}}") }
            || headers.values.contains { $0.contains("{{rate}}") || $0.contains("{{speakSpeed}}") }
    }

    var usesPlaybackSpeed: Bool {
        switch speedMode {
        case "playback": return true
        case "url": return false
        default: return !templateHandlesSpeed
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, name, url, method, headers, body, contentType, concurrentRate
        case loginUrl, loginUi, loginCheckJs, parse, voices, voice
        case dialogueVoice, speedMode, jsLib, enabled
    }

    init(id: String, name: String, url: String) {
        self.id = id
        self.name = name
        self.url = url
    }

    /// 宽容解码：备份/旧文件缺字段时用默认值，不整批失败。
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try box.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try box.decodeIfPresent(String.self, forKey: .url) ?? ""
        method = try box.decodeIfPresent(String.self, forKey: .method) ?? ""
        headers = try box.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        body = try box.decodeIfPresent(String.self, forKey: .body) ?? ""
        contentType = try box.decodeIfPresent(String.self, forKey: .contentType) ?? ""
        concurrentRate = try box.decodeIfPresent(String.self, forKey: .concurrentRate) ?? ""
        loginUrl = try box.decodeIfPresent(String.self, forKey: .loginUrl) ?? ""
        loginUi = try box.decodeIfPresent(String.self, forKey: .loginUi) ?? ""
        loginCheckJs = try box.decodeIfPresent(String.self, forKey: .loginCheckJs) ?? ""
        parse = try box.decodeIfPresent(String.self, forKey: .parse) ?? ""
        voices = try box.decodeIfPresent([String].self, forKey: .voices) ?? []
        voice = try box.decodeIfPresent(String.self, forKey: .voice) ?? ""
        dialogueVoice = try box.decodeIfPresent(String.self, forKey: .dialogueVoice) ?? ""
        speedMode = try box.decodeIfPresent(String.self, forKey: .speedMode) ?? "auto"
        jsLib = try box.decodeIfPresent(String.self, forKey: .jsLib) ?? ""
        enabled = try box.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

// MARK: - 存储

/// 导入朗读源的存储与管理：列表顺序即展示顺序，选中源供引擎取用。
/// 落盘 Application Support/PanghuReader/TTSSources/sources.json，
/// 原子写；写前把上一份可读的存成 .bak，损坏时先回退 .bak 再回退空表。
@MainActor
final class TTSSourceStore: ObservableObject {
    static let shared = TTSSourceStore()

    @Published var sources: [ImportedTTSSource] = [] {
        didSet { if !isRestoring { save() } }
    }
    @Published var selectedID: String? {
        didSet { if !isRestoring { save() } }
    }
    /// 最近一次落盘/读取的问题（损坏回退等），管理页展示，不静默吞。
    @Published private(set) var storageMessage: String?

    private var isRestoring = false

    private struct Snapshot: Codable {
        var sources: [ImportedTTSSource]
        var selectedID: String?
    }

    private static var directory: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("PanghuReader/TTSSources", isDirectory: true)
    }

    private static var fileURL: URL? { directory?.appendingPathComponent("sources.json") }
    private static var backupURL: URL? { directory?.appendingPathComponent("sources.json.bak") }

    init() {
        let snapshot = Self.loadSnapshot()
        sources = snapshot.sources
        selectedID = snapshot.selectedID
        storageMessage = snapshot.message
    }

    /// 备份恢复入口：整表替换并落盘（备份子任务引用此签名）。
    func restore(sources: [ImportedTTSSource], selectedID: String?) {
        isRestoring = true
        self.sources = sources
        self.selectedID = selectedID
        isRestoring = false
        save()
    }

    /// 当前选中源（不看启停，引擎与管理页各自判断）。
    var selectedSource: ImportedTTSSource? {
        guard let selectedID else { return nil }
        return sources.first { $0.id == selectedID }
    }

    /// 导入一批：同 id 覆盖（保留原位置），新 id 追加；没有选中源时
    /// 自动选中第一个启用的导入源，省一步手动选。
    @discardableResult
    func importSources(_ incoming: [ImportedTTSSource]) -> (added: Int, updated: Int) {
        var added = 0
        var updated = 0
        var next = sources
        for source in incoming {
            if let index = next.firstIndex(where: { $0.id == source.id }) {
                next[index] = source
                updated += 1
            } else {
                next.append(source)
                added += 1
            }
        }
        sources = next
        if selectedID == nil || !next.contains(where: { $0.id == selectedID }) {
            selectedID = next.first(where: { $0.enabled })?.id ?? next.first?.id
        }
        return (added, updated)
    }

    /// 编辑保存（按 id 覆盖）；id 被改掉时按新源追加、旧的保留给用户删，
    /// 避免编辑时手滑改 id 把原源弄丢。
    func update(_ source: ImportedTTSSource) {
        if let index = sources.firstIndex(where: { $0.id == source.id }) {
            sources[index] = source
        } else {
            sources.append(source)
        }
    }

    func remove(id: String) {
        sources.removeAll { $0.id == id }
        if selectedID == id {
            selectedID = sources.first(where: { $0.enabled })?.id ?? sources.first?.id
        }
    }

    func setEnabled(_ enabled: Bool, id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].enabled = enabled
    }

    func select(id: String) {
        selectedID = id
    }

    /// 排序：上移/下移一格（管理页按钮用，不依赖 List 的 onMove）。
    func move(id: String, by offset: Int) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard sources.indices.contains(target) else { return }
        sources.swapAt(index, target)
    }

    /// 导出为 Legado HttpTTS 兼容 JSON 数组（单个或全部）。
    func exportData(ids: [String]? = nil) -> Data? {
        let list = ids.map { wanted in sources.filter { wanted.contains($0.id) } } ?? sources
        let objects = list.map { TTSSourceImporter.exportObject($0) }
        return try? JSONSerialization.data(
            withJSONObject: objects, options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: 落盘

    private func save() {
        guard let directory = Self.directory, let fileURL = Self.fileURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            // 上一份还能读才留作 .bak，损坏文件不覆盖好备份。
            if let backupURL = Self.backupURL,
               let existing = try? Data(contentsOf: fileURL),
               (try? JSONDecoder().decode(Snapshot.self, from: existing)) != nil {
                try? existing.write(to: backupURL, options: .atomic)
            }
            let data = try JSONEncoder().encode(
                Snapshot(sources: sources, selectedID: selectedID))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            storageMessage = "朗读源保存失败：\(error.localizedDescription)"
        }
    }

    private static func loadSnapshot() -> (sources: [ImportedTTSSource], selectedID: String?, message: String?) {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            return ([], nil, nil)
        }
        if let data = try? Data(contentsOf: fileURL),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            return (snapshot.sources, snapshot.selectedID, nil)
        }
        // 主文件损坏：回退上一份备份，备份也没有就空表起步并明说。
        if let backupURL, let data = try? Data(contentsOf: backupURL),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            return (snapshot.sources, snapshot.selectedID,
                    "朗读源文件损坏，已回退到上一份备份")
        }
        return ([], nil, "朗读源文件损坏且无可用备份，已从空列表开始（原文件未删除）")
    }
}

// MARK: - 导入解析

/// 导入解析：粘贴 JSON / 网址下载 / 文件共用这一条。
/// 接受 Legado 导出的数组、单个对象、或 {"sources":[...]} 包装；
/// 逐条校验（必填 id/name/url、地址须 http/https 或 @js/JS 表达式），
/// 坏条目逐条报错跳过，能导入的照常导入，不整批失败。
enum TTSSourceImporter {
    /// 导入体积上限 2MB（粘贴/文件/网址下载同一口径）。
    static let maxImportBytes = 2 * 1024 * 1024

    struct Result {
        var sources: [ImportedTTSSource] = []
        var errors: [String] = []
    }

    static func parse(data: Data) -> Result {
        var result = Result()
        guard data.count <= maxImportBytes else {
            result.errors.append("内容超过 2MB 上限，未导入")
            return result
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            result.errors.append("不是有效的 JSON，未导入")
            return result
        }
        let items: [Any]
        if let array = json as? [Any] {
            items = array
        } else if let object = json as? [String: Any] {
            if let nested = (object["sources"] as? [Any])
                ?? (object["httpTTS"] as? [Any])
                ?? (object["ttsSources"] as? [Any]) {
                items = nested
            } else {
                items = [object]
            }
        } else {
            result.errors.append("JSON 顶层应是朗读源对象或数组，未导入")
            return result
        }
        guard !items.isEmpty else {
            result.errors.append("没有可导入的朗读源")
            return result
        }
        for (offset, item) in items.enumerated() {
            switch parseOne(item) {
            case .success(let source):
                result.sources.append(source)
            case .failure(let message):
                result.errors.append("第 \(offset + 1) 条：\(message)")
            }
        }
        return result
    }

    /// 从网址下载导入内容：只收 http/https，流式读并卡 2MB 上限，
    /// 不把超大响应整份吞进内存。
    static func fetchImportData(from urlString: String) async throws -> Data {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw TTSServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TTSServiceError.httpStatus(http.statusCode)
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxImportBytes {
                throw TTSServiceError.invalidResponse("导入内容超过 2MB 上限")
            }
        }
        return data
    }

    // MARK: 单条

    private enum OneResult {
        case success(ImportedTTSSource)
        case failure(String)
    }

    private static func parseOne(_ item: Any) -> OneResult {
        guard let object = item as? [String: Any] else {
            return .failure("不是朗读源对象")
        }
        // 书源文件误投到这里时给个明确提示，不当朗读源硬吞。
        if object["bookSourceUrl"] != nil || object["ruleSearch"] != nil {
            return .failure("这是书源文件，请到书源页导入")
        }
        let id = stringValue(object["id"])
        let name = stringValue(object["name"])
        let url = stringValue(object["url"])
        guard !id.isEmpty else { return .failure("缺 id") }
        guard !name.isEmpty else { return .failure("「\(id)」缺 name") }
        guard !url.isEmpty else { return .failure("「\(name)」缺 url") }
        guard isAcceptableURL(url) else {
            return .failure("「\(name)」的 url 不是 http/https 地址、@js 脚本或 JS 表达式")
        }
        var source = ImportedTTSSource(id: id, name: name, url: url)
        source.method = stringValue(object["method"]).uppercased()
        source.headers = headerValue(object["header"] ?? object["headers"])
        source.body = stringValue(object["body"])
        source.contentType = stringValue(object["contentType"])
        source.concurrentRate = stringValue(object["concurrentRate"])
        source.loginUrl = stringValue(object["loginUrl"])
        source.loginUi = rawStringValue(object["loginUi"])
        source.loginCheckJs = stringValue(object["loginCheckJs"])
        source.parse = rawStringValue(object["parse"])
        source.voices = voiceValues(object["voices"] ?? object["voiceList"])
        source.voice = stringValue(object["voice"])
        source.dialogueVoice = stringValue(object["dialogueVoice"])
        let speedMode = stringValue(object["speedMode"]).lowercased()
        source.speedMode = ["url", "playback"].contains(speedMode) ? speedMode : "auto"
        source.jsLib = stringValue(object["jsLib"])
        if let enabled = object["enabled"] as? Bool {
            source.enabled = enabled
        } else if let enabled = object["enabled"] as? NSNumber {
            source.enabled = enabled.boolValue
        }
        return .success(source)
    }

    /// 地址可接受形态：http/https（含 {{}} 模板）、@js: 脚本、
    /// 或 JS 表达式（模板字符串、java.* 调用、拼接等）。
    static func isAcceptableURL(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@js:") {
            return !value.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // 模板占位先换成哑值再验 scheme，{{text}} 之类不挡路。
        var probe = value
        while let open = probe.range(of: "{{"),
              let close = probe.range(of: "}}", range: open.upperBound..<probe.endIndex) {
            probe.replaceSubrange(open.lowerBound..<close.upperBound, with: "x")
        }
        if let scheme = URL(string: probe)?.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return true
        }
        // JS 表达式：Legado 里 url 直接写脚本表达式求出地址。
        let jsMarkers = ["java.", "`", "=>", "function", "JSON.", "encodeURI"]
        return jsMarkers.contains { value.contains($0) }
    }

    // MARK: 字段宽容取值

    /// 字符串/数字/布尔都收（id、concurrentRate 在 Legado 里常是数字）。
    private static func stringValue(_ value: Any?) -> String {
        switch value {
        case let text as String:
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let number as NSNumber:
            // id 是长整数时别带上 .0。
            if number.doubleValue == Double(number.int64Value) {
                return String(number.int64Value)
            }
            return number.stringValue
        default:
            return ""
        }
    }

    /// loginUi / parse 可能是对象或数组：原样存成 JSON 文本，导出再还原。
    private static func rawStringValue(_ value: Any?) -> String {
        if let text = value as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    /// header：Legado 是 JSON 字符串，也接受直接给对象；
    /// 值里的占位符原样保留，请求时再替换。
    private static func headerValue(_ value: Any?) -> [String: String] {
        var object: [String: Any]?
        if let dict = value as? [String: Any] {
            object = dict
        } else if let text = value as? String,
                  let data = text.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = dict
        }
        guard let object else { return [:] }
        var headers: [String: String] = [:]
        for (key, raw) in object {
            let text = stringValue(raw)
            if !key.isEmpty, !text.isEmpty { headers[key] = text }
        }
        return headers
    }

    /// voices：字符串数组，或 [{name/id/value: ...}] 对象数组。
    private static func voiceValues(_ value: Any?) -> [String] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { item in
            if let text = item as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let object = item as? [String: Any] {
                let picked = ["value", "id", "name"]
                    .map { stringValue(object[$0]) }
                    .first { !$0.isEmpty } ?? ""
                return picked.isEmpty ? nil : picked
            }
            return nil
        }
    }

    // MARK: 导出

    /// 还原成 Legado HttpTTS 字段：id 能转数字就给数字，header 给
    /// JSON 字符串，loginUi/parse 存的是 JSON 文本就还原成对象。
    static func exportObject(_ source: ImportedTTSSource) -> [String: Any] {
        var object: [String: Any] = [:]
        if let numeric = Int64(source.id) {
            object["id"] = NSNumber(value: numeric)
        } else {
            object["id"] = source.id
        }
        object["name"] = source.name
        object["url"] = source.url
        object["enabled"] = source.enabled
        if !source.method.isEmpty { object["method"] = source.method }
        if !source.headers.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: source.headers),
           let text = String(data: data, encoding: .utf8) {
            object["header"] = text
        }
        if !source.body.isEmpty { object["body"] = source.body }
        if !source.contentType.isEmpty { object["contentType"] = source.contentType }
        if !source.concurrentRate.isEmpty { object["concurrentRate"] = source.concurrentRate }
        if !source.loginUrl.isEmpty { object["loginUrl"] = source.loginUrl }
        if !source.loginUi.isEmpty { object["loginUi"] = jsonOrString(source.loginUi) }
        if !source.loginCheckJs.isEmpty { object["loginCheckJs"] = source.loginCheckJs }
        if !source.parse.isEmpty { object["parse"] = jsonOrString(source.parse) }
        if !source.voices.isEmpty { object["voices"] = source.voices }
        if !source.voice.isEmpty { object["voice"] = source.voice }
        if !source.dialogueVoice.isEmpty { object["dialogueVoice"] = source.dialogueVoice }
        if source.speedMode != "auto" { object["speedMode"] = source.speedMode }
        if !source.jsLib.isEmpty { object["jsLib"] = source.jsLib }
        return object
    }

    private static func jsonOrString(_ text: String) -> Any {
        if let data = text.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            return json
        }
        return text
    }
}

// MARK: - 并发限制

/// 按源 id 的信号量：concurrentRate 是上限，预合成再多也不超。
/// 等待中被取消（暂停/换设置清预合成）就退出队列抛 CancellationError，
/// 不占名额、不把后续等待者堵死。
final class TTSSourceSemaphore: @unchecked Sendable {
    static let shared = TTSSourceSemaphore()

    private let lock = NSLock()
    private var running: [String: Int] = [:]
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Void, Error>)]] = [:]

    func acquire(id: String, limit: Int) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let current = running[id, default: 0]
                if current < limit, (waiters[id] ?? []).isEmpty {
                    running[id] = current + 1
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters[id, default: []].append((waiterID, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            var cancelled: CheckedContinuation<Void, Error>?
            if var queue = waiters[id],
               let index = queue.firstIndex(where: { $0.id == waiterID }) {
                cancelled = queue.remove(at: index).continuation
                waiters[id] = queue
            }
            lock.unlock()
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func release(id: String) {
        lock.lock()
        if var queue = waiters[id], !queue.isEmpty {
            // 名额直接转交队首，running 计数不变。
            let next = queue.removeFirst()
            waiters[id] = queue
            lock.unlock()
            next.continuation.resume()
        } else {
            running[id] = max(0, running[id, default: 0] - 1)
            lock.unlock()
        }
    }
}

// MARK: - 客户端

/// 导入源音频拉取：拼请求（模板/@js/JS 表达式）→ 拉取 → 按 parse 或
/// 自动判断取音频（原始字节 / JSON base64 / JSON 里音频 URL 二次下载）。
/// 失败一律抛 TTSServiceError，由控制器回落系统语音（现有口径）。
enum ImportedTTSClient {
    static let fetchTimeoutSeconds: UInt64 = 25
    /// 单段音频上限，防服务返回整本书大小的东西把内存吃光。
    static let maxAudioBytes = 30 * 1024 * 1024

    /// rate 是控制器语速（0.30–0.80，0.50 为正常）；换算成倍率给
    /// 模板 {{rate}}（1.00 正常）与 {{speakSpeed}}（10 正常）。
    static func fetchAudio(
        text: String, voice: String, rate: Double, source: ImportedTTSSource
    ) async throws -> Data {
        guard source.enabled else {
            throw TTSServiceError.notConfigured("导入朗读源「\(source.name)」已停用")
        }
        let multiplier = min(1.6, max(0.6, rate / 0.5))
        try await TTSSourceSemaphore.shared.acquire(
            id: source.id, limit: source.concurrencyLimit)
        let data: Data
        do {
            data = try await fetchLocked(
                text: text, voice: voice, multiplier: multiplier, source: source)
        } catch {
            TTSSourceSemaphore.shared.release(id: source.id)
            throw error
        }
        TTSSourceSemaphore.shared.release(id: source.id)
        // 播放变速模式：服务按正常语速合成，这里离线变速后交给播放器；
        // 变速失败不判死刑，原速播放总比回落系统语音强。
        if source.usesPlaybackSpeed, abs(multiplier - 1) > 0.01 {
            if let stretched = await Task.detached(priority: .userInitiated, operation: {
                applyPlaybackRate(data: data, multiplier: multiplier)
            }).value {
                return stretched
            }
        }
        return data
    }

    private static func fetchLocked(
        text: String, voice: String, multiplier: Double, source: ImportedTTSSource
    ) async throws -> Data {
        let resolved = try await resolveRequest(
            text: text, voice: voice, multiplier: multiplier, source: source)
        guard let url = URL(string: resolved.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw TTSServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = resolved.method
        for (name, value) in resolved.headers where !name.isEmpty {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if resolved.method == "POST" {
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue(
                    source.contentType.isEmpty ? "application/json" : source.contentType,
                    forHTTPHeaderField: "Content-Type")
            }
            request.httpBody = Data(resolved.body.utf8)
        }
        return try await ttsWithTimeout(seconds: fetchTimeoutSeconds) {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw TTSServiceError.invalidResponse("无 HTTP 响应")
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw TTSServiceError.httpStatus(http.statusCode)
                }
                guard !data.isEmpty else { throw TTSServiceError.emptyAudio }
                guard data.count <= maxAudioBytes else {
                    throw TTSServiceError.invalidResponse("音频超过 30MB 上限")
                }
                return try await extractAudio(
                    data: data,
                    contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                    source: source, headers: resolved.headers)
            } catch let error as TTSServiceError {
                throw error
            } catch is CancellationError {
                throw TTSServiceError.cancelled
            } catch {
                throw TTSServiceError.invalidResponse(error.localizedDescription)
            }
        }
    }

    // MARK: 请求拼装

    struct ResolvedRequest {
        var url: String
        var method: String
        var headers: [String: String]
        var body: String
    }

    /// 把源的 url 形态（@js / JS 表达式 / 模板 / 带选项后缀）统一
    /// 解析成可直接发的请求；method/body/headers 以源字段为底、
    /// url 选项后缀覆盖（Legado 口径：后缀是这一次请求的选项）。
    static func resolveRequest(
        text: String, voice: String, multiplier: Double, source: ImportedTTSSource
    ) async throws -> ResolvedRequest {
        var rawURL = source.url.trimmingCharacters(in: .whitespacesAndNewlines)
        var optionMethod = ""
        var optionBody: String?
        var optionHeaders: [String: String] = [:]

        if rawURL.hasPrefix("@js:") {
            // @js 地址脚本：10s 超时，结果是地址或地址+选项或 JSON。
            let script = String(rawURL.dropFirst(4))
            rawURL = try await evaluateScript(
                script, text: text, voice: voice, multiplier: multiplier,
                source: source, timeout: 10)
        } else if !rawURL.lowercased().hasPrefix("http://"),
                  !rawURL.lowercased().hasPrefix("https://") {
            // 裸 JS 表达式：5s 超时求出地址。
            rawURL = try await evaluateScript(
                rawURL, text: text, voice: voice, multiplier: multiplier,
                source: source, timeout: 5)
        }
        rawURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)

        // JS 返回 JSON 对象：{"url":..,"method":..,"body":..,"headers":{..}}
        if rawURL.hasPrefix("{"),
           let data = rawURL.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let inner = object["url"] as? String {
            rawURL = inner
            optionMethod = (object["method"] as? String) ?? ""
            optionBody = object["body"] as? String
            if let headers = object["headers"] as? [String: Any] {
                for (key, value) in headers {
                    if let text = value as? String { optionHeaders[key] = text }
                }
            }
        }

        // Legado 选项后缀：https://…,{method:'POST',body:'…',headers:{…}}
        if let split = splitURLOptions(rawURL) {
            rawURL = split.url
            if optionMethod.isEmpty { optionMethod = split.method }
            if optionBody == nil { optionBody = split.body }
            for (key, value) in split.headers where optionHeaders[key] == nil {
                optionHeaders[key] = value
            }
        }

        let expandedURL = try await expandTemplate(
            rawURL, text: text, voice: voice, multiplier: multiplier,
            source: source, urlEncodeText: true)
        var headers: [String: String] = [:]
        for (name, value) in source.headers {
            headers[name] = try await expandTemplate(
                value, text: text, voice: voice, multiplier: multiplier,
                source: source, urlEncodeText: false)
        }
        for (name, value) in optionHeaders {
            headers[name] = try await expandTemplate(
                value, text: text, voice: voice, multiplier: multiplier,
                source: source, urlEncodeText: false)
        }
        let bodyTemplate = optionBody ?? source.body
        let method = [optionMethod, source.method]
            .map { $0.uppercased() }
            .first { $0 == "GET" || $0 == "POST" }
            ?? (bodyTemplate.isEmpty ? "GET" : "POST")
        var body = ""
        if method == "POST" {
            if bodyTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let payload: [String: Any] = ["text": text, "voice": voice]
                body = (try? JSONSerialization.data(withJSONObject: payload))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
            } else {
                body = try await expandTemplate(
                    bodyTemplate, text: text, voice: voice, multiplier: multiplier,
                    source: source, urlEncodeText: false, jsonEscapeText: true)
            }
        }
        return ResolvedRequest(url: expandedURL, method: method, headers: headers, body: body)
    }

    /// 模板替换：已知占位直接换，其余 {{表达式}} 按 JS 求值（5s）。
    /// url 里文本做百分号编码；请求体里做 JSON 转义（模板自带引号时
    /// 不会把 JSON 撑破；表单类模板里转义字符也无害）。
    static func expandTemplate(
        _ template: String, text: String, voice: String, multiplier: Double,
        source: ImportedTTSSource, urlEncodeText: Bool, jsonEscapeText: Bool = false
    ) async throws -> String {
        var result = template
        let textValue = urlEncodeText
            ? (text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
            : (jsonEscapeText ? jsonEscape(text) : text)
        let voiceValue = urlEncodeText
            ? (voice.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
            : (jsonEscapeText ? jsonEscape(voice) : voice)
        result = result
            .replacingOccurrences(of: "{{text}}", with: textValue)
            .replacingOccurrences(of: "{{speakText}}", with: textValue)
            .replacingOccurrences(of: "{{voice}}", with: voiceValue)
            .replacingOccurrences(of: "{{rate}}", with: String(format: "%.2f", multiplier))
            .replacingOccurrences(
                of: "{{speakSpeed}}", with: String(Int((multiplier * 10).rounded())))
        // 剩下的 {{…}} 是 JS 表达式（Legado 模板口径），逐个求值替换；
        // 上限 8 次，防脚本返回带模板的结果时无限循环。
        var expansions = 0
        while expansions < 8, let open = result.range(of: "{{"),
              let close = result.range(of: "}}", range: open.upperBound..<result.endIndex) {
            let expression = String(result[open.upperBound..<close.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let value = expression.isEmpty ? "" : try await evaluateScript(
                expression, text: text, voice: voice, multiplier: multiplier,
                source: source, timeout: 5)
            result.replaceSubrange(open.lowerBound..<close.upperBound, with: value)
            expansions += 1
        }
        return result
    }

    /// JS 求值唯一出口（ScriptRuntime 由脚本子任务提供）。
    /// ctx 含 text/speakText/voice/rate/speakSpeed，脚本里 java.encodeURI /
    /// base64 / md5 / log 可用；无书源宿主能力。allowHTTP 放行是因为
    /// @js 朗读源常要先请求令牌接口——只给这一条路，不给书源能力。
    private static func evaluateScript(
        _ script: String, text: String, voice: String, multiplier: Double,
        source: ImportedTTSSource, timeout: TimeInterval
    ) async throws -> String {
        let full = source.jsLib.isEmpty ? script : source.jsLib + "\n" + script
        do {
            // ScriptRuntime.evaluate 同步阻塞（信号量等超时），挪后台跑；
            // 返回 JSON 兼容值，这里统一转字符串（对象转 JSON 文本）。
            let ctx: [String: Any] = [
                "text": text,
                "speakText": text,
                "voice": voice,
                "rate": multiplier,
                "speakSpeed": Int((multiplier * 10).rounded()),
            ]
            let value: Any? = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try ScriptRuntime.evaluate(
                            script: full, ctx: ctx, timeout: timeout,
                            allowHTTP: true, store: [:])
                    })
                }
            }
            if let string = value as? String { return string }
            if let number = value as? NSNumber { return number.stringValue }
            if let value,
               let data = try? JSONSerialization.data(withJSONObject: value),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
            return ""
        } catch let error as TTSServiceError {
            throw error
        } catch {
            throw TTSServiceError.invalidResponse(
                "朗读源脚本出错：\(error.localizedDescription)")
        }
    }

    private static func jsonEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    // MARK: Legado url 选项后缀

    struct URLOptions {
        var url: String
        var method: String
        var body: String?
        var headers: [String: String]
    }

    /// 拆 `地址,{method:'POST',body:'…',headers:{'K':'V'}}`。
    /// 后缀是 JS 对象字面量（单引号、无引号键），用宽容正则抽字段；
    /// 拆不出 method/body/headers 任一字段就不当选项后缀，地址原样。
    static func splitURLOptions(_ raw: String) -> URLOptions? {
        guard let marker = raw.range(of: ",{", options: .backwards),
              raw.hasSuffix("}") else { return nil }
        let optionsText = String(raw[marker.lowerBound...])
        let method = firstCapture(
            in: optionsText, pattern: #"method\s*:\s*['"](\w+)['"]"#) ?? ""
        let body = firstCapture(
            in: optionsText, pattern: #"body\s*:\s*'((?:\\.|[^'\\])*)'"#)
            ?? firstCapture(in: optionsText, pattern: #"body\s*:\s*"((?:\\.|[^"\\])*)""#)
        var headers: [String: String] = [:]
        if let headerBlock = firstCapture(
            in: optionsText, pattern: #"headers\s*:\s*\{([^}]*)\}"#) {
            let pairPattern = #"['"]([^'"]+)['"]\s*:\s*'((?:\\.|[^'\\])*)'|['"]([^'"]+)['"]\s*:\s*"((?:\\.|[^"\\])*)""#
            if let regex = try? NSRegularExpression(pattern: pairPattern) {
                let range = NSRange(headerBlock.startIndex..., in: headerBlock)
                for match in regex.matches(in: headerBlock, range: range) {
                    let key = capture(match, 1, in: headerBlock)
                        ?? capture(match, 3, in: headerBlock)
                    let value = capture(match, 2, in: headerBlock)
                        ?? capture(match, 4, in: headerBlock)
                    if let key, let value { headers[key] = unescapeJS(value) }
                }
            }
        }
        guard !method.isEmpty || body != nil || !headers.isEmpty else { return nil }
        return URLOptions(
            url: String(raw[..<marker.lowerBound]),
            method: method.uppercased(),
            body: body.map(unescapeJS),
            headers: headers)
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return capture(match, 1, in: text)
    }

    private static func capture(_ match: NSTextCheckingResult, _ group: Int, in text: String) -> String? {
        guard group < match.numberOfRanges,
              let range = Range(match.range(at: group), in: text) else { return nil }
        return String(text[range])
    }

    private static func unescapeJS(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\'", with: "'")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}

// MARK: - 响应取音频与播放变速

extension ImportedTTSClient {
    /// 从响应里取音频：parse 指定路径优先；没指定时按 Content-Type 与
    /// 内容形态自动判断（原始音频 / JSON base64 / JSON 里音频 URL /
    /// 纯文本音频 URL）。取到的字符串是 http 地址就二次下载，
    /// 是 data: URI 或 base64 就解码。
    static func extractAudio(
        data: Data, contentType: String,
        source: ImportedTTSSource, headers: [String: String]
    ) async throws -> Data {
        let parse = source.parse.trimmingCharacters(in: .whitespacesAndNewlines)
        if !parse.isEmpty {
            guard let json = try? JSONSerialization.jsonObject(with: data) else {
                throw TTSServiceError.invalidResponse("源指定了 parse 解析，但响应不是 JSON")
            }
            for path in parsePaths(parse) {
                if let value = value(atPath: path, in: json) as? String,
                   let audio = try await audio(fromString: value, headers: headers) {
                    return audio
                }
            }
            throw TTSServiceError.invalidResponse("parse 路径 \(parse) 没取到音频")
        }
        let lowered = contentType.lowercased()
        let looksJSON = lowered.contains("json")
            || data.first == UInt8(ascii: "{") || data.first == UInt8(ascii: "[")
        if looksJSON, let json = try? JSONSerialization.jsonObject(with: data) {
            // 常见字段逐个试：先音频 URL 类，再 base64 类。
            let candidates = [
                "audioUrl", "audio_url", "url", "data.url", "data.audioUrl",
                "result.url", "audio", "data", "base64", "data.audio",
                "choices.0.message.audio.data",
            ]
            for path in candidates {
                if let value = value(atPath: path, in: json) as? String,
                   let audio = try await audio(fromString: value, headers: headers) {
                    return audio
                }
            }
            let snippet = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw TTSServiceError.invalidResponse("响应 JSON 里没找到音频：\(snippet)")
        }
        if lowered.contains("text"),
           let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           text.lowercased().hasPrefix("http") {
            return try await downloadAudio(urlString: text, headers: headers)
        }
        return data
    }

    /// parse 形态：纯路径 "data.url"；或对象
    /// {"audioUrl":"data.url"} / {"base64":"data"} / {"url":"…"}，
    /// 值都是路径，按 audioUrl→url→base64→data 顺序试。
    private static func parsePaths(_ parse: String) -> [String] {
        if parse.hasPrefix("{"),
           let data = parse.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return ["audioUrl", "url", "base64", "data", "audio"]
                .compactMap { object[$0] as? String }
                .filter { !$0.isEmpty }
        }
        return [parse]
    }

    /// 点号路径取值，数字段当数组下标（如 choices.0.message…）。
    private static func value(atPath path: String, in json: Any) -> Any? {
        var current: Any? = json
        for key in path.split(separator: ".").map(String.init) {
            if let dict = current as? [String: Any] {
                current = dict[key]
            } else if let array = current as? [Any], let index = Int(key),
                      array.indices.contains(index) {
                current = array[index]
            } else {
                return nil
            }
        }
        return current
    }

    /// 字符串形态的音频：http 地址二次下载；data: URI / base64 解码；
    /// 都不是返回 nil，让调用方试下一个候选字段。
    private static func audio(
        fromString value: String, headers: [String: String]
    ) async throws -> Data? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("http://")
            || trimmed.lowercased().hasPrefix("https://") {
            return try await downloadAudio(urlString: trimmed, headers: headers)
        }
        if trimmed.lowercased().hasPrefix("data:"),
           let comma = trimmed.firstIndex(of: ",") {
            let payload = String(trimmed[trimmed.index(after: comma)...])
            if let decoded = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
               !decoded.isEmpty {
                return decoded
            }
            return nil
        }
        // base64 音频至少几百字节，太短的多半是普通字段值，别误吞。
        guard trimmed.count >= 256,
              let decoded = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
              decoded.count > 100 else { return nil }
        return decoded
    }

    private static func downloadAudio(
        urlString: String, headers: [String: String]
    ) async throws -> Data {
        guard let url = URL(string: urlString) else { throw TTSServiceError.invalidURL }
        var request = URLRequest(url: url)
        // 二次下载带上源的请求头（不少服务音频地址也要同一份凭据）。
        for (name, value) in headers where !name.isEmpty {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw TTSServiceError.httpStatus(http.statusCode)
        }
        guard !data.isEmpty else { throw TTSServiceError.emptyAudio }
        guard data.count <= maxAudioBytes else {
            throw TTSServiceError.invalidResponse("音频超过 30MB 上限")
        }
        return data
    }

    /// 播放变速：离线渲染 time-pitch（变速不变调），输出 WAV 字节。
    /// 同步 CPU 活，调用方放后台任务；任何一步失败返回 nil 原速播放。
    static func applyPlaybackRate(data: Data, multiplier: Double) -> Data? {
        let directory = FileManager.default.temporaryDirectory
        let inputURL = directory.appendingPathComponent("tts-src-\(UUID().uuidString).audio")
        let outputURL = directory.appendingPathComponent("tts-src-\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: inputURL)
            try? FileManager.default.removeItem(at: outputURL)
        }
        // 渲染放闭包里：AVAudioFile 离开作用域先关闭落盘，再读字节，
        // 免得读到还没刷完的文件。
        let rendered: Bool = {
            do {
                try data.write(to: inputURL)
                let file = try AVAudioFile(forReading: inputURL)
                let format = file.processingFormat
                let engine = AVAudioEngine()
                let player = AVAudioPlayerNode()
                let pitch = AVAudioUnitTimePitch()
                pitch.rate = Float(multiplier)
                engine.attach(player)
                engine.attach(pitch)
                engine.connect(player, to: pitch, format: format)
                engine.connect(pitch, to: engine.mainMixerNode, format: format)
                let maxFrames: AVAudioFrameCount = 4096
                try engine.enableManualRenderingMode(
                    .offline, format: format, maximumFrameCount: maxFrames)
                player.scheduleFile(file, at: nil)
                try engine.start()
                player.play()
                defer {
                    player.stop()
                    engine.stop()
                }
                let outputFormat = engine.manualRenderingFormat
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: outputFormat, frameCapacity: maxFrames) else { return false }
                let outputFile = try AVAudioFile(
                    forWriting: outputURL, settings: outputFormat.settings)
                // 变速后总帧数约 原帧数/倍率，多留一秒尾巴防截断。
                let expected = Int64(Double(file.length) / multiplier)
                    + Int64(format.sampleRate)
                while engine.manualRenderingSampleTime < expected {
                    let remaining = expected - engine.manualRenderingSampleTime
                    let frames = AVAudioFrameCount(min(Int64(maxFrames), remaining))
                    let status = try engine.renderOffline(frames, to: buffer)
                    switch status {
                    case .success:
                        if buffer.frameLength > 0 {
                            try outputFile.write(from: buffer)
                        }
                    case .insufficientDataFromInputNode:
                        return true
                    case .cannotDoInCurrentContext:
                        continue
                    @unknown default:
                        return false
                    }
                }
                return true
            } catch {
                return false
            }
        }()
        guard rendered else { return nil }
        return try? Data(contentsOf: outputURL)
    }
}
