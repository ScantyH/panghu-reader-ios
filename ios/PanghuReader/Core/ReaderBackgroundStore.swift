import Foundation
import UIKit
import CryptoKit

/// 用户从相册选择的阅读背景图，只保存在本机。
@MainActor
final class ReaderBackgroundStore: ObservableObject {
    static let shared = ReaderBackgroundStore()

    @Published private(set) var image: UIImage?
    /// 自定义背景图是否偏暗（平均亮度 < 0.45）：偏暗时正文自动用浅色字。
    @Published private(set) var isDark = false
    /// 自定义背景图的稳定身份（TH-L5）：文件内容 SHA-256 前 16 位十六进制。
    /// 旧实现用 UIImage.hashValue（对象标识、重启后变化），重启必致缓存失效重排；
    /// 内容哈希只在图真正换了时才变。无图时为 "custom-none"。
    @Published private(set) var stableKey = "custom-none"

    /// 文件内容哈希：取 SHA-256 前 16 位十六进制，足够区分不同图片。
    nonisolated static func stableKey(for data: Data) -> String {
        "custom-" + SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 背景文件按格式分名存放（TH-L4：质量优先，原图原格式保存，不转 JPEG、不缩放）。
    private static let fileNames = ["background.png", "background.jpg", "background.heic"]

    private var folderURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let folder = base.appendingPathComponent("ReaderBackground", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// 已存的背景文件：按 png/jpg/heic 顺序找第一个存在的文件；都没有返回 nil。
    /// 兼容旧版只存 background.jpg 的用户。
    private var storedFileURL: URL? {
        Self.fileNames.map { folderURL.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 按文件头判断原格式：PNG / JPEG / HEIC；未知格式沿用旧名 background.jpg
    ///（UIImage 仍可解码，只是扩展名不精确）。
    private static func fileName(for data: Data) -> String {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "background.png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "background.jpg" }
        if data.count > 11,
           data[4] == 0x66, data[5] == 0x74, data[6] == 0x79, data[7] == 0x70,
           data[8] == 0x68 || data[8] == 0x6D {
            return "background.heic"
        }
        return "background.jpg"
    }

    private init() {
        if let url = storedFileURL, let data = try? Data(contentsOf: url) {
            image = UIImage(data: data)
            if image == nil {
                // TH-L6：文件存在但解不出图（写盘一半/损坏），删掉坏文件，
                // 不留“有文件、无图”的脏状态；标志复位由 ReaderView.onAppear 接手。
                try? FileManager.default.removeItem(at: url)
            } else {
                isDark = Self.isDarkImage(image!)
                stableKey = Self.stableKey(for: data)
            }
        }
    }

    /// 平均亮度（Rec.709）：缩到 16×16 取样，< 0.45 判为暗图。
    nonisolated static func isDarkImage(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return false }
        guard let context = CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let data = context.data else { return false }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var total: Double = 0
        for i in 0..<256 {
            let r = Double(pixels[i * 4]) / 255
            let g = Double(pixels[i * 4 + 1]) / 255
            let b = Double(pixels[i * 4 + 2]) / 255
            total += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return total / 256 < 0.45
    }

    /// 保存自定义背景图；成功返回 true，图片损坏或写盘失败返回 false（TH-M5，
    /// 调用方据此提示用户，失败时不发布半截状态：旧图仍在，不静默丢图）。
    /// TH-L4：原图原数据保存（不转 JPEG、不缩放、不改格式），主人已明确质量优先。
    @discardableResult
    func save(_ data: Data) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        let target = folderURL.appendingPathComponent(Self.fileName(for: data))
        do {
            try data.write(to: target, options: .atomic)
        } catch {
            return false
        }
        // 只留一份：删掉其它格式的旧文件，避免多文件并存、读取歧义。
        for name in Self.fileNames where name != target.lastPathComponent {
            try? FileManager.default.removeItem(at: folderURL.appendingPathComponent(name))
        }
        self.image = image
        self.isDark = Self.isDarkImage(image)
        self.stableKey = Self.stableKey(for: data)
        return true
    }

    func remove() {
        image = nil
        isDark = false
        stableKey = "custom-none"
        for name in Self.fileNames {
            try? FileManager.default.removeItem(at: folderURL.appendingPathComponent(name))
        }
    }
}
