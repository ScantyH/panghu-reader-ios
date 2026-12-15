import AVFoundation
import Foundation

/// 朗读引擎种类。
enum TTSEngineKind: String, CaseIterable {
    case edge = "edge"      // 在线语音（微软自然语音）
    case http = "http"      // HTTP 语音（用户填的语音服务地址）
    case custom = "custom"  // 自定义语音（地址 + 请求模板）
    case mimo = "mimo"      // MiMo 语音（小米 MiMo）
    case imported = "imported"  // 导入朗读源（HttpTTS 兼容，多源选一）
    case system = "system"  // 系统语音
    var displayName: String {
        switch self {
        case .edge: return "在线语音"
        case .http: return "HTTP 语音"
        case .custom: return "自定义语音"
        case .mimo: return "MiMo 语音"
        case .imported: return "导入朗读源"
        case .system: return "系统语音"
        }
    }
    /// 需要联网的引擎：失败时统一回落系统语音。
    var isOnlineEngine: Bool { self != .system }
}

/// 朗读总控：选引擎、排队、发布朗读状态、失败回落、定时与续读。
/// 引擎只负责“一段一段读出来”，队列、设置、回落、续读都在这里。
/// 现有系统语音听书是回退：Edge 失败时自动切回它，行为与原来一致。
@MainActor
final class TTSController: NSObject, ObservableObject {
    @Published private(set) var speaking = false
    @Published private(set) var paused = false
    @Published private(set) var currentText = ""
    @Published private(set) var previousText = ""
    @Published private(set) var nextText = ""
    @Published private(set) var currentParagraphIndex: Int?
    @Published private(set) var totalParagraphs = 0
    @Published private(set) var readParagraphCount = 0
    @Published private(set) var usingFallback = false
    @Published private(set) var lastError: String?
    /// 当前正在读的角色片段（多角色对齐显示）；旧整段模式为整段旁白片段。
    @Published private(set) var currentSegmentText = ""
    @Published private(set) var currentRoleName = ""
    /// 角色脚本出错已回退内置规则的提示（不中断朗读），听书页展示。
    @Published private(set) var scriptFallbackMessage: String?
    /// 本章自然读完时 +1，阅读器据此续读下一章（见 ReaderView）。
    @Published private(set) var chapterFinishedToken = 0

