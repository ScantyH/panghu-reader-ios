import Foundation

struct ServerCacheBook: Identifiable, Decodable, Hashable {
    let bookUrl: String
    let name: String
    let author: String
    let totalChapterNum: Int
    let cachedChapterCount: Int
    let origin: String
    let group: Int

    var id: String { bookUrl }

    enum CodingKeys: String, CodingKey {
        case bookUrl, name, author, totalChapterNum, cachedChapterCount, origin, group
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookUrl = (try? c.decode(String.self, forKey: .bookUrl)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? "未命名"
        author = (try? c.decode(String.self, forKey: .author)) ?? ""
        totalChapterNum = (try? c.decode(Int.self, forKey: .totalChapterNum)) ?? 0
        cachedChapterCount = (try? c.decode(Int.self, forKey: .cachedChapterCount)) ?? 0
        origin = (try? c.decode(String.self, forKey: .origin)) ?? ""
        group = (try? c.decode(Int.self, forKey: .group)) ?? 0
    }
}

extension APIClient {
    func recentBooks(limit: Int = 6) async throws -> [Book] {
        try await get("reader3/getRecentBooks", query: ["limit": String(limit)])
    }

    func exportBookData(bookUrl: String, format: String = "txt") async throws -> Data {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("reader3/exportBook"),
            resolvingAgainstBaseURL: false
        ) else { throw LocalLibraryError.message("导出地址不合法") }
        var items = [
            URLQueryItem(name: "bookUrl", value: bookUrl),
            URLQueryItem(name: "format", value: format),
        ]
        if !token.isEmpty { items.append(URLQueryItem(name: "token", value: token)) }
        components.queryItems = items
        guard let url = components.url else { throw LocalLibraryError.message("导出地址不合法") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "x-auth-token") }
        // PF-43 流式下载：响应先落临时文件，不再整包进内存。
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LocalLibraryError.message("导出失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        guard let data = try? Data(contentsOf: tempURL) else {
            throw LocalLibraryError.message("导出失败（无法读取下载文件）")
        }
        return data
    }

    func shelfCacheInfo() async throws -> [ServerCacheBook] {
        try await get("reader3/getShelfBookWithCacheInfo")
    }

    func deleteBookCache(bookUrl: String) async throws {
        try await postIgnoringResult("reader3/deleteBookCache", body: ["bookUrl": bookUrl])
    }

    func deleteBooksBatch(_ urls: [String]) async throws {
        _ = try await rawPost("reader3/deleteBooks", json: urls.map { ["bookUrl": $0] })
    }

    func deleteBookSources(_ urls: [String]) async throws {
        _ = try await rawPost("reader3/deleteBookSources", json: urls.map { ["bookSourceUrl": $0] })
    }

    func deleteAllBookSources() async throws {
        try await postIgnoringResult("reader3/deleteAllBookSources")
    }

    func renameBundle(from: String, to: String) async throws {
        try await postIgnoringResult("reader3/renameBundle", body: ["from": from, "to": to])
    }

    func mergeBundles(names: [String], into: String) async throws {
        try await postIgnoringResult("reader3/mergeBundles", body: ["names": names, "into": into])
    }

    func reorderBookSources(urls: [String]) async throws {
        try await postIgnoringResult("reader3/reorderBookSources", body: ["urls": urls])
    }

    /// 服务端同步逐个测密钥（单源最长 12 秒），带密钥的源一多就超过
    /// 默认 40 秒超时：这里放宽到 600 秒，配合长耗时 session。
    /// 老后端（2.0.15）专用：无参全量同步版。新后端走下面的
    /// startCheckSourceKeys（带 runId，可轮询进度、可取消）。
    func checkSourceKeys() async throws {
        try await postIgnoringResult("reader3/checkSourceKeys", timeout: 600)
    }

    /// 密钥检测（新端点形态，2.0.16）：POST 带 bookSourceUrls（只测选中的源）、
    /// shardIndex/shardCount（分片，多个客户端/多次调用分摊）、concurrency
    ///（默认 5、上限 10）、runId（客户端生成 UUID，用于轮询进度与取消）。
    /// 注意这个 POST 是同步跑完才返回（不是“启动即返回”）：调用方把它放
    /// 后台 Task，同时每 2 秒轮询 checkSourceKeysProgress 刷新进度，
    /// 取消时调 cancelCheckSourceKeys。返回 {runId, checked, cancelled, results}。
    /// 老后端同路径也存在（无参全量同步版），但它不认 runId、也不返回
    /// runId——调用方靠“响应里有没有 runId”区分新旧后端。
    func startCheckSourceKeys(
        bookSourceUrls: [String]? = nil,
        shardIndex: Int? = nil,
        shardCount: Int? = nil,
        concurrency: Int = 5,
        runId: String = UUID().uuidString,
        timeout: TimeInterval = 600
    ) async throws -> CheckSourceKeysResult {
        var body: [String: Any] = ["concurrency": min(max(concurrency, 1), 10), "runId": runId]
        if let bookSourceUrls { body["bookSourceUrls"] = bookSourceUrls }
        if let shardIndex { body["shardIndex"] = shardIndex }
        if let shardCount { body["shardCount"] = shardCount }
        return try await post("reader3/checkSourceKeys", body: body, timeout: timeout)
    }

    /// 密钥检测进度轮询（新端点，2.0.16）：老后端没有这个路由，会返回 404，
    /// 调用方捕获 isNotFound 后按老后端处理（本次检测已跑完，直接刷新列表）。
    func checkSourceKeysProgress(runId: String) async throws -> CheckSourceKeysProgress {
        try await get("reader3/checkSourceKeysProgress", query: ["runId": runId])
    }

    /// 取消一次密钥检测（新端点，2.0.16）：老后端没有这个路由，404 时忽略。
    func cancelCheckSourceKeys(runId: String) async throws {
        try await postIgnoringResult("reader3/cancelCheckSourceKeys", body: ["runId": runId])
    }

    func readRemoteRssSources(url: String) async throws -> [RssSource] {
        let list: [String] = try await post("reader3/readRemoteRssSourceFile", body: ["url": url])
        let decoder = JSONDecoder()
        return list.compactMap { text in
            guard let data = text.data(using: .utf8) else { return nil }
            return try? decoder.decode(RssSource.self, from: data)
        }
    }

    func saveRssSources(_ sources: [RssSource]) async throws {
        let body: [[String: Any]] = sources.map { [
            "sourceUrl": $0.sourceUrl,
            "sourceName": $0.sourceName,
            "sourceGroup": $0.sourceGroup,
        ] }
        _ = try await rawPost("reader3/saveRssSources", json: body)
    }

    func deleteRssSources(_ urls: [String]) async throws {
        _ = try await rawPost("reader3/deleteRssSources", json: urls.map { ["sourceUrl": $0] })
    }

    func saveReplaceRules(_ rules: [ReplaceRule]) async throws {
        let body: [[String: Any]] = rules.map { [
            "name": $0.name,
            "pattern": $0.pattern,
            "replacement": $0.replacement,
            "isRegex": $0.isRegex,
        ] }
        _ = try await rawPost("reader3/saveReplaceRules", json: body)
    }

    func deleteReplaceRules(names: [String]) async throws {
        _ = try await rawPost("reader3/deleteReplaceRules", json: names.map { ["name": $0] })
    }
}
