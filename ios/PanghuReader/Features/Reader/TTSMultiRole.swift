import AVFoundation
import Foundation
import JavaScriptCore

/// 多角色朗读（大改版一期）：角色表、片段切分（内置规则 / 角色脚本）、
/// 片段音频拼接去静音。孤岛的角色脚本 API 文档未给，这里自定胖虎约定：
/// 脚本里定义 `function splitRoles(text) { return [{role:"narration", text:"..."}, ...]; }`，
/// role 必须是角色表里已有的 id（内置 narration/dialogue/male/female），
/// 返回片段按顺序朗读；脚本抛错、超时式异常、返回不合法时整段回退内置规则，
/// 并通过 onScriptFallback 把原因报给听书页，不中断朗读。

// MARK: - 角色表

struct TTSRole: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    /// 音色名，含义随引擎：Edge 是 zh-CN-…Neural，HTTP/自定义/MiMo 是服务音色名，
    /// 系统语音是 voice identifier。留空 = 跟随主音色（旁白）/ 对话音色（其余角色）。
    var voice: String = ""

    static let narrationID = "narration"
    static let dialogueID = "dialogue"
    static let maleID = "male"
    static let femaleID = "female"

    static let defaults: [TTSRole] = [
        TTSRole(id: narrationID, name: "旁白"),
        TTSRole(id: dialogueID, name: "对话"),
        TTSRole(id: maleID, name: "男声"),
        TTSRole(id: femaleID, name: "女声"),
    ]

    var isNarration: Bool { id == Self.narrationID }
    /// 旁白与对话是切分规则的兜底角色，不可删除。
    var isLocked: Bool { id == Self.narrationID || id == Self.dialogueID }
}

/// 一段里切出的一个角色片段。paragraphIndex 是本章绝对段号，跟读高亮靠它对齐。
struct TTSSegment: Equatable {
    var paragraphIndex: Int
    var segmentIndex: Int
    var roleID: String
    var roleName: String
    var text: String
}

/// 引擎共用的多角色配置快照，控制器在 start 与设置变更时注入。
struct TTSMultiRoleConfig: Equatable {
    var enabled = false
    var roles: [TTSRole] = TTSRole.defaults
    var scriptEnabled = false
    var script = ""
    /// 预合成后续段数（1–5），含当前段之后提前合成的段落数。
    var preSynthesizeCount = 2
    /// 片段首尾静音裁剪（拼接时）。
    var trimSilence = true

    func role(id: String) -> TTSRole? { roles.first { $0.id == id } }
    func roleName(id: String) -> String { role(id: id)?.name ?? id }
}

// MARK: - 片段切分

