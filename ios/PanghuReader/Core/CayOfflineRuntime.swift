import Foundation
import CryptoKit

/// Cay 源接入胖虎统一离线书源池（本地模式、后端模式共用）。
///
/// URL 与后端 `apps/server/src/cay-runtime.js` 的 `#encodeBookUrl` /
/// `#encodeChapterUrl` 保持同一规格：后端模式下 App 本地直连 Cay 源搜到的书，
/// 仍能把 `bookUrl` / `tocUrl` / 章节 `url` 原样交给后端 reader3 继续取详情和正文。
enum CayOfflineURLCodec {
    static func sourceKey(_ sourceID: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(sourceID.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func sourceURL(_ sourceID: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let encoded = sourceID.addingPercentEncoding(withAllowedCharacters: allowed) ?? sourceID
        return "cay://" + encoded
    }

    private static func base64URL(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ token: String) -> Data? {
        var text = token.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - text.count % 4) % 4
        text += String(repeating: "=", count: padding)
        return Data(base64Encoded: text)
    }

    private static func bookObject(_ meta: CayBookMeta, includeIntro: Bool) -> CayJSON {
        var fields: [String: CayJSON] = [
            "id": .string(meta.id),
            "name": .string(meta.name),
            "author": .string(meta.author),
            "cover": .string(meta.cover),
            "kind": .string(meta.kind),
            "status": .string(meta.status),
            "wordCount": .string(meta.wordCount),
            "lastChapter": .string(meta.lastChapter),
            "url": .string(meta.url),
            "vars": .object(meta.vars),
        ]
        if includeIntro { fields["intro"] = .string(meta.intro) }
        return .object(fields)
    }

    static func bookURL(sourceID: String, meta: CayBookMeta) -> String {
        let payload = bookObject(meta, includeIntro: true).serialized()
        return "cay://\(sourceKey(sourceID))/b/\(base64URL(payload))"
    }

    static func chapterURL(sourceID: String, book: CayBookMeta, chapter: CayChapterMeta) -> String {
        var c: [String: CayJSON] = [
            "id": .string(chapter.id),
            "title": .string(chapter.title),
        ]
        if !chapter.urlField.isEmpty { c["url"] = .string(chapter.urlField) }
        if !chapter.vars.isEmpty { c["vars"] = .object(chapter.vars) }
        let payload = CayJSON.object([
            "b": bookObject(book, includeIntro: false),
            "c": .object(c),
        ]).serialized()
        return "cay://\(sourceKey(sourceID))/c/\(base64URL(payload))"
    }

    private static func split(_ url: String, kind: Character, sourceID: String) throws -> CayJSON {
        let text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("cay://") else { throw CayURLDecodeError.invalid }
        var parts = text.dropFirst("cay://".count).split(separator: "/", omittingEmptySubsequences: false)
        if parts.last == "" { parts.removeLast() }
        guard parts.count == 3, parts[0] == Substring(sourceKey(sourceID)),
              parts[1].count == 1, parts[1].first == kind,
              let data = decodeBase64URL(String(parts[2])),
              let json = try? CayJSON.parse(data)
        else { throw CayURLDecodeError.invalid }
        return json
    }

    static func decodeBook(_ url: String, sourceID: String) throws -> CayBookMeta {
        let json = try split(url, kind: "b", sourceID: sourceID)
        guard let meta = bookMeta(from: json) else { throw CayURLDecodeError.invalid }
        return meta
    }

    static func decodeChapter(_ url: String, sourceID: String) throws -> (CayBookMeta, CayChapterMeta) {
        let json = try split(url, kind: "c", sourceID: sourceID)
        guard let b = json["b"], let book = bookMeta(from: b),
              let c = json["c"]?.objectValue,
              let id = c["id"]?.stringValue, !id.isEmpty
        else { throw CayURLDecodeError.invalid }
        let chapter = CayChapterMeta(
            id: id,
            title: c["title"]?.stringValue ?? "",
            urlField: c["url"]?.stringValue ?? "",
            vars: c["vars"]?.objectValue ?? [:]
        )
        return (book, chapter)
    }

    private static func bookMeta(from json: CayJSON) -> CayBookMeta? {
        guard let d = json.objectValue, let id = d["id"]?.stringValue, !id.isEmpty else { return nil }
        func text(_ key: String) -> String { d[key]?.stringValue ?? "" }
        return CayBookMeta(
            id: id,
            name: text("name"),
            author: text("author"),
            cover: text("cover"),
            intro: text("intro"),
            kind: text("kind"),
            status: text("status"),
            wordCount: text("wordCount"),
            lastChapter: text("lastChapter"),
            url: text("url"),
            vars: d["vars"]?.objectValue ?? [:],
            raw: .null
        )
    }
}

enum CayURLDecodeError: LocalizedError {
    case invalid
    var errorDescription: String? { "Cay 书籍或章节地址无效（或不属于当前书源）" }
}

/// 把 `CaySourceEngine` 适配成胖虎离线书源池认识的 `OfflineBookRuntime`。
@MainActor
final class CayOfflineRuntime: OfflineBookRuntime {
    private let engine: CaySourceEngine
    private let sourceID: String
    private let sourceName: String
    private let baseURL: String

