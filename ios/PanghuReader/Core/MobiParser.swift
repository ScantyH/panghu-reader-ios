import Foundation

/// 基础 MOBI / AZW3 解析：支持未加密、PalmDOC 无压缩/压缩的文本。
/// HUFF/CDIC 压缩和 DRM 会给出明确错误，不会误当 TXT。
enum MobiParser {
    struct Parsed {
        let title: String
        let text: String
    }

    static func parse(data: Data) throws -> Parsed {
        let bytes = [UInt8](data)
        guard bytes.count > 78 else {
            throw LocalLibraryError.message("MOBI 文件太小")
        }
        let recordCount = Int(u16(bytes, 76))
        guard recordCount > 0 else {
            throw LocalLibraryError.message("MOBI 没有记录")
        }
        var offsets: [Int] = []
        for index in 0..<recordCount {
            let pointer = 78 + index * 8
            guard pointer + 4 <= bytes.count else { break }
            offsets.append(Int(u32(bytes, pointer)))
        }
        guard offsets.count >= 2 else {
            throw LocalLibraryError.message("MOBI 记录表损坏")
        }
        func record(_ index: Int) -> [UInt8] {
            guard index >= 0, index < offsets.count else { return [] }
            let start = offsets[index]
            let end = index + 1 < offsets.count ? offsets[index + 1] : bytes.count
            guard start >= 0, end > start, end <= bytes.count else { return [] }
            return Array(bytes[start..<end])
        }

        let record0 = record(0)
        guard record0.count >= 16 else {
            throw LocalLibraryError.message("MOBI 头损坏")
        }
        let compression = Int(u16(record0, 0))
        let textLength = Int(u32(record0, 4))
        let textRecordCount = Int(u16(record0, 8))
        let encryption = Int(u16(record0, 12))
        guard encryption == 0 else {
            throw LocalLibraryError.message("这本 MOBI/AZW3 有 DRM 加密，无法导入")
        }
        guard compression == 1 || compression == 2 else {
            throw LocalLibraryError.message("不支持这种 MOBI 压缩（\(compression)），请先转成 EPUB")
        }

        var textEncoding = "utf-8"
        var title = ""
        if record0.count >= 20, String(decoding: record0[16..<20], as: UTF8.self) == "MOBI" {
            let encodingCode = record0.count >= 32 ? Int(u32(record0, 28)) : 65001
            if encodingCode == 1252 { textEncoding = "windows-1252" }
            if record0.count >= 92 {
                let nameOffset = Int(u32(record0, 84))
                let nameLength = Int(u32(record0, 88))
                if nameOffset > 0, nameLength > 0, nameOffset + nameLength <= record0.count {
                    let nameBytes = record0[nameOffset..<(nameOffset + nameLength)]
                    title = decode(Array(nameBytes), encoding: textEncoding)
                }
            }
        }

        let count = textRecordCount > 0 ? textRecordCount : max(0, offsets.count - 1)
        guard count > 0 else {
            throw LocalLibraryError.message("MOBI 没有正文记录")
        }
        var raw: [UInt8] = []
        for index in 1...count {
            let chunk = record(index)
            if chunk.isEmpty { continue }
            if compression == 1 {
                raw.append(contentsOf: chunk)
            } else {
                raw.append(contentsOf: palmDocDecompress(chunk))
            }
        }
        if textLength > 0, raw.count > textLength {
            raw = Array(raw.prefix(textLength))
        }
        let decoded = decode(raw, encoding: textEncoding)
        let text = cleanHTML(decoded)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalLibraryError.message("MOBI/AZW3 里没有提取出正文")
        }
        return Parsed(title: title, text: text)
    }

    private static func palmDocDecompress(_ input: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count * 2)
        var index = 0
        while index < input.count {
            let value = input[index]
            index += 1
            switch value {
            case 0:
                if index < input.count {
                    output.append(input[index])
                    index += 1
                }
            case 1...8:
                let count = Int(value)
                let end = min(input.count, index + count)
                if end > index {
                    output.append(contentsOf: input[index..<end])
                    index = end
                }
            case 9...0x7F:
                output.append(value)
            case 0x80...0xBF:
                guard index < input.count else { break }
                let next = input[index]
                index += 1
                let pair = (Int(value) << 8) | Int(next)
                let distance = (pair >> 3) & 0x7FF
                let length = (pair & 0x07) + 3
                if distance > 0 {
                    for _ in 0..<length where output.count >= distance {
                        output.append(output[output.count - distance])
                    }
                }
            default:
                output.append(0x20)
                output.append(value ^ 0x80)
            }
        }
        return output
    }

    private static func decode(_ bytes: [UInt8], encoding: String) -> String {
        let data = Data(bytes)
        if encoding == "windows-1252" {
            return String(data: data, encoding: .windowsCP1252) ?? String(decoding: bytes, as: UTF8.self)
        }
        return String(data: data, encoding: .utf8) ?? String(decoding: bytes, as: UTF8.self)
    }

    private static func cleanHTML(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</p\\s*>", with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        text = text.replacingOccurrences(of: "[ \\t]+\\n", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset + 2 <= bytes.count else { return 0 }
        return (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset + 4 <= bytes.count else { return 0 }
        return (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }
}
