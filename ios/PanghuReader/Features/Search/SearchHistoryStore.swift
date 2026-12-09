import Foundation

/// 搜索历史（1.9.97，第 14 条）：后端搜索与本地搜索共用同一份
/// （同一套 App、不分模式），UserDefaults 存最近关键词，换行分隔，最多 10 条。
enum SearchHistoryStore {
    static let maxCount = 10

    static func history(from raw: String) -> [String] {
        raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    static func record(_ keyword: String, raw: inout String) {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        var list = history(from: raw).filter { $0 != word }
        list.insert(word, at: 0)
        raw = Array(list.prefix(maxCount)).joined(separator: "\n")
    }

    static func clear(raw: inout String) {
        raw = ""
    }
}