    private(set) var isReady = true
    private(set) var isPoisoned = false
    private(set) var isBusy = false

    init(source: CayBookSource) {
        self.engine = CaySourceEngine(source: source)
        self.sourceID = source.id
        self.sourceName = source.name
        self.baseURL = source.baseUrl
    }

    func prepare() async throws {}

    private func absolute(_ value: String) -> String {
        guard !value.isEmpty, !value.contains("://") else { return value }
        if value.hasPrefix("//") { return "https:" + value }
        guard let base = URL(string: baseURL) else { return value }
        return URL(string: value, relativeTo: base)?.absoluteString ?? value
    }

    func search(_ keyword: String, page: Int) async throws -> [Any] {
        isBusy = true
        defer { isBusy = false }
        let metas = try await engine.search(keyword: keyword, page: page)
        return metas.map { meta in
            var m = meta
            m.cover = absolute(meta.cover)
            let url = CayOfflineURLCodec.bookURL(sourceID: sourceID, meta: m)
            return [
                "name": m.name,
                "author": m.author,
                "bookUrl": url,
                "tocUrl": url,
                "coverUrl": m.cover,
                "intro": m.intro,
                "kind": m.kind,
                "lastChapter": m.lastChapter,
            ] as [String: Any]
        }
    }

    func info(_ bookUrl: String) async throws -> Any? {
        let meta = try CayOfflineURLCodec.decodeBook(bookUrl, sourceID: sourceID)
        return [
            "name": meta.name,
            "author": meta.author,
            "bookUrl": bookUrl,
            "tocUrl": bookUrl,
            "coverUrl": meta.cover,
            "intro": meta.intro,
            "kind": meta.kind,
            "lastChapter": meta.lastChapter,
            "sourceName": sourceName,
        ] as [String: Any]
    }

    func chapters(tocUrl: String) async throws -> [OfflineChapter] {
        isBusy = true
        defer { isBusy = false }
        let book = try CayOfflineURLCodec.decodeBook(tocUrl, sourceID: sourceID)
        let chapters = try await engine.toc(book: book)
        return chapters.enumerated().map { index, chapter in
            OfflineChapter(
                index: index,
                title: chapter.title,
                url: CayOfflineURLCodec.chapterURL(sourceID: sourceID, book: book, chapter: chapter)
            )
        }
    }

    func content(chapterUrl: String) async throws -> String {
        isBusy = true
        defer { isBusy = false }
        let (book, chapter) = try CayOfflineURLCodec.decodeChapter(chapterUrl, sourceID: sourceID)
        let result = try await engine.content(book: book, chapter: chapter)
        var lines: [String] = []
        if let title = result.title, !title.isEmpty, result.title != chapter.title {
            lines.append(title)
        }
        for paragraph in result.paragraphs {
            if let text = paragraph.text, !text.isEmpty { lines.append(text) }
            if let image = paragraph.image, !image.isEmpty {
                lines.append("<img src=\"\(image)\">")
            }
        }
        if lines.isEmpty, !result.text.isEmpty { lines.append(result.text) }
        return lines.joined(separator: "\n")
    }

    func qget(_ url: String) async throws -> String? { nil }

    func dispose() {
        isReady = false
    }
}
