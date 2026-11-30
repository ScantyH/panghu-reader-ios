import Foundation
import Compression

enum SourceImportSupport {
    static let maxBytes = 50 * 1024 * 1024

    static func normalized(_ data: Data) -> Data? {
        guard data.count <= maxBytes else { return nil }
        var payload = data
        if payload.count >= 2, payload[0] == 0x1f, payload[1] == 0x8b {
            guard let decompressed = gunzip(payload), decompressed.count <= maxBytes else { return nil }
            payload = decompressed
        }
        // 去 UTF-8 BOM
        if payload.count >= 3, payload[0] == 0xEF, payload[1] == 0xBB, payload[2] == 0xBF {
            payload = payload.dropFirst(3)
        }
        return payload
    }

    static func objects(_ json: Any) -> [Any] {
        if let array = json as? [Any] { return array }
        if let dict = json as? [String: Any] {
            for key in ["bookSources", "sources", "subscriptions", "books", "data"] {
                if let array = dict[key] as? [Any] { return array }
            }
            if dict["bookSourceUrl"] != nil { return [dict] }
        }
        return []
    }

    private static func gunzip(_ data: Data) -> Data? {
        // gzip 头通常是 10 字节，尾部 8 字节；用 zlib raw deflate 解压。
        guard data.count > 18 else { return nil }
        let payload = data.dropFirst(10).dropLast(8)
        var capacity = max(64 * 1024, payload.count * 6)
        while capacity <= maxBytes * 2 {
            var output = Data(count: capacity)
            let written = output.withUnsafeMutableBytes { destination -> Int in
                guard let dest = destination.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return payload.withUnsafeBytes { source -> Int in
                    guard let src = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dest, capacity,
                        src, payload.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0 {
                output.removeSubrange(written..<output.count)
                return output
            }
            capacity *= 2
        }
        return nil
    }
}
