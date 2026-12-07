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

    /// 平均色：与 isDarkImage 同一套 16×16 下采样，只多算 RGB 均值。
    /// 玻璃 tint 与卷页位图卡片取样底色的来源；调用方一律走 GlassTintCache
    /// 后台算好再缓存，不得逐卡片在主线程调这里。
    nonisolated static func averageColor(of image: UIImage) -> UIColor {
        guard let cg = image.cgImage else { return .white }
        guard let context = CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .white }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let data = context.data else { return .white }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var r: Double = 0, g: Double = 0, b: Double = 0
        for i in 0..<256 {
            r += Double(pixels[i * 4]) / 255
            g += Double(pixels[i * 4 + 1]) / 255
            b += Double(pixels[i * 4 + 2]) / 255
        }
        return UIColor(red: r / 256, green: g / 256, blue: b / 256, alpha: 1)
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

/// 背景图位图缓存（PF-35）：按屏幕 3x 尺寸下采样后的位图，供分页绘制复用。
/// 主人明确质量优先——下采样目标 = 按绘制方式覆盖全屏所需的像素尺寸，
/// 以 3x（设备最高倍率）计，绝不为省体积降质；源图小于目标时不放大，
/// 原图直接用。牛皮纸（kraft）是原图平铺，不参与下采样。
/// cost 按像素数 × 4 字节计；上限 64MB，可放多张全屏背景。
enum ReaderBackgroundBitmapCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 8
        return cache
    }()
    private static let lock = NSLock()
    private static var warming = Set<String>()

    /// 已缓存的下采样位图（未命中返回 nil）。读缓存是 O(1)，主线程调用无负担。
    static func bitmap(for image: UIImage, identity: String, targetPoints: CGSize) -> UIImage? {
        guard let pixels = targetPixels(for: image, targetPoints: targetPoints) else { return nil }
        return cache.object(forKey: key(identity: identity, pixels: pixels) as NSString)
    }

    /// 未命中时在后台解码 + 下采样进缓存（Task.detached，不堵主线程）。
    /// 同一 key 只起一个后台任务；完成后不主动刷新界面——下次排版取背景图时
    /// 直接命中（首章首帧可能仍用原图，随后章节/重排即用下采样位图）。
    static func warmBitmap(for image: UIImage, identity: String, targetPoints: CGSize) {
        guard let pixels = targetPixels(for: image, targetPoints: targetPoints) else { return }
        let key = key(identity: identity, pixels: pixels)
        guard cache.object(forKey: key as NSString) == nil else { return }
        lock.lock()
        let inserted = warming.insert(key).inserted
        lock.unlock()
        guard inserted else { return }
        Task.detached(priority: .utility) {
            defer {
                lock.lock()
                warming.remove(key)
                lock.unlock()
            }
            let size = CGSize(width: max(1, Int(pixels.width.rounded())), height: max(1, Int(pixels.height.rounded())))
            guard let result = downsample(image: image, pixelSize: size) else { return }
            cache.setObject(result, forKey: key as NSString, cost: cost(of: result))
        }
    }

    private static func key(identity: String, pixels: CGSize) -> String {
        "\(identity)|\(Int(pixels.width))x\(Int(pixels.height))"
    }

    /// 覆盖全屏所需的像素尺寸（保持原图比例，3x 计）：draw 时背景图按
    /// aspectFill/拉伸铺满全屏，位图至少要覆盖屏宽/屏高方向的 3x 像素才不糊；
    /// 源图小于该尺寸时返回 nil（不放大，原图就是最高清的）。
    private static func targetPixels(for image: UIImage, targetPoints: CGSize) -> CGSize? {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0,
              targetPoints.width > 0, targetPoints.height > 0 else { return nil }
        let scale = max(targetPoints.width * 3 / CGFloat(cg.width),
                        targetPoints.height * 3 / CGFloat(cg.height))
        guard scale < 1 else { return nil }
        return CGSize(width: CGFloat(cg.width) * scale, height: CGFloat(cg.height) * scale)
    }

    /// 后台解码 + 下采样（只在后台线程调用）：UIGraphicsImageRenderer 与
    /// UIImage.draw(in:) 在后台线程使用是标准做法（缩略图生成同款路径），
    /// draw(in:) 会按 imageOrientation 正确处理朝向。
    /// 目标按 3x 计：pointSize = 像素尺寸 / 3，format.scale = 3，
    /// 返回图的 size（pt）即绘制尺寸，draw(in:) 时 1:1，不糊。
    private static func downsample(image: UIImage, pixelSize: CGSize) -> UIImage? {
        let pointSize = CGSize(width: pixelSize.width / 3, height: pixelSize.height / 3)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let renderer = UIGraphicsImageRenderer(size: pointSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: pointSize))
        }
    }

    private static func cost(of image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 0 }
        return cg.width * cg.height * 4
    }
}
