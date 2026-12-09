import Foundation
import SwiftUI

/// 弹幕解析：.ass 和 .srt 两种本地弹幕文件。
/// 书源侧目前没有任何弹幕数据（后端 reader3.js 无弹幕字段，本地书源
/// 规则里也没有弹幕项），所以这一版只吃本地文件；书源以后给弹幕
/// 地址时，VideoEpisode 加 remoteDanmakuURL 字段即可接上。
enum DanmakuEngine {
    /// 按扩展名解析；不认识的格式返回空数组。
    static func parse(data: Data, fileExtension: String) -> [DanmakuComment] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        switch fileExtension.lowercased() {
        case "ass": return parseASS(text)
        case "srt": return parseSRT(text)
        default: return []
        }
    }

    // MARK: - ASS

    /// Dialogue: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
    /// Start 形如 0:01:23.45；Text 里的 {\...} 是样式标签，先剥掉，\N 换行改空格。
    /// 颜色从 {\c&HBBGGRR&} / {\1c&HBBGGRR&} 里取（ASS 是 BGR 顺序，要倒过来）。
    private static func parseASS(_ text: String) -> [DanmakuComment] {
        var result: [DanmakuComment] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("Dialogue:") else { continue }
            let body = String(line.dropFirst("Dialogue:".count))
            // Text 里可能有逗号，只切前 9 个逗号，剩下的全是 Text。
            let parts = body.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard parts.count == 10,
                  let start = parseASSTime(String(parts[1])) else { continue }
            let style = String(parts[3]).lowercased()
            let rawText = String(parts[9])
            let colorHex = extractASSColor(from: rawText)
            let clean = cleanASSText(rawText)
            guard !clean.isEmpty else { continue }
            let position: DanmakuPosition
            if style.contains("top") { position = .top }
            else if style.contains("bottom") { position = .bottom }
            else { position = .scroll }
            result.append(DanmakuComment(
                time: start, text: clean, colorHex: colorHex, position: position))
        }
        return result.sorted { $0.time < $1.time }
    }

    /// "0:01:23.45" → 秒。
    private static func parseASSTime(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }

    private static func extractASSColor(from text: String) -> String? {
        // {\c&HBBGGRR&} 或 {\1c&HBBGGRR&}（可能混在其他标签中间）。
        let patterns = ["\\c&H", "\\1c&H"]
        for pattern in patterns {
            guard let range = text.range(of: pattern) else { continue }
            let after = text[range.upperBound...]
            let hex = after.prefix(6)
            guard hex.count == 6, hex.allSatisfy({ $0.isHexDigit }) else { continue }
            // ASS 存的是 BBGGRR，倒成 RRGGBB。
            let b = hex.prefix(2), g = hex.dropFirst(2).prefix(2), r = hex.dropFirst(4).prefix(2)
            return "\(r)\(g)\(b)".uppercased()
        }
        return nil
    }

    private static func cleanASSText(_ text: String) -> String {
        var out = text
        // 剥 {\...} 样式标签（可能多个）。
        while let start = out.range(of: "{"),
              let end = out.range(of: "}", range: start.upperBound..<out.endIndex) {
            out.removeSubrange(start.lowerBound...end.lowerBound)
        }
        return out
            .replacingOccurrences(of: "\\N", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - SRT

    /// 块：序号 / "HH:MM:SS,mmm --> HH:MM:SS,mmm" / 一或多行文字。
    private static func parseSRT(_ text: String) -> [DanmakuComment] {
        var result: [DanmakuComment] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard lines.count >= 2 else { continue }
            // 时间行是第二行（第一行是序号）；有的文件没序号，时间行就是第一行。
            let timeLine = lines[0].contains("-->") ? lines[0] : (lines.count > 1 ? lines[1] : "")
            guard timeLine.contains("-->") else { continue }
            let startText = timeLine.components(separatedBy: "-->").first ?? ""
            guard let start = parseSRTTime(startText) else { continue }
            let textLines = lines.filter { !$0.contains("-->") && Int($0) == nil }
            let joined = textLines.joined(separator: " ")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else { continue }
            result.append(DanmakuComment(time: start, text: joined))
        }
        return result.sorted { $0.time < $1.time }
    }

    /// "01:02:03,456" → 秒。
    private static func parseSRTTime(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }
}

// MARK: - 弹幕悬浮层

/// 弹幕渲染层：盖在视频画面上，不拦截手势。
/// 漂浮模式：每条从右向左飘 8 秒，分 5 条轨道；顶部/底部模式：到点
/// 出现、停留 4 秒、淡出，最多同时 3 条。
/// 位置以全局 settings.position 为准（漂浮/顶部/底部三选一）。
struct DanmakuOverlayView: View {
    let comments: [DanmakuComment]
    let currentTime: Double
    let settings: DanmakuSettings

