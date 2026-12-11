import Foundation

/// 六期 有声字幕：一句字幕（秒）+ 解析器 + 离线侧车模型。
/// 来源优先级（播放器执行）：内嵌（音色变体 > 集级）→ 离线侧车 →
/// subtitleURL 拉取（只进内存）。无字幕显封面，不造假句。

struct AudioSubtitleCue: Identifiable, Codable, Hashable {
    var start: Double
    var end: Double
    var text: String

    var id: String { "\(start)|\(end)|\(text)" }

    init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case start, startTime, begin, from, time
        case end, endTime, to
        case text, content, line, subtitle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        start = Self.flexTime(container, [.start, .startTime, .begin, .from, .time]) ?? 0
        end = Self.flexTime(container, [.end, .endTime, .to]) ?? 0
        text = Self.flexString(container, [.text, .content, .line, .subtitle]) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
        try container.encode(text, forKey: .text)
    }

    private static func flexTime(
        _ container: KeyedDecodingContainer<CodingKeys>, _ keys: [CodingKeys]
    ) -> Double? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Double.self, forKey: key),
               let value {
                return value
            }
            if let value = try? container.decodeIfPresent(String.self, forKey: key),
               let value, let parsed = AudioSubtitleParser.parseTimeValue(value) {
                return parsed
            }
        }
        return nil
    }

    private static func flexString(
        _ container: KeyedDecodingContainer<CodingKeys>, _ keys: [CodingKeys]
    ) -> String? {
        for key in keys {
            if let value = try? container.decodeIfPresent(String.self, forKey: key),
               let value, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

/// 离线侧车文件内容：字幕 + 音色元数据（按音色隔离，文件名带音色哈希）。
struct AudioSubtitleSidecar: Codable {
    var episodeID: String
    var voiceID: String?
    var voiceName: String?
    var cues: [AudioSubtitleCue]
    var savedAt: Double
}

enum AudioSubtitleParser {
    /// 数组形态：[{start,end,text}]，字段别名/字符串数字容错
    /// （走 AudioSubtitleCue 的 Codable 别名解析），坏条目跳过。
    static func parseArray(_ value: Any) -> [AudioSubtitleCue] {
        guard let array = value as? [Any] else { return [] }
        var cues: [AudioSubtitleCue] = []
        for item in array {
            guard let dict = item as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: dict),
                  let cue = try? JSONDecoder().decode(
                    AudioSubtitleCue.self, from: data) else {
                continue
            }
            cues.append(cue)
        }
        return normalize(cues)
    }

    /// 文本形态自动识别：WebVTT / SRT / LRC。
    static func parseText(_ text: String) -> [AudioSubtitleCue] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("WEBVTT") {
            return parseWebVTT(text)
        }
        if text.contains("-->") {
            return parseSRT(text)
        }
        return parseLRC(text)
    }

    /// 排序 + 去重 + 修 end：end<=start 时给 start+2（LRC 在解析期
    /// 已按下一句定 end，这里只兜底），空文本/负时间丢弃。
    static func normalize(_ cues: [AudioSubtitleCue]) -> [AudioSubtitleCue] {
        var seen = Set<String>()
        var result: [AudioSubtitleCue] = []
        for cue in cues.sorted(by: {
            $0.start != $1.start ? $0.start < $1.start : $0.end < $1.end
        }) {
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, cue.start.isFinite, cue.start >= 0 else { continue }
            var fixed = cue
            fixed.text = text
            if !fixed.end.isFinite || fixed.end <= fixed.start {
                fixed.end = fixed.start + 2
            }
            let key = "\(fixed.start)|\(fixed.end)|\(fixed.text)"
            if seen.insert(key).inserted {
                result.append(fixed)
            }
        }
        return result
    }

    /// 当前句下标（二分）：start<=time<end 的那句；间隙/越界返回 nil。
    static func currentIndex(cues: [AudioSubtitleCue], time: Double) -> Int? {
        guard !cues.isEmpty, time >= 0 else { return nil }
        var low = 0
        var high = cues.count - 1
        var candidate: Int?
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].start <= time {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard let candidate, time < cues[candidate].end else { return nil }
        return candidate
    }

    /// 时间值：纯秒数字符串 "12.5" / 时间戳 "01:02.500" / "00:01:02,500"。
    static func parseTimeValue(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(text) { return seconds }
        return parseTimestamp(text)
    }

    /// "mm:ss.mmm" / "hh:mm:ss,mmm" / "mm:ss" → 秒。
    static func parseTimestamp(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = text.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            guard let value = Double(String(part)), value >= 0 else { return nil }
            if index < parts.count - 1 {
                total = total * 60 + value
            } else {
                total += value
            }
        }
        return total
    }

    // MARK: LRC

    /// LRC：多时间标签行 [00:01.00][00:05.00]歌词、[offset:±毫秒]。
    /// offset 口径：正数 = 字幕提前（实际时间 = 标签时间 - offset/1000）。
    /// end = 下一句 start，末句 +4 秒。
    static func parseLRC(_ text: String) -> [AudioSubtitleCue] {
        var offsetMilliseconds = 0.0
        var entries: [(start: Double, text: String)] = []
        let tagPattern = try? NSRegularExpression(
            pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#)
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("[offset:") {
                let inner = line.dropFirst("[offset:".count)
                    .prefix(while: { $0 != "]" })
                offsetMilliseconds = Double(String(inner)) ?? 0
                continue
            }
            guard let tagPattern else { continue }
            let range = NSRange(line.startIndex..., in: line)
            let matches = tagPattern.matches(in: line, range: range)
            guard !matches.isEmpty else { continue }
            var lyric = line
            for match in matches.reversed() {
                if let matchRange = Range(match.range, in: line) {
                    lyric.removeSubrange(matchRange)
                }
            }
            lyric = lyric.trimmingCharacters(in: .whitespaces)
            guard !lyric.isEmpty else { continue }
            for match in matches {
                func group(_ index: Int) -> Double {
                    guard match.range(at: index).location != NSNotFound,
                          let range = Range(match.range(at: index), in: line) else {
                        return 0
                    }
                    return Double(String(line[range])) ?? 0
                }
                var fraction = group(3)
                if match.range(at: 3).length == 1 { fraction /= 10 }
                if match.range(at: 3).length == 2 { fraction /= 100 }
                if match.range(at: 3).length == 3 { fraction /= 1000 }
                let start = group(1) * 60 + group(2) + fraction
                entries.append((start: start, text: lyric))
            }
        }
        let shift = offsetMilliseconds / 1000
        let sorted = entries
            .map { (start: max(0, $0.start - shift), text: $0.text) }
            .sorted { $0.start < $1.start }
        var cues: [AudioSubtitleCue] = []
        for (index, entry) in sorted.enumerated() {
            let end = index + 1 < sorted.count
                ? sorted[index + 1].start : entry.start + 4
            cues.append(AudioSubtitleCue(
                start: entry.start, end: max(end, entry.start + 0.5),
                text: entry.text))
        }
        return normalize(cues)
    }

    // MARK: SRT / WebVTT

    static func parseSRT(_ text: String) -> [AudioSubtitleCue] {
        parseTimedBlocks(text, isVTT: false)
    }

    static func parseWebVTT(_ text: String) -> [AudioSubtitleCue] {
        parseTimedBlocks(text, isVTT: true)
    }

    /// SRT/WebVTT 共用块解析：空行分块，找含 --> 的行定时间，
    /// 其余行拼文本（去序号行/ cue id / NOTE/STYLE 块 / HTML 标签）。
    private static func parseTimedBlocks(_ text: String, isVTT: Bool) -> [AudioSubtitleCue] {
        var cues: [AudioSubtitleCue] = []
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard let first = lines.first else { continue }
            if isVTT, first.hasPrefix("WEBVTT") || first.hasPrefix("NOTE")
                || first.hasPrefix("STYLE") || first.hasPrefix("REGION") {
                continue
            }
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else {
                continue
            }
            let timeLine = lines[timeIndex]
            let sides = timeLine.components(separatedBy: "-->")
            guard sides.count == 2,
                  let start = parseTimestamp(
                    sides[0].trimmingCharacters(in: .whitespaces)),
                  let endToken = sides[1]
                    .trimmingCharacters(in: .whitespaces)
                    .split(separator: " ").first,
                  let end = parseTimestamp(String(endToken)) else {
                continue
            }
            let body = lines[(timeIndex + 1)...]
                .map(stripTags)
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            guard !body.isEmpty else { continue }
            cues.append(AudioSubtitleCue(start: start, end: end, text: body))
        }
        return normalize(cues)
    }

    private static func stripTags(_ text: String) -> String {
        var result = text
        if let regex = try? NSRegularExpression(pattern: #"<[^>]+>"#) {
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: "")
        }
        return result
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespaces)
    }
}
