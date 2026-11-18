import Foundation
import Combine

/// 轻量内存诊断日志：方便没有 Mac 的时候，用户把现场情况直接复制回来。
final class Diagnostics: ObservableObject {
    static let shared = Diagnostics()

    struct Entry: Identifiable {
        let id = UUID()
        let time: Date
        let category: String
        let message: String
    }

    @Published private(set) var entries: [Entry] = []

    private let queue = DispatchQueue(label: "panghu.diagnostics")
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private init() {}

    func record(_ category: String, _ message: String) {
        queue.async {
            let entry = Entry(time: Date(), category: category, message: String(message.prefix(400)))
            DispatchQueue.main.async {
                self.entries.append(entry)
                if self.entries.count > 300 {
                    self.entries.removeFirst(self.entries.count - 300)
                }
            }
        }
    }

    func clear() {
        DispatchQueue.main.async {
            self.entries.removeAll()
        }
    }

    func timeText(_ date: Date) -> String {
        clock.string(from: date)
    }

    var exportText: String {
        let header = "胖虎阅读诊断日志 \(Date())"
        let body = entries.map { entry in
            "\(clock.string(from: entry.time)) [\(entry.category)] \(entry.message)"
        }.joined(separator: "\n")
        return header + "\n" + body
    }
}