    /// 漂浮弹幕飘过屏幕的时长（秒）。
    private static let scrollDuration: Double = 8
    /// 顶部/底部弹幕停留时长（秒）。
    private static let staticDuration: Double = 4
    private static let laneCount = 5

    @State private var activeScroll: [ActiveScrollDanmaku] = []
    @State private var lastTime: Double = 0

    private struct ActiveScrollDanmaku: Identifiable {
        let id: UUID
        let comment: DanmakuComment
        let lane: Int
        let launchedAt: Double
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if settings.enabled {
                    switch settings.position {
                    case .scroll:
                        scrollLayer(width: proxy.size.width)
                    case .top:
                        staticLayer(position: .top)
                    case .bottom:
                        staticLayer(position: .bottom)
                    }
                }
            }
            .onChange(of: currentTime) { _, newTime in
                advance(to: newTime)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - 漂浮

    @ViewBuilder
    private func scrollLayer(width: CGFloat) -> some View {
        ForEach(activeScroll) { item in
            ScrollDanmakuText(
                comment: item.comment,
                settings: settings,
                containerWidth: width,
                estimatedWidth: estimatedWidth(of: item.comment.text)
            )
            // 轨道 Y 用固定行高排（顶栏下方开始），与容器高度无关，
            // 避免横竖屏切换时轨道跳动。
            .position(x: width / 2, y: CGFloat(item.lane) * 30 + 22)
        }
    }

    private func advance(to newTime: Double) {
        // 快退/跳播：清空在飘的，从新位置重新开始。
        if newTime < lastTime - 1 {
            activeScroll = []
            lastTime = newTime
            return
        }
        // 过期的飘走。
        activeScroll.removeAll { $0.launchedAt + Self.scrollDuration < newTime }
        guard settings.enabled, settings.position == .scroll else {
            lastTime = newTime
            return
        }
        // 一次最多放 10 条：快进一大段时不把中间攒的弹幕全倒出来。
        let due = comments.filter { $0.time > lastTime && $0.time <= newTime }.prefix(10)
        for comment in due {
            guard let lane = freeLane(at: newTime) else { continue }
            activeScroll.append(ActiveScrollDanmaku(
                id: comment.id, comment: comment, lane: lane, launchedAt: newTime))
        }
        lastTime = newTime
    }

    /// 找一条轨道放新弹幕。
    /// 允许重叠：挑在飘最少的那条，均摊开；
    /// 不许重叠：同轨道上一条没飘完就不能用，5 条都忙就丢掉这条。
    private func freeLane(at time: Double) -> Int? {
        if settings.allowOverlap {
            return (0..<Self.laneCount).min { a, b in
                activeScroll.filter { $0.lane == a }.count
                    < activeScroll.filter { $0.lane == b }.count
            }
        }
        for lane in 0..<Self.laneCount {
            let busy = activeScroll.contains {
                $0.lane == lane && $0.launchedAt + Self.scrollDuration > time
            }
            if !busy { return lane }
        }
        return nil
    }

    private func estimatedWidth(of text: String) -> CGFloat {
        CGFloat(text.count) * 17 * 0.6 + 16
    }

    // MARK: - 顶部 / 底部

    @ViewBuilder
    private func staticLayer(position: DanmakuPosition) -> some View {
        let visible = comments
            .filter { $0.time <= currentTime && currentTime < $0.time + Self.staticDuration }
            .suffix(3)
        VStack(spacing: 6) {
            ForEach(Array(visible)) { comment in
                Text(comment.text)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(danmakuColor(of: comment))
                    .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.35), in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: position == .top ? .top : .bottom)
        .padding(.vertical, 16)
    }

    private func danmakuColor(of comment: DanmakuComment) -> Color {
        guard settings.useSourceColor,
              let hex = comment.colorHex,
              let color = Color(hexString: hex) else { return .white }
        return color
    }
}

/// 一条漂浮弹幕：出现时从右边缘开始，8 秒匀速飘到左边缘外。
private struct ScrollDanmakuText: View {
    let comment: DanmakuComment
    let settings: DanmakuSettings
    let containerWidth: CGFloat
    let estimatedWidth: CGFloat

    @State private var started = false

    var body: some View {
        Text(comment.text)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(danmakuColor)
            .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)
            .fixedSize()
            .offset(x: started ? -(containerWidth + estimatedWidth) / 2 : (containerWidth + estimatedWidth) / 2)
            .onAppear {
                // 下一帧再启动画，让 offset 从右侧边缘开始。
                DispatchQueue.main.async {
                    withAnimation(.linear(duration: 8)) { started = true }
                }
            }
    }

    private var danmakuColor: Color {
        guard settings.useSourceColor,
              let hex = comment.colorHex,
              let color = Color(hexString: hex) else { return .white }
        return color
    }
}

private extension Color {
    /// "#RRGGBB" → Color；格式不对返回 nil。
    init?(hexString: String) {
        let hex = hexString.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let value = UInt64(hex, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}
