import Foundation

/// 本地导出已缓存内容：只用 App 本机缓存的章节拼 TXT/EPUB，
/// 不拉后端缓存、不经后端转发。导入后端的 TXT 书仍走后端导出
/// （书籍内容在后端）。
enum LocalBookExport {
    struct Chapter {
        let title: String
        let text: String
    }

    static func cachedChapters(bookUrl: String) -> [Chapter] {
        ReaderCache.cachedChapterIndexes(bookUrl: bookUrl)
            .sorted()
            .compactMap { index in
                guard let loaded = ReaderCache.loadChapter(
                    bookUrl: bookUrl, index: index),
                      !loaded.text.isEmpty else { return nil }
                return Chapter(
                    title: loaded.title.isEmpty
                        ? "第 \(index + 1) 章" : loaded.title,
                    text: loaded.text)
            }
    }

    static func txt(book: Book, chapters: [Chapter]) -> Data {
        var out = "\(book.name)\n作者：\(book.author)\n\n"
        for chapter in chapters {
            out += "\(chapter.title)\n\n\(chapter.text)\n\n"
        }
        return Data(out.utf8)
    }

    /// 最小 EPUB：ZIP store（不压缩）拼 mimetype/container/opf/nav/
    /// 每章 xhtml，阅读器可直接打开。
    static func epub(book: Book, chapters: [Chapter]) -> Data {
        func esc(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        var files: [(name: String, data: Data)] = []
        files.append(("mimetype", Data("application/epub+zip".utf8)))
        files.append(("META-INF/container.xml", Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """.utf8)))
        var manifest = ""
        var spine = ""
        var navItems = ""
        for (index, chapter) in chapters.enumerated() {
            let id = "chapter\(index + 1)"
            manifest += "<item id=\"\(id)\" href=\"\(id).xhtml\" media-type=\"application/xhtml+xml\"/>"
            spine += "<itemref idref=\"\(id)\"/>"
            navItems += "<li><a href=\"\(id).xhtml\">\(esc(chapter.title))</a></li>"
            let paragraphs = chapter.text
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .map { "<p>\(esc($0))</p>" }
                .joined(separator: "\n")
            files.append(("OEBPS/\(id).xhtml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>\(esc(chapter.title))</title></head>
            <body><h1>\(esc(chapter.title))</h1>\(paragraphs)</body></html>
            """.utf8)))
        }
        files.append(("OEBPS/nav.xhtml", Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><title>目录</title></head><body><nav epub:type="toc"><ol>\(navItems)</ol></nav></body></html>
        """.utf8)))
        files.append(("OEBPS/content.opf", Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="bookid" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="bookid">urn:uuid:\(UUID().uuidString)</dc:identifier>
            <dc:title>\(esc(book.name))</dc:title>
            <dc:creator>\(esc(book.author))</dc:creator>
            <dc:language>zh-CN</dc:language>
          </metadata>
          <manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\(manifest)</manifest>
          <spine>\(spine)</spine>
        </package>
        """.utf8)))
        return zipStore(files)
    }

    // MARK: - ZIP store

    private static func zipStore(_ files: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        func append16(_ value: UInt16, to data: inout Data) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append32(_ value: UInt32, to data: inout Data) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        for file in files {
            let name = Data(file.name.utf8)
            let crc = crc32(file.data)
            let offset = UInt32(out.count)
            append32(0x0403_4B50, to: &out)
            append16(20, to: &out)
            append16(0x0800, to: &out) // UTF-8 文件名
            append16(0, to: &out) // store
            append16(0, to: &out)
            append16(0x21, to: &out) // 1980-01-01
            append32(crc, to: &out)
            append32(UInt32(file.data.count), to: &out)
            append32(UInt32(file.data.count), to: &out)
            append16(UInt16(name.count), to: &out)
            append16(0, to: &out)
            out.append(name)
            out.append(file.data)

            append32(0x0201_4B50, to: &central)
            append16(20, to: &central)
            append16(20, to: &central)
            append16(0x0800, to: &central)
            append16(0, to: &central)
            append16(0, to: &central)
            append16(0x21, to: &central)
            append32(crc, to: &central)
            append32(UInt32(file.data.count), to: &central)
            append32(UInt32(file.data.count), to: &central)
            append16(UInt16(name.count), to: &central)
            append16(0, to: &central)
            append16(0, to: &central)
            append16(0, to: &central)
            append16(0, to: &central)
            append32(0, to: &central)
            append32(offset, to: &central)
            central.append(name)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        append32(0x0605_4B50, to: &out)
        append16(0, to: &out)
        append16(0, to: &out)
        append16(UInt16(files.count), to: &out)
        append16(UInt16(files.count), to: &out)
        append32(UInt32(central.count), to: &out)
        append32(centralOffset, to: &out)
        append16(0, to: &out)
        return out
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var table: [UInt32] = []
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 {
                value = value & 1 == 1
                    ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
            }
            table.append(value)
        }
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}
