import Foundation

/// 导入的书源（Legado / 阅读3 JSON）。目前离线可执行的是带 `html` 的 WebView 源；
/// 纯规则源会保留在列表里，等离线规则引擎接入后再执行。
struct OfflineSource: Identifiable, Hashable {
    let bookSourceUrl: String
    let name: String
    let group: String
    let html: String
    let searchUrl: String
    let loginUrl: String

    var id: String { bookSourceUrl }
    var isWebViewSource: Bool { !html.isEmpty }

    static func == (lhs: OfflineSource, rhs: OfflineSource) -> Bool {
        lhs.bookSourceUrl == rhs.bookSourceUrl
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(bookSourceUrl)
    }
}

struct OfflineSearchBook: Identifiable, Hashable {
    let name: String
    let author: String
    let bookUrl: String
    let coverUrl: String
    let intro: String
    let kind: String
    let lastChapter: String
    let sourceID: String
    let sourceName: String

    var id: String { sourceID + "|" + bookUrl }
}

struct OfflineChapter: Identifiable, Hashable {
    let index: Int
    let title: String
    let url: String

    var id: Int { index }
}

@MainActor
final class OfflineSourceStore: ObservableObject {
    static let shared = OfflineSourceStore()

    @Published private(set) var sources: [OfflineSource] = []
    @Published private(set) var enabledIDs: Set<String> = []
    @Published private(set) var loadError: String?

    private var runtimes: [String: WebSourceRuntime] = [:]
    private let enabledKey = "offline.enabledSources"

    private init() {
        load()
    }

    var enabledSources: [OfflineSource] {
        sources.filter { enabledIDs.contains($0.id) }
    }

    var executableSources: [OfflineSource] {
        enabledSources.filter(\.isWebViewSource)
    }

    func isEnabled(_ source: OfflineSource) -> Bool {
        enabledIDs.contains(source.id)
    }

    func setEnabled(_ source: OfflineSource, enabled: Bool) {
        if enabled {
            enabledIDs.insert(source.id)
        } else {
            enabledIDs.remove(source.id)
        }
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    func reload() {
        runtimes.values.forEach { $0.dispose() }
        runtimes.removeAll()
        load()
    }

    private func load() {
        var found: [String: OfflineSource] = [:]
        for file in LocalSourcesStore.shared.files {
            let url = LocalSourcesStore.shared.fileURL(for: file)
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            for object in Self.flatten(json) {
                guard let dict = object as? [String: Any] else { continue }
                let sourceUrl = Self.string(dict["bookSourceUrl"])
                guard !sourceUrl.isEmpty else { continue }
                let source = OfflineSource(
                    bookSourceUrl: sourceUrl,
                    name: Self.string(dict["bookSourceName"]).isEmpty ? "未命名书源" : Self.string(dict["bookSourceName"]),
                    group: Self.string(dict["bookSourceGroup"]),
                    html: Self.string(dict["html"]),
                    searchUrl: Self.string(dict["searchUrl"]),
                    loginUrl: Self.string(dict["loginUrl"])
                )
                found[source.bookSourceUrl] = source
            }
        }
        sources = found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if let stored = UserDefaults.standard.array(forKey: enabledKey) as? [String] {
            enabledIDs = Set(stored)
        } else {
            enabledIDs = Set(sources.filter(\.isWebViewSource).map(\.id))
            UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
        }
        // 新导入的 WebView 源默认启用
        for source in sources where source.isWebViewSource && !enabledIDs.contains(source.id) {
            if UserDefaults.standard.array(forKey: enabledKey) == nil {
                enabledIDs.insert(source.id)
            }
        }
    }

    private static func flatten(_ json: Any) -> [Any] {
        if let array = json as? [Any] {
            return array
        }
        if let dict = json as? [String: Any] {
            if let sources = dict["sources"] as? [Any] {
                return sources
            }
            if dict["bookSourceUrl"] != nil {
                return [dict]
            }
        }
        return []
    }

    private static func string(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    // MARK: - 搜索

    func search(_ keyword: String) async -> (results: [OfflineSearchBook], errors: [String]) {
        var results: [OfflineSearchBook] = []
        var errors: [String] = []
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return ([], []) }

        for source in executableSources {
            do {
                let runtime = try await runtime(for: source)
                let value = try await runtime.call("search", [word, 1])
                for object in normalizeArray(value) {
                    if let book = makeBook(object, source: source) {
                        results.append(book)
                    }
                }
            } catch {
                errors.append("\(source.name)：\(error.localizedDescription)")
            }
        }
        return (results, errors)
    }

    func runtime(for source: OfflineSource) async throws -> WebSourceRuntime {
        if let existing = runtimes[source.id], existing.isReady {
            return existing
        }
        let runtime = try WebSourceRuntime(source: source)
        runtimes[source.id] = runtime
        try await runtime.prepare()
        return runtime
    }

    func runtime(forBook book: OfflineSearchBook) async throws -> WebSourceRuntime {
        guard let source = sources.first(where: { $0.id == book.sourceID }) else {
            throw LocalLibraryError.message("书源已不存在，请重新导入")
        }
        return try await runtime(for: source)
    }

    private func makeBook(_ value: Any, source: OfflineSource) -> OfflineSearchBook? {
        guard let dict = value as? [String: Any] else { return nil }
        let name = firstString(dict, ["name", "bookName", "title"])
        let rawURL = firstString(dict, ["bookUrl", "url", "bookurl"])
        guard !name.isEmpty, !rawURL.isEmpty else { return nil }
        let bookURL = resolve(rawURL, base: source.bookSourceUrl)
        return OfflineSearchBook(
            name: name,
            author: firstString(dict, ["author", "authorName"]),
            bookUrl: bookURL,
            coverUrl: resolve(firstString(dict, ["coverUrl", "cover", "img"]), base: source.bookSourceUrl),
            intro: firstString(dict, ["intro", "desc", "description"]),
            kind: firstString(dict, ["kind", "category", "class"]),
            lastChapter: firstString(dict, ["lastChapter", "latestChapter", "lastChapterName"]),
            sourceID: source.id,
            sourceName: source.name
        )
    }

    private func firstString(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }

    private func normalizeArray(_ value: Any?) -> [Any] {
        if let array = value as? [Any] { return array }
        if let dict = value as? [String: Any] {
            for key in ["list", "books", "data"] {
                if let array = dict[key] as? [Any] { return array }
            }
        }
        if let text = value as? String,
           let data = text.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            return normalizeArray(json)
        }
        return []
    }

    func resolve(_ raw: String, base: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        if raw.hasPrefix("//") { return "https:" + raw }
        guard let baseURL = URL(string: base) else { return raw }
        return URL(string: raw, relativeTo: baseURL)?.absoluteString ?? raw
    }
}
