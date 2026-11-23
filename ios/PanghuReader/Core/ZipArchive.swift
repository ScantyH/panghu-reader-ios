import Foundation

enum ZipError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 只读 ZIP（EPUB 容器）：解析中央目录 + 支持 stored/deflate。
struct ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localOffset: Int
    }

    private let bytes: [UInt8]
    private let entries: [String: Entry]

    init(data: Data) throws {
        bytes = [UInt8](data)
        let eocd = try ZipArchive.findEOCD(bytes)
        let count = Int(ZipArchive.u16(bytes, eocd + 10))
        let cdOffset = Int(ZipArchive.u32(bytes, eocd + 16))
        var map: [String: Entry] = [:]
        var pointer = cdOffset
        for _ in 0..<count {
            guard pointer + 46 <= bytes.count, ZipArchive.u32(bytes, pointer) == 0x02014b50 else { break }
            let method = ZipArchive.u16(bytes, pointer + 10)
            let compressed = Int(ZipArchive.u32(bytes, pointer + 20))
            let uncompressed = Int(ZipArchive.u32(bytes, pointer + 24))
            let nameLength = Int(ZipArchive.u16(bytes, pointer + 28))
            let extraLength = Int(ZipArchive.u16(bytes, pointer + 30))
            let commentLength = Int(ZipArchive.u16(bytes, pointer + 32))
            let localOffset = Int(ZipArchive.u32(bytes, pointer + 42))
            let nameStart = pointer + 46
            let nameEnd = nameStart + nameLength
            guard nameEnd <= bytes.count else { break }
            let name = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self)
            map[name] = Entry(
                name: name,
                method: method,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localOffset: localOffset
            )
            pointer = nameEnd + extraLength + commentLength
        }
        entries = map
    }

    var names: [String] { Array(entries.keys) }

    func contains(_ name: String) -> Bool { entries[name] != nil }

    func read(_ name: String) throws -> Data {
        guard let entry = entries[name] else {
            throw ZipError.message("压缩包里缺少 \(name)")
        }
        let pointer = entry.localOffset
        guard pointer + 30 <= bytes.count, ZipArchive.u32(bytes, pointer) == 0x04034b50 else {
            throw ZipError.message("压缩包条目损坏：\(name)")
        }
        let nameLength = Int(ZipArchive.u16(bytes, pointer + 26))
        let extraLength = Int(ZipArchive.u16(bytes, pointer + 28))
        let start = pointer + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard end <= bytes.count, start <= end else {
            throw ZipError.message("压缩包条目越界：\(name)")
        }
        let raw = Data(bytes[start..<end])
        if entry.method == 0 { return raw }
        guard entry.method == 8 else {
            throw ZipError.message("不支持的压缩方式 \(entry.method)：\(name)")
        }
        return try Inflate.decompress(raw, expectedSize: entry.uncompressedSize)
    }

    // MARK: - 字节读取

    private static func findEOCD(_ bytes: [UInt8]) -> Int {
        guard bytes.count >= 22 else { return 0 }
        var index = bytes.count - 22
        while index >= 0 {
            if u32(bytes, index) == 0x06054b50 { return index }
            index -= 1
        }
        return 0
    }

    static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset + 1 < bytes.count else { return 0 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset + 3 < bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// RFC 1951 DEFLATE 解码（EPUB 里的条目基本都是 deflate）。
private enum Inflate {
    private struct BitReader {
        let bytes: [UInt8]
        var position = 0
        var bitPosition = 0

        mutating func bit() -> Int {
            guard position < bytes.count else { return 0 }
            let value = (Int(bytes[position]) >> bitPosition) & 1
            bitPosition += 1
            if bitPosition == 8 {
                bitPosition = 0
                position += 1
            }
            return value
        }

        mutating func bits(_ count: Int) -> Int {
            var value = 0
            for index in 0..<count {
                value |= bit() << index
            }
            return value
        }

        mutating func align() {
            if bitPosition != 0 {
                bitPosition = 0
                position += 1
            }
        }
    }

    private struct Huffman {
        var counts: [Int]
        var symbols: [Int]

        init(lengths: [Int]) {
            var counts = Array(repeating: 0, count: 16)
            for length in lengths where length > 0 {
                counts[length] += 1
            }
            counts[0] = 0
            var offsets = Array(repeating: 0, count: 16)
            for index in 1..<16 {
                offsets[index] = offsets[index - 1] + counts[index - 1]
            }
            var symbols = Array(repeating: 0, count: lengths.count)
            for (symbol, length) in lengths.enumerated() where length > 0 {
                symbols[offsets[length]] = symbol
                offsets[length] += 1
            }
            self.counts = counts
            self.symbols = symbols
        }

        func decode(_ reader: inout BitReader) -> Int {
            var code = 0
            var first = 0
            var index = 0
            for length in 1..<16 {
                code |= reader.bit()
                let count = counts[length]
                if code - first < count {
                    return symbols[index + code - first]
                }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            return -1
        }
    }

    private static let lengthBase = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtra = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distanceBase = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ]
    private static let distanceExtra = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]

    static func decompress(_ data: Data, expectedSize: Int) throws -> Data {
        var reader = BitReader(bytes: [UInt8](data))
        var output: [UInt8] = []
        output.reserveCapacity(max(expectedSize, 1024))

        var final = 0
        repeat {
            final = reader.bits(1)
            let type = reader.bits(2)
            switch type {
            case 0:
                reader.align()
                guard reader.position + 4 <= reader.bytes.count else {
                    throw ZipError.message("deflate 数据不完整")
                }
                let length = Int(reader.bytes[reader.position]) | (Int(reader.bytes[reader.position + 1]) << 8)
                reader.position += 4
                guard reader.position + length <= reader.bytes.count else {
                    throw ZipError.message("deflate 数据不完整")
                }
                output.append(contentsOf: reader.bytes[reader.position..<(reader.position + length)])
                reader.position += length
            case 1:
                let literal = Huffman(lengths: fixedLiteralLengths)
                let distance = Huffman(lengths: Array(repeating: 5, count: 30))
                try inflateBlock(&reader, literal: literal, distance: distance, output: &output)
            case 2:
                let (literal, distance) = try readDynamicTables(&reader)
                try inflateBlock(&reader, literal: literal, distance: distance, output: &output)
            default:
                throw ZipError.message("deflate 块类型不受支持")
            }
        } while final == 0

        return Data(output)
    }

    private static let fixedLiteralLengths: [Int] = {
        var lengths = Array(repeating: 8, count: 288)
        for index in 144..<256 { lengths[index] = 9 }
        for index in 256..<280 { lengths[index] = 7 }
        return lengths
    }()

    private static func readDynamicTables(_ reader: inout BitReader) throws -> (Huffman, Huffman) {
        let literalCount = reader.bits(5) + 257
        let distanceCount = reader.bits(5) + 1
        let codeCount = reader.bits(4) + 4
        let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
        var codeLengths = Array(repeating: 0, count: 19)
        for index in 0..<codeCount {
            codeLengths[order[index]] = reader.bits(3)
        }
        let codeHuffman = Huffman(lengths: codeLengths)

        var lengths: [Int] = []
        lengths.reserveCapacity(literalCount + distanceCount)
        while lengths.count < literalCount + distanceCount {
            let symbol = codeHuffman.decode(&reader)
            if symbol < 0 { throw ZipError.message("deflate 动态表损坏") }
            if symbol < 16 {
                lengths.append(symbol)
            } else if symbol == 16 {
                guard let last = lengths.last else { throw ZipError.message("deflate 重复码缺少参照") }
                let repeatCount = 3 + reader.bits(2)
                lengths.append(contentsOf: Array(repeating: last, count: repeatCount))
            } else if symbol == 17 {
                let repeatCount = 3 + reader.bits(3)
                lengths.append(contentsOf: Array(repeating: 0, count: repeatCount))
            } else {
                let repeatCount = 11 + reader.bits(7)
                lengths.append(contentsOf: Array(repeating: 0, count: repeatCount))
            }
            if lengths.count > literalCount + distanceCount { break }
        }
        guard lengths.count >= literalCount + distanceCount else {
            throw ZipError.message("deflate 动态表不完整")
        }
        let literal = Huffman(lengths: Array(lengths[0..<literalCount]))
        let distance = Huffman(lengths: Array(lengths[literalCount..<(literalCount + distanceCount)]))
        return (literal, distance)
    }

    private static func inflateBlock(
        _ reader: inout BitReader,
        literal: Huffman,
        distance: Huffman,
        output: inout [UInt8]
    ) throws {
        while true {
            let symbol = literal.decode(&reader)
            if symbol < 0 { throw ZipError.message("deflate 数据损坏") }
            if symbol < 256 {
                output.append(UInt8(symbol))
            } else if symbol == 256 {
                return
            } else {
                let lengthIndex = symbol - 257
                guard lengthIndex < lengthBase.count else { throw ZipError.message("deflate 长度码无效") }
                let length = lengthBase[lengthIndex] + reader.bits(lengthExtra[lengthIndex])
                let distanceSymbol = distance.decode(&reader)
                guard distanceSymbol >= 0, distanceSymbol < distanceBase.count else {
                    throw ZipError.message("deflate 距离码无效")
                }
                let back = distanceBase[distanceSymbol] + reader.bits(distanceExtra[distanceSymbol])
                guard back > 0, back <= output.count else {
                    throw ZipError.message("deflate 距离越界")
                }
                let start = output.count - back
                for index in 0..<length {
                    output.append(output[start + index])
                }
            }
        }
    }
}
