import Foundation

/// 导入的书源（Legado / 阅读3 JSON）。两种执行方式：
/// - 带 `html`：WebView 源，在 App 内离屏 WKWebView 里跑书源 JS
/// - 只有 `searchUrl`/规则：规则源，在 WKWebView 里跑 rules-engine.js（CSS/XPath/JSON/正则/JS）
struct OfflineSource: Identifiable, Hashable {
    let bookSourceUrl: String
    let name: String
    let group: String
    let html: String
    let searchUrl: String
    let loginUrl: String
    let rawJSON: String
    let rewrites: [String]
    let fileID: String
    let fileName: String

    var id: String { bookSourceUrl }
    var isWebViewSource: Bool { !html.isEmpty }
    var isRuleSource: Bool { html.isEmpty && !searchUrl.isEmpty }
    var isExecutable: Bool { isWebViewSource || isRuleSource }

    var mediaType: Int {
        guard let data = rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
        if let number = dict["bookSourceType"] as? NSNumber { return number.intValue }
        if let text = dict["bookSourceType"] as? String { return Int(text) ?? 0 }
        return 0
    }

    /// 与后端 reader3 完全一致的“需要密钥”判定（本地独立执行，不请求服务端）：
    /// requiresKey = source._keyRequired === true
    ///   || /pyqdGetKey|qdEnsureKey|source/check|source/hotfix/i.test(source.html)
    var requiresKey: Bool {
        if rawJSON.contains("_keyRequired") {
            if let data = rawJSON.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let flag = dict["_keyRequired"] as? Bool, flag { return true }
                if let number = dict["_keyRequired"] as? NSNumber, number.boolValue { return true }
                if let text = dict["_keyRequired"] as? String,
                   text.lowercased() == "true" || text == "1" { return true }
            }
        }
        guard !html.isEmpty else { return false }
        return html.range(
            of: "pyqdGetKey|qdEnsureKey|source/check|source/hotfix",
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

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
    let tocUrl: String
    let coverUrl: String
    let intro: String
    let kind: String
    let lastChapter: String
    let sourceID: String
    let sourceName: String
    let referer: String
    let mediaType: Int

    var id: String { sourceID + "|" + bookUrl }

    init(name: String, author: String, bookUrl: String, tocUrl: String, coverUrl: String,
         intro: String, kind: String, lastChapter: String, sourceID: String,
         sourceName: String, referer: String, mediaType: Int = 0) {
        self.name = name
        self.author = author
        self.bookUrl = bookUrl
        self.tocUrl = tocUrl
        self.coverUrl = coverUrl
        self.intro = intro
        self.kind = kind
        self.lastChapter = lastChapter
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.referer = referer
        self.mediaType = mediaType
    }
}

struct OfflineChapter: Identifiable, Hashable {
    let index: Int
    let title: String
    let url: String

    var id: Int { index }
}

@MainActor
protocol OfflineBookRuntime: AnyObject {
    var isReady: Bool { get }
    func prepare() async throws
    func search(_ keyword: String, page: Int) async throws -> [Any]
    func info(_ bookUrl: String) async throws -> Any?
    func chapters(tocUrl: String) async throws -> [OfflineChapter]
    func content(chapterUrl: String) async throws -> String
    /// 1.9.154 孤岛直拉：调用书源 JS 里的 qget() 带签名直连评论接口，
    /// 返回响应文本；书源没有 qget 时返回 nil，调用方回退后端。
    func qget(_ url: String) async throws -> String?
    func dispose()
}

@MainActor
final class OfflineSourceStore: ObservableObject {
    static let shared = OfflineSourceStore()

    @Published private(set) var sources: [OfflineSource] = []
    @Published private(set) var enabledIDs: Set<String> = []
    @Published private(set) var invalidIDs: Set<String> = []

    private var runtimes: [String: any OfflineBookRuntime] = [:]
    private var searchTask: Task<Void, Never>?
    private let enabledKey = "offline.enabledSources"
    private let healthKey = "offline.sourceHealth"
    private let orderKey = "offline.sourceOrder"
    private let invalidKey = "offline.invalidSources"

