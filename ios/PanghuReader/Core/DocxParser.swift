import Foundation

/// 极简 DOCX 正文/元数据解析：DOCX 本质是 ZIP，读 word/document.xml 即可。
enum DocxParser {
    struct Parsed {
        let title: String
        let author: String
        let text: String
        let cover: Data?
    }

    static func parse(data: Data) throws -> Parsed {
        let zip = try ZipArchive(data: data)
        guard zip.contains("word/document.xml"),
              let xml = try? zip.read("word/document.xml") else {
            throw LocalLibraryError.message("不是有效的 DOCX：缺少 word/document.xml")
        }

        let delegate = TextDelegate()
        let parser = XMLParser(data: xml)
        parser.delegate = delegate
        guard parser.parse() else {
            throw LocalLibraryError.message("DOCX 正文解析失败")
        }
        let text = delegate.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw LocalLibraryError.message("DOCX 里没有可读正文")
        }

        var title = ""
        var author = ""
        if zip.contains("docProps/core.xml"), let core = try? zip.read("docProps/core.xml") {
            let coreText = String(decoding: core, as: UTF8.self)
            title = tag("dc:title", in: coreText) ?? tag("title", in: coreText) ?? ""
            author = tag("dc:creator", in: coreText) ?? tag("creator", in: coreText) ?? ""
        }

        let cover = zip.contains("docProps/thumbnail.jpeg")
            ? try? zip.read("docProps/thumbnail.jpeg")
            : nil

        return Parsed(title: title, author: author, text: text, cover: cover)
    }

    private static func tag(_ name: String, in xml: String) -> String? {
        let pattern = "<\(name)[^>]*>(.*?)</\(name)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: xml, range: NSRange(location: 0, length: (xml as NSString).length)) else {
            return nil
        }
        let ns = xml as NSString
        let value = ns.substring(with: match.range(at: 1))
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private final class TextDelegate: NSObject, XMLParserDelegate {
        var text = ""
        private var inText = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            if name == "t" { inText = true }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inText { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            if name == "t" { inText = false }
            if name == "p" { text += "\n" }
        }
    }
}
