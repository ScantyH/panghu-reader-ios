import Foundation
import UIKit

/// 用户从相册选择的阅读背景图，只保存在本机。
@MainActor
final class ReaderBackgroundStore: ObservableObject {
    static let shared = ReaderBackgroundStore()

    @Published private(set) var image: UIImage?
    /// 自定义背景图是否偏暗（平均亮度 < 0.45）：偏暗时正文自动用浅色字。
    @Published private(set) var isDark = false

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let folder = base.appendingPathComponent("ReaderBackground", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("background.jpg")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL) {
            image = UIImage(data: data)
            isDark = image.map(Self.isDarkImage) ?? false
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

    func save(_ data: Data) {
        guard let image = UIImage(data: data) else { return }
        self.image = image
        self.isDark = Self.isDarkImage(image)
        if let jpeg = UserAvatarStore.resizedJPEG(image, maxSide: 2200, quality: 0.9) {
            try? jpeg.write(to: fileURL, options: .atomic)
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func remove() {
        image = nil
        isDark = false
        try? FileManager.default.removeItem(at: fileURL)
    }
}