    private struct Health: Codable {
        var ok = 0
        var fail = 0
        var lastOk: Double = 0
        var lastFail: Double = 0
    }

    private init() {
        invalidIDs = Set(UserDefaults.standard.stringArray(forKey: invalidKey) ?? [])
        load()
    }

    var enabledSources: [OfflineSource] {
        sources.filter { enabledIDs.contains($0.id) }
    }

    var executableSources: [OfflineSource] {
        enabledSources.filter(\.isExecutable)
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

    func enableAllExecutable() {
        for source in sources where source.isExecutable {
            enabledIDs.insert(source.id)
        }
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    func enable(urls: [String]) {
        let valid = Set(sources.map(\.id))
        for url in urls where valid.contains(url) {
            enabledIDs.insert(url)
        }
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    func resetRuntime(_ sourceID: String) {
        if let runtime = runtimes.removeValue(forKey: sourceID) {
            runtime.dispose()
        }
    }

    func reload() {
        runtimes.values.forEach { $0.dispose() }
        runtimes.removeAll()
        load()
        let ids = Set(sources.map(\.id))
        invalidIDs = invalidIDs.filter { ids.contains($0) }
        UserDefaults.standard.set(Array(invalidIDs), forKey: invalidKey)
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
                let raw = (try? JSONSerialization.data(withJSONObject: dict))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let runtime = dict["_runtime"] as? [String: Any]
                let rewriteList = (runtime?["rewrites"] as? [[String: Any]] ?? []).compactMap { item -> String? in
                    let from = Self.string(item["from"])
                    let to = Self.string(item["to"])
                    return from.isEmpty || to.isEmpty ? nil : "\(from)=>\(to)"
                }
                let source = OfflineSource(
                    bookSourceUrl: sourceUrl,
                    name: Self.string(dict["bookSourceName"]).isEmpty ? "未命名书源" : Self.string(dict["bookSourceName"]),
                    group: Self.string(dict["bookSourceGroup"]),
                    html: Self.string(dict["html"]),
                    searchUrl: Self.string(dict["searchUrl"]),
                    loginUrl: Self.string(dict["loginUrl"]),
                    rawJSON: raw,
                    rewrites: rewriteList,
                    fileID: file.id,
                    fileName: file.name
                )
                found[source.bookSourceUrl] = source
            }
        }
        sources = found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if let stored = UserDefaults.standard.array(forKey: enabledKey) as? [String] {
            enabledIDs = Set(stored)
        } else {
            enabledIDs = Set(sources.filter(\.isExecutable).map(\.id))
        }
        // 老版本可能留下空的 enabledIDs；有可执行书源时至少恢复全部，避免搜索永远 0 结果。
        if enabledIDs.isEmpty {
            enabledIDs = Set(sources.filter(\.isExecutable).map(\.id))
        }
        // 新导入的书源自动启用；用户手动关掉的不会被重新打开
        let seenKey = "offline.seenSources"
        var seen = Set(UserDefaults.standard.array(forKey: seenKey) as? [String] ?? [])
        for source in sources where source.isExecutable && !seen.contains(source.id) {
            enabledIDs.insert(source.id)
            seen.insert(source.id)
        }
        UserDefaults.standard.set(Array(seen), forKey: seenKey)
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
    }

    private static func flatten(_ json: Any) -> [Any] {
        if let array = json as? [Any] { return array }
        if let dict = json as? [String: Any] {
            if let sources = dict["sources"] as? [Any] { return sources }
            if dict["bookSourceUrl"] != nil { return [dict] }
        }
        return []
    }

    static func string(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    // MARK: - 搜索

    private struct SearchOutcome {
        let source: OfflineSource
        let books: [OfflineSearchBook]
        let error: String?
    }

    /// 并行搜索：最多 concurrency 个书源同时跑，谁先出结果谁先回调。
    func searchStreaming(
        _ keyword: String,
        group: String? = nil,
        sourceID: String? = nil,
        sourceIDs: [String] = [],
        concurrency: Int = 8,
        timeoutSeconds: Double = 30,
        onBooks: @escaping ([OfflineSearchBook]) -> Void,
        onError: @escaping (String) -> Void,
        onEnd: @escaping () -> Void
    ) {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let sources = executableSources.filter { source in
            // 需要密钥但没填的源直接跳过，不阻塞其它源。
            if source.requiresKey, OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
                return false
            }
            if !sourceIDs.isEmpty {
                return sourceIDs.contains(source.bookSourceUrl)
            }
            if let sourceID, !sourceID.isEmpty {
                return source.bookSourceUrl == sourceID
            }
            guard let group, !group.isEmpty else { return true }
            if group == "__none__" { return source.group.isEmpty }
            return source.group == group
        }
        guard !word.isEmpty else {
            onEnd()
            return
        }
        let ordered = sources.sorted { healthScore($0) > healthScore($1) }
        guard !ordered.isEmpty else {
            // 和后端一致：需要密钥又没填的源不弹窗打断搜索，只在真的搜不了时提示一次。
            if executableSources.contains(where: {
                $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
            }) {
                onError("选中的书源需要密钥，已自动跳过；到「书源管理」填写密钥后即可搜索")
            } else {
                onError("没有已启用的可执行书源，请到「书源与订阅」启用书源")
            }
            onEnd()
            return
        }
        // 与后端 SSE 一致：没有显式范围时最多 300 个源；显式批次/分组/书源时不截断。
        let explicitScope = !sourceIDs.isEmpty || !(sourceID ?? "").isEmpty || !(group ?? "").isEmpty
        let limited = explicitScope ? ordered : Array(ordered.prefix(300))
        searchTask?.cancel()
        searchTask = Task { @MainActor in
            await withTaskGroup(of: SearchOutcome.self) { group in
                var next = 0
                let workers = max(1, min(concurrency, limited.count))
                for _ in 0..<workers {
                    let source = limited[next]
                    next += 1
                    group.addTask { @MainActor in
                        await self.searchOneTimed(source, word: word, seconds: timeoutSeconds)
                    }
                }
                while let outcome = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if !outcome.books.isEmpty { onBooks(outcome.books) }
                    if let error = outcome.error { onError(error) }
                    recordHealth(outcome.source, success: outcome.error == nil && !outcome.books.isEmpty)
                    if next < limited.count {
                        let source = limited[next]
                        next += 1
                        group.addTask { @MainActor in
                            await self.searchOne(source, word: word)
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            onEnd()
        }
    }

    /// 手动停止本地多源搜索；已出的结果由界面保留。
    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
    }

    func savedOrderIndex(_ id: String) -> Int {
        let list = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        return list.firstIndex(of: id) ?? Int.max
    }

    func saveOrder(_ urls: [String]) {
        UserDefaults.standard.set(urls, forKey: orderKey)
    }

    func orderedSources(in list: [OfflineSource]) -> [OfflineSource] {
        let order = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        let index = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return list.sorted {
            let lhs = index[$0.id] ?? Int.max
            let rhs = index[$1.id] ?? Int.max
            if lhs != rhs { return lhs < rhs }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func healthMap() -> [String: Health] {
        guard let data = UserDefaults.standard.data(forKey: healthKey),
              let map = try? JSONDecoder().decode([String: Health].self, from: data) else { return [:] }
        return map
    }

    private func saveHealth(_ map: [String: Health]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: healthKey)
        }
    }

    private func recordHealth(_ source: OfflineSource, success: Bool) {
        var map = healthMap()
        var item = map[source.id] ?? Health()
        if success {
            item.ok += 1
            item.lastOk = Date().timeIntervalSince1970
        } else {
            item.fail += 1
            item.lastFail = Date().timeIntervalSince1970
        }
        map[source.id] = item
        saveHealth(map)
    }

    private func healthScore(_ source: OfflineSource) -> Double {
        let item = healthMap()[source.id] ?? Health()
        let recent = item.lastOk > 0 ? max(0, 7 * 86400 - (Date().timeIntervalSince1970 - item.lastOk)) / 86400 : 0
        return Double(item.ok) * 2 - Double(item.fail) * 3 + recent
    }

    /// 单源超时，和服务端 SSE 的 30 秒/源一致。
    private func searchOneTimed(_ source: OfflineSource, word: String, seconds: Double) async -> SearchOutcome {
        await withTaskGroup(of: SearchOutcome?.self) { group in
            group.addTask { await self.searchOne(source, word: word) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(3, seconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? SearchOutcome(
                source: source,
                books: [],
                error: "\(source.name)：搜索超时（\(Int(seconds)) 秒）"
            )
        }
    }

    /// 曾经失败、从未成功过的源，供“清理失效书源”使用。
    /// 与后端一致：只返回被“检测并标记失效”的书源。
    func invalidSources() -> [OfflineSource] {
        sources.filter { invalidIDs.contains($0.id) }
    }

    private func searchOne(_ source: OfflineSource, word: String) async -> SearchOutcome {
        if source.requiresKey,
           OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
            return SearchOutcome(
                source: source,
                books: [],
                error: "\(source.name)：需要先填写书源密钥"
            )
        }
        do {
            // JSON API 规则源走原生 HTTP，比每次启动 WKWebView 快很多；HTML/@js 仍回落 WebView。
            if source.isRuleSource,
               let nativeBooks = await NativeRuleSearch.search(source: source, keyword: word),
               !nativeBooks.isEmpty {
                return SearchOutcome(source: source, books: await SourceModuleEngine.transformBookList(books: nativeBooks, operation: .search, sourceID: source.id), error: nil)
            }
            if source.isRuleSource,
               let htmlBooks = await NativeHTMLSearch.search(source: source, keyword: word),
               !htmlBooks.isEmpty {
                return SearchOutcome(source: source, books: await SourceModuleEngine.transformBookList(books: htmlBooks, operation: .search, sourceID: source.id), error: nil)
            }
            let runtime = try await runtime(for: source)
            let value = try await runtime.search(word, page: 1)
            let books = value.compactMap { makeBook($0, source: source) }
            return SearchOutcome(source: source, books: await SourceModuleEngine.transformBookList(books: books, operation: .search, sourceID: source.id), error: nil)
        } catch {
            var message = error.localizedDescription
            if message.contains("暂不支持") || message.contains("需要同步网络") {
                message += "（本地引擎暂不支持该能力，可改用后端模式）"
            }
            return SearchOutcome(
                source: source,
                books: [],
                error: "\(source.name)：\(message)"
            )
        }
    }

    /// 单源检测：返回结果数量或错误。
    func isInvalid(_ source: OfflineSource) -> Bool { invalidIDs.contains(source.id) }

    func setInvalid(_ source: OfflineSource, _ value: Bool) {
        if value { invalidIDs.insert(source.id) } else { invalidIDs.remove(source.id) }
        UserDefaults.standard.set(Array(invalidIDs), forKey: invalidKey)
    }

    func testSource(_ source: OfflineSource, keyword: String, markInvalid: Bool = false) async -> (count: Int, error: String?) {
        if source.requiresKey, OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
            return (0, "需要先填写书源密钥")
        }
        do {
            if source.isRuleSource,
               let native = await NativeRuleSearch.search(source: source, keyword: keyword),
               !native.isEmpty {
                return (native.count, nil)
            }
            let runtime = try await runtime(for: source)
            let value = try await runtime.search(keyword, page: 1)
            recordHealth(source, success: !value.isEmpty)
            if markInvalid { setInvalid(source, false) }
            return (value.count, nil)
        } catch {
            if markInvalid { setInvalid(source, true) }
            return (0, error.localizedDescription)
        }
    }

    func search(_ keyword: String) async -> (results: [OfflineSearchBook], errors: [String]) {
        var results: [OfflineSearchBook] = []
        var errors: [String] = []
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return ([], []) }

        for source in executableSources {
            if source.requiresKey,
               OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
                errors.append("\(source.name)：需要先填写书源密钥")
                continue
            }
            do {
                let runtime = try await runtime(for: source)
                let value = try await runtime.search(word, page: 1)
                for object in value {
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

    func runtime(for source: OfflineSource) async throws -> any OfflineBookRuntime {
        if let existing = runtimes[source.id], existing.isReady {
            return existing
        }
        let runtime: any OfflineBookRuntime
        if source.isWebViewSource {
            runtime = try WebSourceRuntime(source: source)
        } else if source.isRuleSource {
            runtime = try RuleSourceRuntime(source: source)
        } else {
            throw LocalLibraryError.message("这个书源既没有 html 也没有 searchUrl，无法执行")
        }
        try await runtime.prepare()
        runtimes[source.id] = runtime
        return runtime
    }

    func runtime(forBook book: OfflineSearchBook) async throws -> any OfflineBookRuntime {
        guard let source = sources.first(where: { $0.id == book.sourceID }) else {
            throw LocalLibraryError.message("书源已不存在，请重新导入")
        }
        return try await runtime(for: source)
    }

    func chapters(for book: OfflineSearchBook, runtime: any OfflineBookRuntime) async throws -> [OfflineChapter] {
        var tocUrl = book.tocUrl
        if tocUrl.isEmpty {
            let info = try? await runtime.info(book.bookUrl)
            if let dict = info as? [String: Any] {
                tocUrl = Self.string(dict["tocUrl"])
            }
        }
        if tocUrl.isEmpty { tocUrl = book.bookUrl }
        return try await runtime.chapters(tocUrl: tocUrl)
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
            tocUrl: resolve(firstString(dict, ["tocUrl", "toc"]), base: source.bookSourceUrl),
            coverUrl: resolve(firstString(dict, ["coverUrl", "cover", "img"]), base: source.bookSourceUrl),
            intro: firstString(dict, ["intro", "desc", "description"]),
            kind: firstString(dict, ["kind", "category", "class"]),
            lastChapter: firstString(dict, ["lastChapter", "latestChapter", "latestChapterTitle", "lastChapterName"]),
            sourceID: source.id,
            sourceName: source.name,
            referer: Self.referer(for: source),
            mediaType: source.mediaType
        )
    }

    private static func referer(for source: OfflineSource) -> String {
        guard let url = URL(string: source.bookSourceUrl),
              let scheme = url.scheme,
              let host = url.host else { return "" }
        return "\(scheme)://\(host)/"
    }

    private func firstString(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }

    func resolve(_ raw: String, base: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        if raw.hasPrefix("//") { return "https:" + raw }
        guard let baseURL = URL(string: base) else { return raw }
        return URL(string: raw, relativeTo: baseURL)?.absoluteString ?? raw
    }

    /// 把 JS 返回的目录数组统一成 OfflineChapter。
    static func mapChapters(_ value: Any?, base: String) -> [OfflineChapter] {
        var list: [Any] = []
        if let array = value as? [Any] {
            list = array
        } else if let text = value as? String,
                  let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            list = json
        }
        return list.enumerated().compactMap { offset, item in
            guard let dict = item as? [String: Any] else { return nil }
            let title = Self.string(dict["name"]).isEmpty
                ? (Self.string(dict["title"]).isEmpty ? "第 \(offset + 1) 章" : Self.string(dict["title"]))
                : Self.string(dict["name"])
            let raw = Self.string(dict["url"]).isEmpty
                ? (Self.string(dict["chapterUrl"]).isEmpty ? Self.string(dict["chapterId"]) : Self.string(dict["chapterUrl"]))
                : Self.string(dict["url"])
            guard !raw.isEmpty else { return nil }
            let index = (dict["index"] as? Int) ?? offset
            let resolved = raw.hasPrefix("http") ? raw : (URL(string: raw, relativeTo: URL(string: base))?.absoluteString ?? raw)
            return OfflineChapter(index: index, title: title, url: resolved)
        }
    }

    /// 把 JS 返回的搜索结果统一成数组。
    static func mapResults(_ value: Any?) -> [Any] {
        if let array = value as? [Any] { return array }
        if let dict = value as? [String: Any] {
            for key in ["list", "books", "data"] {
                if let array = dict[key] as? [Any] { return array }
            }
        }
        if let text = value as? String,
           let data = text.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            return Self.mapResults(json)
        }
        return []
    }
}
