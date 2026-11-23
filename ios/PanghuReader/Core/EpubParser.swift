import Foundation

struct ParsedEpub {
    var title: String
    var author: String
    var chapters: [(title: String, text: String)]
    var coverData: Data?
}

/// 极简 EPUB 解析：container.xml → OPF 清单/spine → 每章 XHTML 转纯文本，顺带取封面。
enum EpubParser {
    static func parse(data: Data) throws -> ParsedEpub {
        let zip = try ZipArchive(data: data)

        guard let containerData = try? zip.read("META-INF/container.xml"),
              let containerXML = String(data: containerData, encoding: .utf8) else {
            throw ZipError.message("不是有效的 EPUB：缺少 container.xml")
        }
        let rootPath = firstMatch(containerXML, pattern: "<rootfile[^>]*full-path=\"([^\"]+)\"") ?? ""
        guard !rootPath.isEmpty, zip.contains(rootPath) else {
            throw ZipError.message("不是有效的 EPUB：找不到 OPF")
        }
        guard let opfData = try? zip.read(rootPath),
              let opf = String(data: opfData, encoding: .utf8) else {
            throw ZipError.message("EPUB 的 OPF 读不出来")
        }
        let baseDir = directory(of: rootPath)

        let title = decodeEntities(firstMatch(opf, pattern: "<dc:title[^>]*>(.*?)</dc:title>") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let author = decodeEntities(firstMatch(opf, pattern: "<dc:creator[^>]*>(.*?)</dc:creator>") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // manifest: id → (href, mediaType, properties)
        var manifest: [String: (href: String, mediaType: String, properties: String)] = [:]
        let itemRegex = try NSRegularExpression(pattern: "<item\\s+[^>]*>", options: [.caseInsensitive])
        let ns = opf as NSString
        for match in itemRegex.matches(in: opf, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: match.range)
            let id = attribute(tag, "id") ?? ""
            let href = attribute(tag, "href") ?? ""
            let mediaType = attribute(tag, "media-type") ?? ""
            let properties = attribute(tag, "properties") ?? ""
            if !id.isEmpty, !href.isEmpty {
                manifest[id] = (href, mediaType, properties)
            }
        }

        // 封面：properties="cover-image" → meta name="cover" → 文件名含 cover 的图片
        let metaCoverId = firstMatch(opf, pattern: "<meta[^>]*name=\"cover\"[^>]*content=\"([^\"]+)\"")
            ?? firstMatch(opf, pattern: "<meta[^>]*content=\"([^\"]+)\"[^>]*name=\"cover\"")
        var coverEntry: String?
        if let entry = manifest.first(where: { $0.value.properties.contains("cover-image") }) {
            coverEntry = entry.value.href
        } else if let metaCoverId, let entry = manifest[metaCoverId] {
            coverEntry = entry.href
        } else if let entry = manifest.first(where: { $0.value.mediaType.hasPrefix("image/") && $0.value.href.lowercased().contains("cover") }) {
            coverEntry = entry.value.href
        }
        var coverData: Data?
        if let coverEntry {
            coverData = try? zip.read(resolve(coverEntry, base: baseDir))
        }

        // spine 顺序
        var spineIds: [String] = []
        let itemrefRegex = try NSRegularExpression(pattern: "<itemref\\s+[^>]*>", options: [.caseInsensitive])
        for match in itemrefRegex.matches(in: opf, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: match.range)
            if let idref = attribute(tag, "idref"), !idref.isEmpty {
                spineIds.append(idref)
            }
        }

        var chapters: [(title: String, text: String)] = []
        for id in spineIds {
            guard let item = manifest[id],
                  item.mediaType.contains("html") || item.href.lowercased().hasSuffix(".xhtml") || item.href.lowercased().hasSuffix(".html") else {
                continue
            }
            let path = resolve(item.href, base: baseDir)
            guard let raw = try? zip.read(path) else { continue }
            let html = decodeHTML(raw)
            let text = htmlToText(html)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let heading = chapterTitle(from: html)
            chapters.append((heading.isEmpty ? "第 \(chapters.count + 1) 章" : heading, text))
        }

        guard !chapters.isEmpty else {
            throw ZipError.message("EPUB 里没有解析出章节")
        }
        return ParsedEpub(
            title: title.isEmpty ? "未命名 EPUB" : title,
            author: author.isEmpty ? "未知作者" : author,
            chapters: chapters,
            coverData: coverData
        )
    }

    // MARK: - 工具

    private static func directory(of path: String) -> String {
        guard let index = path.lastIndex(of: "/") else { return "" }
        return String(path[..<index])
    }

    private static func resolve(_ href: String, base: String) -> String {
        var value = href.removingPercentEncoding ?? href
        if value.hasPrefix("/") { return String(value.dropFirst()) }
        var parts = base.split(separator: "/").map(String.init)
        for piece in value.split(separator: "/") {
            if piece == "." { continue }
            if piece == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(String(piece))
            }
        }
        return parts.joined(separator: "/")
    }

    private static func attribute(_ tag: String, _ name: String) -> String? {
        let pattern = "\\b\(name)\\s*=\\s*\"([^\"]*)\""
        return firstMatch(tag, pattern: pattern)
    }

    private static func firstMatch(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1 else { return nil }
        return (text as NSString).substring(with: match.range(at: 1))
    }

    private static func decodeHTML(_ data: Data) -> String {
        for encoding in [String.Encoding.utf8, .utf16, .isoLatin1] {
            if let text = String(data: data, encoding: encoding) { return text }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func chapterTitle(from html: String) -> String {
        for tag in ["h1", "h2", "h3", "title"] {
            if let raw = firstMatch(html, pattern: "<\(tag)[^>]*>(.*?)</\(tag)>") {
                let text = stripTags(raw)
                if !text.isEmpty, text.count < 60 { return text }
            }
        }
        return ""
    }

    private static func htmlToText(_ html: String) -> String {
        guard let data = html.data(using: .utf8) else { return stripTags(html) }
        var text = ""
        if let attributed = try? NSAttributedString(
            data: data,
            options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue,
            ],
            documentAttributes: nil
        ) {
            text = attributed.string
        } else {
            text = stripTags(html)
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTags(_ html: String) -> String {
        let withoutBlocks = html
            .replacingOccurrences(of: "(?i)</(p|div|h[1-6]|br|li|tr)>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return decodeEntities(withoutBlocks)
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}