    @Published var engineKind: TTSEngineKind = .edge {
        didSet {
            UserDefaults.standard.set(engineKind.rawValue, forKey: "tts.engine")
            // 朗读中换引擎：从当前段起用新引擎继续读。
            if speaking { restartFromCurrentParagraph(with: engineKind) }
        }
    }
    @Published var rate: Double = 0.5 {
        didSet { UserDefaults.standard.set(rate, forKey: "tts.rate"); applySettingsToEngine() }
    }
    @Published var voiceIdentifier: String? = nil {
        didSet { UserDefaults.standard.set(voiceIdentifier ?? "", forKey: "tts.voice"); applySettingsToEngine() }
    }
    @Published var edgeVoiceName: String = "zh-CN-XiaoxiaoNeural" {
        didSet { UserDefaults.standard.set(edgeVoiceName, forKey: "tts.edgeVoice"); applySettingsToEngine() }
    }
    @Published var dialogueVoiceName: String = "zh-CN-YunyangNeural" {
        didSet { UserDefaults.standard.set(dialogueVoiceName, forKey: "tts.dialogueVoice"); applySettingsToEngine() }
    }
    @Published var dialogueDistinction = true {
        didSet { UserDefaults.standard.set(dialogueDistinction, forKey: "tts.dialogueDistinction"); applySettingsToEngine() }
    }
    @Published var prefetchNext = true {
        didSet { UserDefaults.standard.set(prefetchNext, forKey: "tts.prefetchNext"); applySettingsToEngine() }
    }
    @Published var skipSilence = true {
        didSet { UserDefaults.standard.set(skipSilence, forKey: "tts.skipSilence") }
    }
    @Published var followReading = true {
        didSet { UserDefaults.standard.set(followReading, forKey: "tts.followReading") }
    }
    @Published var continuousReading = true {
        didSet { UserDefaults.standard.set(continuousReading, forKey: "tts.continuousReading") }
    }
    @Published var stopAtChapterEnd = false {
        didSet { UserDefaults.standard.set(stopAtChapterEnd, forKey: "tts.stopAtChapterEnd") }
    }
    @Published var sleepMinutes = 0 {
        didSet { UserDefaults.standard.set(sleepMinutes, forKey: "tts.sleepMinutes"); restartSleepTimerIfNeeded() }
    }
    // 多角色与预合成（大改版一期）。改动即失效已预合成的后续段，当前段播完后按新设置合成。
    @Published var multiRoleEnabled = false {
        didSet { UserDefaults.standard.set(multiRoleEnabled, forKey: "tts.multiRole"); applySettingsToEngine() }
    }
    @Published var roles: [TTSRole] = TTSRole.defaults {
        didSet {
            if let data = try? JSONEncoder().encode(roles) {
                UserDefaults.standard.set(data, forKey: "tts.roles")
            }
            applySettingsToEngine()
        }
    }
    @Published var roleScriptEnabled = false {
        didSet { UserDefaults.standard.set(roleScriptEnabled, forKey: "tts.roleScriptEnabled"); applySettingsToEngine() }
    }
    @Published var roleScript = "" {
        didSet { UserDefaults.standard.set(roleScript, forKey: "tts.roleScript"); applySettingsToEngine() }
    }
    @Published var preSynthesizeCount = 2 {
        didSet {
            let clamped = min(5, max(1, preSynthesizeCount))
            if clamped != preSynthesizeCount { preSynthesizeCount = clamped; return }
            UserDefaults.standard.set(preSynthesizeCount, forKey: "tts.preSynthesizeCount")
            applySettingsToEngine()
        }
    }
    @Published var trimSilence = true {
        didSet { UserDefaults.standard.set(trimSilence, forKey: "tts.trimSilence"); applySettingsToEngine() }
    }

    var multiRoleConfig: TTSMultiRoleConfig {
        TTSMultiRoleConfig(
            enabled: multiRoleEnabled,
            roles: roles,
            scriptEnabled: roleScriptEnabled,
            script: roleScript,
            preSynthesizeCount: preSynthesizeCount,
            trimSilence: trimSilence
        )
    }

    // MARK: - 角色表管理（听书页）

    func updateRole(_ role: TTSRole) {
        guard let index = roles.firstIndex(where: { $0.id == role.id }) else { return }
        roles[index] = role
    }

    /// 新增角色：id 由名字派生并去重，音色留空跟随对话音色，用户再在列表里选。
    func addRole(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, roles.count < 12 else { return }
        var id = "role-" + trimmed.lowercased().replacingOccurrences(of: " ", with: "-")
        var suffix = 2
        while roles.contains(where: { $0.id == id }) {
            id = "role-\(trimmed.lowercased())-\(suffix)"
            suffix += 1
        }
        roles.append(TTSRole(id: id, name: trimmed))
    }

    func removeRole(id: String) {
        guard let role = roles.first(where: { $0.id == id }), !role.isLocked else { return }
        roles.removeAll { $0.id == id }
    }

    func resetRoles() {
        roles = TTSRole.defaults
    }

    var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 续读代次：每次 start/stop 各加一，续读任务凭它判断朗读是否中途被停。
    private(set) var generation = 0

    private var queue: [(index: Int, text: String)] = []
    private var currentQueuePosition: Int?
    private var engine: (any TTSEngine)?
    private var activeKind: TTSEngineKind = .edge
    private var sleepTask: Task<Void, Never>?
    private var sleepFired = false
    private var exclusivityObserver: NSObjectProtocol?

