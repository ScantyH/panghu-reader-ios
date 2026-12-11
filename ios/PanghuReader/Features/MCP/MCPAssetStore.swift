import Foundation

/// MCP 上传的素材库（1.9.105，第 21 条）。
/// 存 Application Support/PanghuReader/MCPAssets/，原字节保存，不转格式；
/// 素材引用口径与模板一致：`url(asset:名称)`。
/// 读/写书源、改主题用的不是这里——这里只管文件落盘与重名处理。
@MainActor
enum MCPAssetStore {
    static let maxBytes = 5 * 1024 * 1024

    enum AssetError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    private nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("PanghuReader/MCPAssets", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 模板同款文件名校验：最多 120 字符，不能以点开头，不能含路径分隔符、
    /// 空白、控制字符、引号、括号或百分号转义。
    static func validateName(_ name: String) throws {
        guard !name.isEmpty else { throw AssetError.message("文件名为空") }
        guard name.count <= 120 else { throw AssetError.message("文件名超过 120 个字符") }
        guard !name.hasPrefix(".") else { throw AssetError.message("文件名不能以点开头") }
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:()")
            .union(.whitespacesAndNewlines)
            .union(.controlCharacters)
        guard name.rangeOfCharacter(from: bad) == nil else {
            throw AssetError.message("文件名不能包含路径分隔符、空白、控制字符、引号、括号或 %")
        }
    }

    /// base64 或 `data:` 地址 → 原始字节；同名自动改名（name-2.ext）。
    /// 返回实际落盘的文件名、字节数和引用。
    static func put(name: String, data: String) throws -> (name: String, size: Int, reference: String) {
        try validateName(name)
        var text = data.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = text.firstIndex(of: ","),
           text.hasPrefix("data:"),
           text[..<comma].contains(";base64") {
            text = String(text[text.index(after: comma)...])
        }
        guard let bytes = Data(base64Encoded: text, options: [.ignoreUnknownCharacters]),
              !bytes.isEmpty else {
            throw AssetError.message("内容不是有效的 base64")
        }
        guard bytes.count <= maxBytes else {
            throw AssetError.message("文件超过 5 MiB")
        }
        let dir = directory
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var fileName = name
        var suffix = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(fileName).path) {
            fileName = ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
            suffix += 1
        }
        do {
            try bytes.write(to: dir.appendingPathComponent(fileName), options: [.atomic])
        } catch {
            throw AssetError.message("素材写盘失败：\(error.localizedDescription)")
        }
        return (name: fileName, size: bytes.count, reference: "url(asset:\(fileName))")
    }

    nonisolated static func fileURL(for name: String) -> URL {
        directory.appendingPathComponent(name)
    }
}
