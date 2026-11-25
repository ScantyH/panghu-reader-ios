import Foundation
import CryptoKit

/// 本地章节缓存：服务端缓存负责“书源不必重抓”，这里负责“断网也能继续读”。
/// 只缓存已经读过的章节，避免无谓占空间。
enum ReaderCache {
    private static let folderName = "ReaderCache"

    private static var root: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    private static func hash(_ parts: [String]) -> String {
        let joined = parts.joined(separator: "|")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func file(_ parts: [String]) -> URL {
        root.appendingPathComponent(hash(parts) + ".json")
    }

    private static func ensureFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    static func saveChapter(bookUrl: String, index: Int, title: String, text: String) {
        ensureFolder()
        let payload: [String: String] = ["bookUrl": bookUrl, "title": title, "text": text]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: file([bookUrl, "chapter", String(index)]), options: .atomic)
        pruneIfNeeded()
    }

    static func loadChapter(bookUrl: String, index: Int) -> (title: String, text: String)? {
        let target = file([bookUrl, "chapter", String(index)])
        guard let data = try? Data(contentsOf: target),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let text = object["text"], !text.isEmpty else { return nil }
        return (object["title"] ?? "", text)
    }

    static func saveDP(bookUrl: String, index: Int, markers: [DpMarker], cards: [DpCard]) {
        ensureFolder()
        let payload: [String: Any] = [
            "bookUrl": bookUrl,
            "markers": markers.map { ["paragraph": $0.paragraph, "count": $0.count] },
            "cards": cards.map { ["paragraph": $0.paragraph, "src": $0.src, "alt": $0.alt] },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: file([bookUrl, "dp", String(index)]), options: .atomic)
        pruneIfNeeded()
    }

    static func loadDP(bookUrl: String, index: Int) -> (markers: [DpMarker], cards: [DpCard])? {
        let target = file([bookUrl, "dp", String(index)])
        guard let data = try? Data(contentsOf: target) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let markerData = try? JSONSerialization.data(withJSONObject: object["markers"] ?? [])
        let cardData = try? JSONSerialization.data(withJSONObject: object["cards"] ?? [])
        let markers = markerData.flatMap { try? JSONDecoder().decode([DpMarker].self, from: $0) } ?? []
        let cards = cardData.flatMap { try? JSONDecoder().decode([DpCard].self, from: $0) } ?? []
        return (markers, cards)
    }

    private struct DiscussionsPayload: Codable {
        let bookUrl: String
        let discussions: [ParagraphDiscussion]
    }

    /// 段评/神评论/本章说内容也落本机缓存：读过一次后，回上一章本章说不用再等网络。
    static func saveDiscussions(bookUrl: String, index: Int, discussions: [ParagraphDiscussion]) {
        ensureFolder()
        let payload = DiscussionsPayload(bookUrl: bookUrl, discussions: discussions)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: file([bookUrl, "comments", String(index)]), options: .atomic)
        pruneIfNeeded()
    }

    static func loadDiscussions(bookUrl: String, index: Int) -> [ParagraphDiscussion]? {
        let target = file([bookUrl, "comments", String(index)])
        guard let data = try? Data(contentsOf: target),
              let payload = try? JSONDecoder().decode(DiscussionsPayload.self, from: data) else { return nil }
        return payload.discussions
    }

    /// 只清除这本书的本机缓存；没有 bookUrl 的旧缓存无法归属，会保留。
    static func clear(bookUrl: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        // 旧版本缓存没有 bookUrl；用目录里的章节标题认领旧正文缓存。
        let tocTitles: Set<String> = {
            guard let data = try? Data(contentsOf: file([bookUrl, "toc"])),
                  let list = try? JSONDecoder().decode([Chapter].self, from: data) else { return [] }
            return Set(list.map { $0.title })
        }()
        for url in names {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let owner = object["bookUrl"] as? String
            let title = object["title"] as? String
            if owner == bookUrl || (owner == nil && title != nil && tocTitles.contains(title!)) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static func saveTOC(bookUrl: String, chapters: [Chapter]) {
        ensureFolder()
        let list = chapters.map { chapter -> [String: Any] in
            [
                "index": chapter.index,
                "title": chapter.title,
                "url": chapter.url,
                "isVolume": chapter.isVolume,
                "tag": chapter.tag,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: list) else { return }
        try? data.write(to: file([bookUrl, "toc"]), options: .atomic)
    }

    static func loadTOC(bookUrl: String) -> [Chapter]? {
        let target = file([bookUrl, "toc"])
        guard let data = try? Data(contentsOf: target) else { return nil }
        return try? JSONDecoder().decode([Chapter].self, from: data)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: root)
    }

    /// 本机已缓存正文的章节数，按 bookUrl 汇总。
    /// 只统计带正文的章节文件；段评、目录等附属文件不算。
    static func chapterCounts() -> [String: Int] {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var counts: [String: Int] = [:]
        for url in names {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let owner = object["bookUrl"] as? String,
                  object["text"] is String else { continue }
            counts[owner, default: 0] += 1
        }
        return counts
    }

    /// 缓存目录最多保留 400 个文件，超出按修改时间删最旧的。
    private static func pruneIfNeeded() {
        guard let names = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), names.count > 400 else { return }

        let sorted = names.sorted { left, right in
            let leftDate = (try? left.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rightDate = (try? right.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return leftDate < rightDate
        }
        for url in sorted.prefix(names.count - 400) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
