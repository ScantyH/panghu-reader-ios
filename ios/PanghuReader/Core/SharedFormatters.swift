import Foundation

/// 共享的 DateFormatter：创建开销大且本身非线程安全，这里集中建一次，
/// 用一把锁串行化所有格式化调用，各处不再各自现建。
/// Diagnostics 里的 clock 是已有的实例属性（只建一次），不在此次收敛范围。
enum SharedDateFormatters {
    private static let lock = NSLock()

    private static func make(format: String, timeZone: TimeZone? = nil) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = format
        if let timeZone { formatter.timeZone = timeZone }
        return formatter
    }

    private static let fileTimestampFormatter = make(format: "yyyyMMdd-HHmmss")
    private static let exportTimestampFormatter = make(format: "yyyyMMdd-HHmm")
    private static let monthDayTimeFormatter = make(format: "MM-dd HH:mm")
    private static let hourMinuteFormatter = make(format: "HH:mm")
    private static let yesterdayHourMinuteFormatter = make(format: "昨天 HH:mm")
    private static let dayKeyUTCFormatter = make(format: "yyyy-MM-dd", timeZone: TimeZone(identifier: "UTC"))

    private static func string(_ date: Date, with formatter: DateFormatter) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }

    /// 文件名时间戳，如 20261207-103015。
    static func fileTimestamp(_ date: Date = Date()) -> String {
        string(date, with: fileTimestampFormatter)
    }

    /// 导出文件名时间戳，如 20261207-1030。
    static func exportTimestamp(_ date: Date = Date()) -> String {
        string(date, with: exportTimestampFormatter)
    }

    /// “MM-dd HH:mm”，如 12-07 10:30。
    static func monthDayTime(_ date: Date) -> String {
        string(date, with: monthDayTimeFormatter)
    }

    /// “yyyy-MM-dd”（UTC），统计按天归档的 key。
    static func dayKeyUTC(_ date: Date = Date()) -> String {
        string(date, with: dayKeyUTCFormatter)
    }

    /// 段评时间：今天 “HH:mm”，昨天 “昨天 HH:mm”，更早 “MM-dd HH:mm”。
    static func relativeDayTime(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return string(date, with: hourMinuteFormatter) }
        if calendar.isDateInYesterday(date) { return string(date, with: yesterdayHourMinuteFormatter) }
        return string(date, with: monthDayTimeFormatter)
    }
}
