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
    func checkSourceKeys() async throws {
        try await postIgnoringResult("reader3/checkSourceKeys", timeout: 600)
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