@MainActor
enum TTSRoleSplitter {
    /// 切一段：脚本开启且成功用脚本结果，否则内置规则。
    /// 返回 (片段, 脚本失败原因)；原因非 nil 表示已回退内置规则。
    static func split(paragraphIndex: Int, text: String, config: TTSMultiRoleConfig) -> (segments: [TTSSegment], scriptError: String?) {
        var scriptError: String?
        if config.scriptEnabled, !config.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch runScript(config.script, text: text, config: config) {
            case .success(let raw):
                return (makeSegments(paragraphIndex: paragraphIndex, raw: raw, config: config), nil)
            case .failure(let message):
                scriptError = message
            }
        }
        return (makeSegments(paragraphIndex: paragraphIndex, raw: builtinSplit(text: text, config: config), config: config), scriptError)
    }

    private static func makeSegments(paragraphIndex: Int, raw: [(roleID: String, text: String)], config: TTSMultiRoleConfig) -> [TTSSegment] {
        // 合并相邻同角色、丢纯标点片段、超长片段按句再切（防各引擎单次合成上限）。
        var merged: [(roleID: String, text: String)] = []
        for item in raw {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
            if let last = merged.last, last.roleID == item.roleID {
                merged[merged.count - 1].text += trimmed
            } else {
                merged.append((item.roleID, trimmed))
            }
        }
        if merged.isEmpty {
            merged = [(TTSRole.narrationID, textFallback(paragraphIndex: paragraphIndex, raw: raw))]
        }
        var segments: [TTSSegment] = []
        for item in merged {
            for chunk in splitLong(item.text) {
                segments.append(TTSSegment(
                    paragraphIndex: paragraphIndex,
                    segmentIndex: segments.count,
                    roleID: item.roleID,
                    roleName: config.roleName(id: item.roleID),
                    text: chunk
                ))
            }
        }
        return segments
    }

    private static func textFallback(paragraphIndex: Int, raw: [(roleID: String, text: String)]) -> String {
        let joined = raw.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "。" : joined
    }

    /// 超过 180 字的片段在句末标点处再切，角色不变。
    private static func splitLong(_ text: String, limit: Int = 180) -> [String] {
        guard text.count > limit else { return [text] }
        var chunks: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if current.count >= limit, "。！？；…".contains(ch) {
                chunks.append(current)
                current = ""
            }
        }
        if !current.isEmpty { chunks.append(current) }
        // 极端无标点长句：硬切，避免单次请求过长。
        return chunks.flatMap { chunk -> [String] in
            guard chunk.count > limit * 2 else { return [chunk] }
            var parts: [String] = []
            var rest = chunk
            while rest.count > limit {
                parts.append(String(rest.prefix(limit)))
                rest = String(rest.dropFirst(limit))
            }
            if !rest.isEmpty { parts.append(rest) }
            return parts
        }
    }

    // MARK: 内置规则（按引号分对话，上下文猜男女）

    private static let quotePairs: [Character: Character] = [
        "“": "”", "「": "」", "『": "』", "\"": "\"",
    ]
    private static let femaleCues = ["她", "姑娘", "小姐", "女子", "少女", "妈妈", "姐姐", "妹妹", "夫人", "娘子", "丫头"]
    private static let maleCues = ["他", "先生", "男子", "少年", "爸爸", "哥哥", "弟弟", "公子", "老爷", "汉子", "大叔"]

    static func builtinSplit(text: String, config: TTSMultiRoleConfig) -> [(roleID: String, text: String)] {
        // 先切成旁白/对话原始块；不成对的引号整段按旁白，不误判音色。
        var runs: [(text: String, isDialogue: Bool)] = []
        var current = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if let close = quotePairs[ch], let closeIndex = chars[(i + 1)...].firstIndex(of: close) {
                if !current.isEmpty { runs.append((current, false)); current = "" }
                runs.append((String(chars[i...closeIndex]), true))
                i = closeIndex + 1
            } else {
                current.append(ch)
                i += 1
            }
        }
        if !current.isEmpty { runs.append((current, false)) }

        return runs.enumerated().map { index, run in
            guard run.isDialogue else { return (TTSRole.narrationID, run.text) }
            let before = index > 0 ? String(runs[index - 1].text.suffix(30)) : ""
            let after = index + 1 < runs.count ? String(runs[index + 1].text.prefix(20)) : ""
            return (dialogueRole(before: before, after: after, config: config), run.text)
        }
    }

    /// 上下文里离引号最近的男女线索决定音色；没有线索或角色表缺该角色时用对话角色。
    private static func dialogueRole(before: String, after: String, config: TTSMultiRoleConfig) -> String {
        func nearest(_ cues: [String]) -> Int? {
            var best: Int?
            for cue in cues {
                if let range = before.range(of: cue, options: .backwards) {
                    let distance = before.distance(from: range.lowerBound, to: before.endIndex)
                    best = min(best ?? .max, distance)
                }
                if let range = after.range(of: cue) {
                    let distance = after.distance(from: after.startIndex, to: range.lowerBound) + 1
                    best = min(best ?? .max, distance)
                }
            }
            return best
        }
        let female = nearest(femaleCues)
        let male = nearest(maleCues)
        if let female, male == nil || female < male!, config.role(id: TTSRole.femaleID) != nil {
            return TTSRole.femaleID
        }
        if male != nil, config.role(id: TTSRole.maleID) != nil {
            return TTSRole.maleID
        }
        return TTSRole.dialogueID
    }

    // MARK: 角色脚本（JavaScriptCore，自定约定见文件头）

    private final class ScriptErrorBox { var message: String? }
    private static var cachedScript: String?
    private static var cachedContext: JSContext?
    private static var cachedFunction: JSValue?
    private static let errorBox = ScriptErrorBox()

    enum ScriptResult {
        case success([(roleID: String, text: String)])
        case failure(String)
    }

    static func runScript(_ script: String, text: String, config: TTSMultiRoleConfig) -> ScriptResult {
        guard script.count <= 20_000 else { return .failure("角色脚本过长（上限 20000 字）") }
        if cachedScript != script || cachedContext == nil {
            let context = JSContext()
            errorBox.message = nil
            let box = errorBox
            context?.exceptionHandler = { _, exception in
                box.message = exception?.toString() ?? "脚本异常"
            }
            context?.evaluateScript(script)
            if let message = errorBox.message {
                cachedScript = nil; cachedContext = nil; cachedFunction = nil
                return .failure("角色脚本出错：\(message)")
            }
            guard let function = context?.objectForKeyedSubscript("splitRoles"),
                  !function.isUndefined, !function.isNull else {
                cachedScript = nil; cachedContext = nil; cachedFunction = nil
                return .failure("角色脚本未定义 splitRoles(text) 函数")
            }
            cachedScript = script
            cachedContext = context
            cachedFunction = function
        }
        errorBox.message = nil
        guard let result = cachedFunction?.call(withArguments: [text]) else {
            return .failure("角色脚本无返回值")
        }
        if let message = errorBox.message {
            return .failure("角色脚本出错：\(message)")
        }
        guard result.isArray, let array = result.toArray() else {
            return .failure("角色脚本须返回 [{role, text}] 数组")
        }
        guard !array.isEmpty, array.count <= 64 else {
            return .failure("角色脚本返回片段数不合法（1–64）")
        }
        var raw: [(roleID: String, text: String)] = []
        var totalChars = 0
        for item in array {
            guard let dict = item as? [String: Any],
                  let role = dict["role"] as? String,
                  let segmentText = dict["text"] as? String,
                  !segmentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure("角色脚本片段须含非空 role 与 text")
            }
            guard config.role(id: role) != nil else {
                return .failure("角色脚本用了角色表里没有的角色：\(role)")
            }
            totalChars += segmentText.count
            raw.append((role, segmentText))
        }
        guard totalChars <= text.count * 2 + 100 else {
            return .failure("角色脚本返回文本过长")
        }
        return .success(raw)
    }

    /// 听书页脚本编辑器「测试」用：拿样例段跑一遍，成功返回片段预览。
    static func testScript(_ script: String, sample: String, config: TTSMultiRoleConfig) -> ScriptResult {
        runScript(script, text: sample, config: config)
    }

    static let exampleScript = """
    // 约定：定义 splitRoles(text)，返回 [{role, text}] 数组。
    // role 只能用角色表里的 id：narration / dialogue / male / female（及你新增的角色）。
    // 脚本出错时自动回退内置按引号分对话规则，不中断朗读。
    function splitRoles(text) {
      var parts = [];
      var re = /“[^”]*”/g;
      var last = 0, m;
      while ((m = re.exec(text)) !== null) {
        if (m.index > last) parts.push({role: "narration", text: text.slice(last, m.index)});
        parts.push({role: "dialogue", text: m[0]});
        last = m.index + m[0].length;
      }
      if (last < text.length) parts.push({role: "narration", text: text.slice(last)});
      return parts.length ? parts : [{role: "narration", text: text}];
    }
    """
}

