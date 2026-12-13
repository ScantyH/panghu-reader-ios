import Foundation

/// 结构化诊断日志（落盘版）：与旧内存日志 `Diagnostics` 并存、互不替代，
/// 本文件不改旧日志的任何行为。调用方逐步把关键链路迁到这里后，
/// 重启不清、真机复现完可导出文本排查「卡在哪、覆盖多少、为何失败」。
///
/// 口径：
/// - 分类固定八类：LOAD / HOT / DP / LAYOUT / CARD / AUTH / LANE / PRELOAD，
///   不再随手造字符串分类，导出后可按类过滤。
/// - 每行带 ISO8601 时间戳（带时区），可选耗时 ms、覆盖 covered/total、
///   失败原因 reason；没有的字段不写，不造假数。
/// - 落盘 Application Support/PanghuReader/Diagnostics/diagnostics.log，
///   单文件上限 2MB，超限滚动为 diagnostics.1.log（只留一份旧文件，
///   总量约 4MB 封顶）；保留 7 天，过期行在启动/导出时修剪。
/// - 线程安全：所有文件操作走一条串行队列；log() 只入队不阻塞调用方
///   （零等待手感优先），export/flush 才同步等落盘完成。
/// - 隐私：调用方不得把 token/密码/带密钥的完整 URL 写进 message；
///   本类再兜底脱敏 token=/password=/k= 等键值对（见 redact）。
final class DiagnosticsLog: @unchecked Sendable {
    /// 日志分类（rawValue 即落盘标签，与旧内存日志的常用标签对齐）。
    enum Category: String, Sendable, CaseIterable {
        case load = "LOAD"
        case hot = "HOT"
        case dp = "DP"
        case layout = "LAYOUT"
        case card = "CARD"
        case auth = "AUTH"
        case lane = "LANE"
        case preload = "PRELOAD"
    }

    static let shared = DiagnosticsLog()

    /// 单文件滚动上限（字节）。
    static let maxFileBytes = 2 * 1024 * 1024
    /// 保留天数：超过的行修剪，旧滚动文件超期整删。
    static let retentionDays: TimeInterval = 7
    /// 单行 message 上限（字符），防异常长串把日志冲爆。
    private static let maxMessageLength = 1000

    /// 当前日志文件（导出/分享用；文件可能尚未创建，exportFileURL 会先建）。
    let fileURL: URL
    /// 滚动后的上一份日志文件。
    let rotatedFileURL: URL
    private let maxBytes: Int
    private let retention: TimeInterval
    private let queue = DispatchQueue(label: "panghu.diagnosticsLog.io", qos: .utility)

    /// 默认落 Application Support（系统不自动清，重启不清）；
    /// directory/maxBytes/retentionDays 仅供测试或特殊场景注入。
    init(directory: URL? = nil,
         maxBytes: Int = DiagnosticsLog.maxFileBytes,
         retentionDays: TimeInterval = DiagnosticsLog.retentionDays) {
        let base = directory ?? {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return support.appendingPathComponent(
                "PanghuReader/Diagnostics", isDirectory: true)
        }()
        self.fileURL = base.appendingPathComponent("diagnostics.log")
        self.rotatedFileURL = base.appendingPathComponent("diagnostics.1.log")
        self.maxBytes = max(16 * 1024, maxBytes)
        self.retention = max(0, retentionDays) * 24 * 60 * 60
        // 启动修剪过期行：异步做，不挡首帧；后续 log 排在它后面保序。
        queue.async { [weak self] in
            self?.pruneExpiredLocked(now: Date())
        }
    }

    // MARK: - 写入

    /// 记一条日志。ms 为耗时毫秒，covered/total 为覆盖率（如热评 12/20），
    /// reason 为失败原因短语；三者都可选、缺省不写。
    /// 例：DiagnosticsLog.shared.log(.load, "第3章上屏 种子=有", ms: 42)
    /// 例：DiagnosticsLog.shared.log(.hot, "第3章热评未齐", ms: 5010,
    ///                               covered: 12, total: 20, reason: "timeout")
    func log(_ category: Category, _ message: String,
             ms: Double? = nil, covered: Int? = nil, total: Int? = nil,
             reason: String? = nil) {
        let now = Date()
        queue.async { [weak self] in
            guard let self else { return }
            self.appendLocked(category: category, message: message, at: now,
                              ms: ms, covered: covered, total: total,
                              reason: reason)
        }
    }

    /// 带起始时刻的便捷写法：ms 由 now-startedAt 自动算，不用调用方手算。
    func log(_ category: Category, _ message: String, startedAt: Date,
             covered: Int? = nil, total: Int? = nil, reason: String? = nil) {
        log(category, message,
            ms: Date().timeIntervalSince(startedAt) * 1000,
            covered: covered, total: total, reason: reason)
    }

    /// 失败专用：reason 只写错误域+码，不写 localizedDescription
    /// （后者可能带完整 URL/密钥参数）。需要人话原因时调用方自己传
    /// reason 短语（如 "401重登失败"）走 log()。
    func failure(_ category: Category, _ message: String, error: Error,
                 ms: Double? = nil, covered: Int? = nil, total: Int? = nil) {
        let nsError = error as NSError
        log(category, message, ms: ms, covered: covered, total: total,
            reason: "\(nsError.domain)#\(nsError.code)")
    }