    override init() {
        super.init()
        let defaults = UserDefaults.standard
        rate = defaults.object(forKey: "tts.rate") as? Double ?? 0.5
        let storedVoice = defaults.string(forKey: "tts.voice") ?? ""
        voiceIdentifier = storedVoice.isEmpty ? nil : storedVoice
        if let raw = defaults.string(forKey: "tts.engine"), let kind = TTSEngineKind(rawValue: raw) {
            engineKind = kind
        }
        edgeVoiceName = defaults.string(forKey: "tts.edgeVoice") ?? "zh-CN-XiaoxiaoNeural"
        dialogueVoiceName = defaults.string(forKey: "tts.dialogueVoice") ?? "zh-CN-YunyangNeural"
        dialogueDistinction = defaults.object(forKey: "tts.dialogueDistinction") as? Bool ?? true
        prefetchNext = defaults.object(forKey: "tts.prefetchNext") as? Bool ?? true
        skipSilence = defaults.object(forKey: "tts.skipSilence") as? Bool ?? true
        followReading = defaults.object(forKey: "tts.followReading") as? Bool ?? true
        continuousReading = defaults.object(forKey: "tts.continuousReading") as? Bool ?? true
        stopAtChapterEnd = defaults.object(forKey: "tts.stopAtChapterEnd") as? Bool ?? false
        sleepMinutes = defaults.integer(forKey: "tts.sleepMinutes")
        multiRoleEnabled = defaults.object(forKey: "tts.multiRole") as? Bool ?? false
        if let data = defaults.data(forKey: "tts.roles"),
           let saved = try? JSONDecoder().decode([TTSRole].self, from: data), !saved.isEmpty {
            // 兜底角色缺失（老备份/手改）时补回，保证切分永远有旁白与对话可落。
            var restored = saved
            for fallback in TTSRole.defaults where fallback.isLocked
                && !restored.contains(where: { $0.id == fallback.id }) {
                restored.append(fallback)
            }
            roles = restored
        }
        roleScriptEnabled = defaults.object(forKey: "tts.roleScriptEnabled") as? Bool ?? false
        roleScript = defaults.string(forKey: "tts.roleScript") ?? ""
        preSynthesizeCount = min(5, max(1, defaults.object(forKey: "tts.preSynthesizeCount") as? Int ?? 2))
        trimSilence = defaults.object(forKey: "tts.trimSilence") as? Bool ?? true
        exclusivityObserver = NotificationCenter.default.addObserver(
            forName: .mediaPlaybackBegan, object: nil, queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.handleOtherPlaybackBegan(notification: notification) }
        }
    }

    deinit {
        if let exclusivityObserver { NotificationCenter.default.removeObserver(exclusivityObserver) }
    }

    func start(texts: [String]) {
        start(texts: texts, startingAt: 0)
    }

    /// startingAt 是 texts[0] 在本章段落里的绝对段号，跟读高亮靠它对齐。
    func start(texts: [String], startingAt: Int) {
        let cleaned = texts.enumerated().compactMap { offset, text -> (index: Int, text: String)? in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            // 去静音：只有标点符号、没一个字母数字的段不读。
            if skipSilence, trimmed.rangeOfCharacter(from: .alphanumerics) == nil { return nil }
            return (startingAt + offset, trimmed)
        }
        guard !cleaned.isEmpty else { return }
        stop()
        queue = cleaned
        totalParagraphs = cleaned.count
        readParagraphCount = 0
        currentQueuePosition = nil
        usingFallback = false
        lastError = nil
        currentSegmentText = ""
        currentRoleName = ""
        scriptFallbackMessage = nil
        sleepFired = false
        generation += 1
        speaking = true
        paused = false
        MediaPlaybackCoordinator.postBegan(.tts)
        activateSession()
        startEngine(kind: engineKind, from: 0)
        restartSleepTimerIfNeeded()
    }

    func pause() {
        guard speaking, !paused else { return }
        engine?.pause()
        paused = true
    }

    func resume() {
        guard speaking, paused else { return }
        engine?.resume()
        paused = false
    }

    func stop() {
        generation += 1
        engine?.stop()
        engine = nil
        sleepTask?.cancel()
        sleepTask = nil
        queue = []
        currentQueuePosition = nil
        finishSpeaking()
    }

    /// 上一段 / 下一段（听书页按钮）。
    func nextParagraph() {
        guard let current = currentParagraphIndex else { return }
        jumpToParagraph(current + 1)
    }

    func previousParagraph() {
        guard let current = currentParagraphIndex else { return }
        jumpToParagraph(max(queue.first?.index ?? 0, current - 1))
    }

    func jumpToParagraph(_ absoluteIndex: Int) {
        guard speaking, let pos = queue.firstIndex(where: { $0.index == absoluteIndex }) else { return }
        engine?.stop()
        startEngine(kind: activeKind, from: pos)
    }

    /// 回落后手动重试在线语音（用当前选的在线引擎，不是只重试 Edge）。
    func retryOnlineVoice() {
        guard speaking, engineKind.isOnlineEngine else { return }
        usingFallback = false
        restartFromCurrentParagraph(with: engineKind)
    }

    private func restartFromCurrentParagraph(with kind: TTSEngineKind) {
        guard speaking, let pos = currentQueuePosition else { return }
        engine?.stop()
        usingFallback = false
        startEngine(kind: kind, from: pos)
    }

    private func startEngine(kind: TTSEngineKind, from queuePosition: Int) {
        let engine = makeEngine(kind: kind)
        activeKind = kind
        self.engine = engine
        engine.multiRoleConfig = multiRoleConfig
        engine.onParagraphStarted = { [weak self] index in self?.paragraphStarted(index) }
        engine.onSegmentStarted = { [weak self] segment in
            guard let self, self.speaking else { return }
            self.currentSegmentText = segment.text
            self.currentRoleName = segment.roleName
        }
        engine.onScriptFallback = { [weak self] message in
            self?.scriptFallbackMessage = "\(message)，已回退内置按引号分对话规则"
        }
        engine.onFinished = { [weak self] in self?.engineFinished() }
        engine.onError = { [weak self] error, index in self?.engineFailed(error, at: index) }
        engine.start(paragraphs: Array(queue.dropFirst(queuePosition)))
        // 暂停中换引擎/跳段：新引擎从暂停态起步，不直接开读。
        if paused { engine.pause() }
    }

    private func makeEngine(kind: TTSEngineKind) -> any TTSEngine {
        switch kind {
        case .edge:
            let engine = EdgeTTSEngine()
            engine.rate = rate
            engine.voiceName = edgeVoiceName
            engine.dialogueVoiceName = dialogueVoiceName
            engine.dialogueDistinction = dialogueDistinction
            engine.prefetchNext = prefetchNext
            return engine
        case .http:
            let config = TTSServiceStore.loadHttp()
            let engine = HTTPAudioTTSEngine()
            engine.rate = rate
            engine.appliesPlaybackRate = true
            engine.voice = config.voice
            engine.dialogueVoice = config.dialogueVoice
            engine.dialogueDistinction = dialogueDistinction
            engine.prefetchNext = prefetchNext
            engine.fetcher = { text, voice, _ in
                try await HttpTTSClient.fetchAudio(text: text, voice: voice, config: config)
            }
            return engine
        case .custom:
            let config = TTSServiceStore.loadCustom()
            let engine = HTTPAudioTTSEngine()
            engine.rate = rate
            engine.voice = config.voice
            engine.dialogueVoice = config.dialogueVoice
            engine.dialogueDistinction = dialogueDistinction
            engine.prefetchNext = prefetchNext
            engine.fetcher = { text, voice, rate in
                try await CustomTTSClient.fetchAudio(text: text, voice: voice, config: config, rate: rate)
            }
            return engine
        case .mimo:
            let config = TTSServiceStore.loadMiMo()
            let engine = HTTPAudioTTSEngine()
            engine.rate = rate
            engine.appliesPlaybackRate = true
            engine.voice = config.voice
            engine.dialogueVoice = config.dialogueVoice.isEmpty ? config.voice : config.dialogueVoice
            engine.dialogueDistinction = dialogueDistinction
            engine.prefetchNext = prefetchNext
            engine.fetcher = { text, voice, _ in
                try await MiMoTTSClient.fetchAudio(text: text, voice: voice, config: config)
            }
            return engine
        case .imported:
            // 选中源快照：没选/已停用时 fetcher 直接抛未配置，
            // 由 engineFailed 统一回落系统语音（在线引擎口径）。
            let source = TTSSourceStore.shared.selectedSource
            let engine = HTTPAudioTTSEngine()
            engine.rate = rate
            engine.voice = source?.primaryVoice ?? ""
            engine.dialogueVoice = source.flatMap {
                $0.dialogueVoice.isEmpty ? nil : $0.dialogueVoice
            } ?? engine.voice
            engine.dialogueDistinction = dialogueDistinction
            engine.prefetchNext = prefetchNext
            engine.fetcher = { text, voice, rate in
                guard let source else {
                    throw TTSServiceError.notConfigured("导入朗读源（尚未选择）")
                }
                return try await ImportedTTSClient.fetchAudio(
                    text: text, voice: voice, rate: rate, source: source)
            }
            return engine
        case .system:
            let engine = SystemTTSEngine()
            engine.rate = rate
            engine.voiceIdentifier = voiceIdentifier
            engine.dialogueDistinction = dialogueDistinction
            return engine
        }
    }

    /// 语速/音色等改动从下一段起生效，不打断正在读的段；
    /// 已按旧设置预合成的后续段全部失效丢弃，避免换了音色还播旧音频。
    private func applySettingsToEngine() {
        guard let engine else { return }
        engine.multiRoleConfig = multiRoleConfig
        engine.invalidatePrefetch()
        if let edge = engine as? EdgeTTSEngine {
            edge.rate = rate
            edge.voiceName = edgeVoiceName
            edge.dialogueVoiceName = dialogueVoiceName
            edge.dialogueDistinction = dialogueDistinction
            edge.prefetchNext = prefetchNext
        } else if let http = engine as? HTTPAudioTTSEngine {
            // HTTP 类共用：语速、预载、对话区分实时同步；音色与地址是创建时读的快照，
            // 换配置后从下一段起用新引擎（engineKind 不变时下次 start 生效）。
            http.rate = rate
            http.dialogueDistinction = dialogueDistinction
            http.prefetchNext = prefetchNext
        } else if let system = engine as? SystemTTSEngine {
            system.rate = rate
            system.voiceIdentifier = voiceIdentifier
            system.dialogueDistinction = dialogueDistinction
        }
    }

    private func paragraphStarted(_ index: Int) {
        guard speaking else { return }
        currentParagraphIndex = index
        if let pos = queue.firstIndex(where: { $0.index == index }) {
            currentQueuePosition = pos
            currentText = queue[pos].text
            previousText = pos > 0 ? queue[pos - 1].text : ""
            nextText = pos + 1 < queue.count ? queue[pos + 1].text : ""
            readParagraphCount = pos + 1
        }
    }

    private func engineFinished() {
        guard speaking else { return }
        if continuousReading, !stopAtChapterEnd, !sleepFired {
            // 续读：把决定权交给阅读器；它负责加载下一章并重新 start。
            chapterFinishedToken += 1
        }
        finishSpeaking()
    }

    private func engineFailed(_ error: Error, at index: Int) {
        guard speaking else { return }
        if activeKind.isOnlineEngine, !usingFallback {
            // 在线语音失败：回落系统语音，从失败段继续读。
            usingFallback = true
            lastError = "在线语音不可用，已切换系统语音"
            engine?.stop()
            if let pos = queue.firstIndex(where: { $0.index == index }) {
                startEngine(kind: .system, from: pos)
            } else {
                finishSpeaking()
            }
            return
        }
        lastError = error.localizedDescription
        stop()
    }

    private func finishSpeaking() {
        speaking = false
        paused = false
        currentText = ""
        previousText = ""
        nextText = ""
        currentSegmentText = ""
        currentRoleName = ""
        currentParagraphIndex = nil
        currentQueuePosition = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 有声书或视频开始播：听书停掉（队列清掉，下次从头 start）。
    private func handleOtherPlaybackBegan(notification: Notification) {
        guard let kind = MediaPlaybackCoordinator.kind(from: notification),
              kind != .tts, speaking else { return }
        stop()
    }

    private func restartSleepTimerIfNeeded() {
        sleepTask?.cancel()
        sleepTask = nil
        guard speaking, sleepMinutes > 0 else { return }
        let minutes = sleepMinutes
        sleepTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self.sleepTimerFired()
        }
    }

    private func sleepTimerFired() {
        sleepFired = true
        stop()
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }
}