// MARK: - 片段拼接去静音

/// 把一段的多个片段音频解码、裁首尾静音、拼成一个 WAV，并给出每片段起始秒数
/// （跟读片段高亮靠它对齐）。任一片段解码失败返回 nil，调用方改顺序播放原音频。
enum TTSAudioStitcher {
    private static let sampleRate = 24_000.0
    private static let silenceThreshold: Float = 0.008
    private static let keepPaddingFrames = 720 // 30ms，避免裁掉字头字尾

    static func stitch(datas: [Data], trimSilence: Bool) -> (data: Data, segmentStartTimes: [Double])? {
        guard datas.count > 1 else { return nil }
        var allFrames: [Float] = []
        var startTimes: [Double] = []
        for data in datas {
            guard var frames = decodeMonoFloat(data) else { return nil }
            if trimSilence { frames = trimmed(frames) }
            if frames.isEmpty { continue }
            startTimes.append(Double(allFrames.count) / sampleRate)
            allFrames.append(contentsOf: frames)
            guard allFrames.count <= Int(sampleRate) * 600 else { return nil }
        }
        guard !allFrames.isEmpty, startTimes.count == datas.count else { return nil }
        guard let wav = writeWAV(frames: allFrames) else { return nil }
        return (wav, startTimes)
    }