    // MARK: - 导出 / 清理

    /// 同步等队列排空（已入队的日志全部落盘）。导出前内部已调用，
    /// 调用方一般不用单独调；App 进后台想保日志时可调。
    func flush() {
        queue.sync {}
    }

    /// 导出全部日志文本（旧滚动文件在前、当前文件在后，时间正序）。
    /// 同步等落盘并先修剪过期行；无日志时返回空串。
    func exportText() -> String {
        queue.sync {
            pruneExpiredLocked(now: Date())
            var parts: [String] = []
            for url in [rotatedFileURL, fileURL] {
                if let text = try? String(contentsOf: url, encoding: .utf8),
                   !text.isEmpty {
                    parts.append(text)
                }
            }
            return parts.joined()
        }
    }

    /// 导出文件 URL（供分享面板/文件导出）：先等落盘、修剪过期，
    /// 文件不存在时建空文件，保证返回的 URL 可直接分享。
    func exportFileURL() -> URL {
        queue.sync {
            pruneExpiredLocked(now: Date())
            ensureDirectoryLocked()
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                try? Data().write(to: fileURL, options: .atomic)
            }
            return fileURL
        }
    }

    /// 清空全部诊断日志（设置页「清日志」用；普通缓存清理不要连带清它，
    /// 排查问题时日志比缓存值钱）。同步完成。
    func clear() {
        queue.sync {
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: rotatedFileURL)
        }
    }

    // MARK: - 队列内实现（只在 queue 上调用）

    private func ensureDirectoryLocked() {
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
    }

    private func fileSizeLocked(_ url: URL) -> Int {
        let number = (try? FileManager.default.attributesOfItem(
            atPath: url.path))?[.size] as? NSNumber
        return number?.intValue ?? 0
    }

    private func appendLocked(category: Category, message: String, at date: Date,
                              ms: Double?, covered: Int?, total: Int?,
                              reason: String?) {
        var line = "\(Self.timestamp(date)) [\(category.rawValue)] "
            + Self.sanitized(message)
        if let ms, ms.isFinite {
            line += " ms=\(Int(max(0, ms).rounded()))"
        }
        if let covered, let total, total > 0 {
            let done = min(max(0, covered), total)
            let percent = Int((Double(done) / Double(total) * 100).rounded())
            line += " coverage=\(done)/\(total)(\(percent)%)"
        }
        if let reason, !reason.isEmpty {
            line += " reason=\(Self.sanitized(reason))"
        }
        line += "\n"
        let data = Data(line.utf8)
        ensureDirectoryLocked()
        // 滚动：当前文件加上这行会超上限且非空时，先滚成 .1 再写新文件。
        let currentSize = fileSizeLocked(fileURL)
        if currentSize > 0, currentSize + data.count > maxBytes {
            try? FileManager.default.removeItem(at: rotatedFileURL)
            try? FileManager.default.moveItem(at: fileURL, to: rotatedFileURL)
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            // 文件还不存在：直接写（目录已建好）。
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// 修剪保留期外的行：旧滚动文件整份超期直接删；当前文件逐行按
    /// 行首时间戳过滤。解析不了的行保留（宁可多留，不误删排查线索）。
    private func pruneExpiredLocked(now: Date) {
        guard retention > 0 else { return }
        let cutoff = now.addingTimeInterval(-retention)
        if let modified = (try? FileManager.default.attributesOfItem(
            atPath: rotatedFileURL.path))?[.modificationDate] as? Date,
           modified < cutoff {
            try? FileManager.default.removeItem(at: rotatedFileURL)
        }
        for url in [rotatedFileURL, fileURL] {
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  !text.isEmpty else { continue }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            var kept: [Substring] = []
            var dropped = false
            for line in lines {
                if line.isEmpty { continue }
                if let stamp = line.split(separator: " ").first,
                   let date = Self.parseTimestamp(String(stamp)),
                   date < cutoff {
                    dropped = true
                    continue
                }
                kept.append(line)
            }
            if dropped {
                let rewritten = kept.isEmpty
                    ? ""
                    : kept.joined(separator: "\n") + "\n"
                try? Data(rewritten.utf8).write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - 格式化（纯函数，任意线程可调）

    /// ISO8601 带毫秒与时区，如 2026-12-13T11:25:50.123+08:00。
    /// formatter 每次新建：只在日志队列/修剪时用，频率低，
    /// 换线程安全与实现简单（ISO8601DateFormatter 本身非线程安全）。
    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone.current
        return formatter.string(from: date)
    }

    private static func parseTimestamp(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    /// 单行化 + 截长 + 脱敏：换行压成空格（保一行一条），
    /// token/password/secret/cookie/authorization/k 等键值对打码。
    private static func sanitized(_ text: String) -> String {
        var value = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        if value.count > maxMessageLength {
            value = String(value.prefix(maxMessageLength)) + "…"
        }
        let pattern = "(?i)\\b(token|password|passwd|secret|cookie|authorization|k)=[^&\\s]+"
        if let regex = try? NSRegularExpression(pattern: pattern) {
            value = regex.stringByReplacingMatches(
                in: value,
                range: NSRange(value.startIndex..., in: value),
                withTemplate: "$1=<redacted>")
        }
        return value
    }
}
