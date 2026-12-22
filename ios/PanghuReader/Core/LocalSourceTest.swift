import Foundation

/// 书源测试/调试：只使用 APP 本地书源和本地密钥，在本机跑
/// search/info/toc/content/explore。两种模式相同，不访问后端
/// 书源库，也不从后端补源或补密钥。
@MainActor
enum LocalSourceTest {
    struct Outcome {
        var valid: Bool
        var message: String
        var count: Int
    }

    static func localSource(client: APIClient?, url: String) async -> OfflineSource? {
        _ = client
        return OfflineSourceStore.shared.sources
            .first { $0.bookSourceUrl == url }
    }

    static func test(client: APIClient?, url: String,
                     keyword: String) async -> Outcome {
        guard let source = await localSource(client: client, url: url) else {
            return Outcome(valid: false, message: "APP 本地没有这个书源，请先在书源管理导入或启用", count: 0)
        }
        let (books, error) = await OfflineSourceStore.shared
            .searchSingle(source, keyword: keyword)
        if books.isEmpty {
            return Outcome(
                valid: false,
                message: error ?? "搜索无结果", count: 0)
        }
        return Outcome(valid: true, message: "可用", count: books.count)
    }

    /// 调试单阶段：返回请求说明、原始响应摘录与解析结果文本。
    static func debug(client: APIClient?, url: String, stage: String,
                      keyword: String, bookUrl: String) async -> [String: Any] {
        let started = Date()
        var result: [String: Any] = [
            "stage": stage, "request": "", "ok": false,
            "elapsedMs": 0, "raw": "", "parsed": NSNull(), "error": "",
        ]
        defer {
            result["elapsedMs"] = Int(Date().timeIntervalSince(started) * 1000)
        }
        guard let source = await localSource(client: client, url: url) else {
            result["error"] = "APP 本地没有这个书源，请先在书源管理导入或启用"
            return result
        }
        do {
            switch stage {
            case "search":
                result["request"] = "本地直连搜索「\(keyword)」"
                let (books, searchError) = await OfflineSourceStore.shared
                    .searchSingle(source, keyword: keyword)
                result["ok"] = !books.isEmpty
                result["parsed"] = [
                    "bookList": books.count,
                    "books": books.prefix(5).map {
                        ["name": $0.name, "author": $0.author,
                         "bookUrl": $0.bookUrl]
                    },
                ]
                if books.isEmpty {
                    result["error"] = searchError ?? "搜索无结果"
                }
            case "info":
                result["request"] = bookUrl
                let runtime = try await OfflineSourceStore.shared
                    .runtime(for: source)
                let info = try await runtime.info(bookUrl)
                result["ok"] = info != nil
                result["raw"] = String(describing: info ?? "").prefix(4000)
                if let dict = info as? [String: Any] {
                    result["parsed"] = dict.mapValues { "\($0)" }
                }
            case "toc":
                result["request"] = bookUrl
                let runtime = try await OfflineSourceStore.shared
                    .runtime(for: source)
                let book = OfflineSearchBook(
                    name: "", author: "", bookUrl: bookUrl,
                    tocUrl: bookUrl, coverUrl: "", intro: "", kind: "",
                    lastChapter: "", sourceID: source.id,
                    sourceName: source.name, referer: "",
                    mediaType: source.mediaType)
                let chapters = try await OfflineSourceStore.shared
                    .chapters(for: book, runtime: runtime)
                result["ok"] = !chapters.isEmpty
                result["parsed"] = [
                    "chapterList": chapters.count,
                    "chapters": chapters.prefix(5).map {
                        ["title": $0.title, "url": $0.url]
                    },
                ]
            case "content":
                result["request"] = bookUrl
                let runtime = try await OfflineSourceStore.shared
                    .runtime(for: source)
                let text = try await runtime.content(chapterUrl: bookUrl)
                result["ok"] = !text.isEmpty
                result["raw"] = String(text.prefix(4000))
                result["parsed"] = ["length": text.count]
            case "explore":
                result["request"] = "本地直连探索"
                let kinds = NativeRuleExplore.kinds(source: source)
                var books: [OfflineSearchBook] = []
                if let first = kinds.first, !first.url.isEmpty {
                    books = await NativeRuleExplore.explore(
                        source: source, categoryUrl: first.url) ?? []
                } else {
                    books = await NativeRuleExplore.explore(
                        source: source) ?? []
                }
                result["ok"] = !books.isEmpty
                result["parsed"] = [
                    "kinds": kinds.map { ["title": $0.title, "url": $0.url] },
                    "bookList": books.count,
                ]
            default:
                result["error"] = "未知调试阶段 \(stage)"
            }
        } catch {
            result["error"] = error.localizedDescription
        }
        return result
    }
}