    private static func trimmed(_ frames: [Float]) -> [Float] {
        guard let first = frames.firstIndex(where: { abs($0) > silenceThreshold }),
              let last = frames.lastIndex(where: { abs($0) > silenceThreshold }) else {
            return []
        }
        let start = max(0, first - keepPaddingFrames)
        let end = min(frames.count, last + 1 + keepPaddingFrames)
        return Array(frames[start..<end])
    }

    private static func decodeMonoFloat(_ data: Data) -> [Float]? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tts-segment-\(UUID().uuidString).audio")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try data.write(to: url)
            let file = try AVAudioFile(forReading: url)
            let sourceFormat = file.processingFormat
            guard file.length > 0, file.length <= Int64(sampleRate) * 600,
                  let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat,
                                                       frameCapacity: AVAudioFrameCount(file.length)) else {
                return nil
            }
            try file.read(into: sourceBuffer)
            guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                   sampleRate: sampleRate,
                                                   channels: 1,
                                                   interleaved: false) else { return nil }
            if sourceFormat.sampleRate == sampleRate, sourceFormat.channelCount == 1,
               let channel = sourceBuffer.floatChannelData {
                return Array(UnsafeBufferPointer(start: channel[0], count: Int(sourceBuffer.frameLength)))
            }
            guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else { return nil }
            let ratio = sampleRate / sourceFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(sourceBuffer.frameLength) * ratio) + 1024
            guard let targetBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                return nil
            }
            var supplied = false
            var conversionError: NSError?
            let status = converter.convert(to: targetBuffer, error: &conversionError) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return sourceBuffer
            }
            guard status != .error, conversionError == nil,
                  let channel = targetBuffer.floatChannelData, targetBuffer.frameLength > 0 else {
                return nil
            }
            return Array(UnsafeBufferPointer(start: channel[0], count: Int(targetBuffer.frameLength)))
        } catch {
            return nil
        }
    }

    private static func writeWAV(frames: [Float]) -> Data? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tts-stitched-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            do {
                let file = try AVAudioFile(forWriting: url, settings: settings)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(frames.count)),
                      let channel = buffer.floatChannelData else { return nil }
                buffer.frameLength = AVAudioFrameCount(frames.count)
                frames.withUnsafeBufferPointer { source in
                    if let base = source.baseAddress {
                        channel[0].update(from: base, count: frames.count)
                    }
                }
                try file.write(from: buffer)
            } // file 在此释放落盘，再读回，避免读到未 flush 的截断 WAV
            return try Data(contentsOf: url)
        } catch {
            return nil
        }
    }
}
