import UIKit
import CryptoKit

/// 段评卡片图缓存：raw 原图与 cleaned 清洗图两层。
/// cleaned key 含清洗版本 + palette artFill 参考色 + accent 强调色，
/// 换主题/背景不串旧色；raw key 含来源 namespace（resolved URL 去 token
/// 后 hash / data 内容 hash），换主题优先用 raw 本地重洗，不重新下载。
/// 内存按字节计 cost。
@MainActor
final class DpCardImageStore {
    static let shared = DpCardImageStore()
    // clean-v5：清洗链新增徽标重映射（红/绿徽标 → 主题 accent 色相），
    // 旧 cleaned 图必须失效，否则红绿徽标继续显示。
    static let cleaningVersion = "clean-v5"

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    private init() {
        // v5：清洗链改了（新增徽标重映射），首次使用时清掉磁盘旧图；
        // 标志在清理完成后才置位，清理失败下次重试。
        if !UserDefaults.standard.bool(forKey: Self.diskVersionKey) {
            if ReaderCache.clearAllCardImages() {
                UserDefaults.standard.set(true, forKey: Self.diskVersionKey)
            }
        }
    }

    private static let diskVersionKey = "DpCardImageStore.diskVersion.v5"

    private static func byteCost(of image: UIImage) -> Int {
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(1, width * height * 4)
    }

    /// 来源 namespace：data URI 用内容 hash；URL 去掉 token 类 query 后 hash，
    /// 不把 token 写进 key；相对 src 由调用方先 resolve 再传 resolvedURL。
    static func namespace(src: String, resolvedURL: URL?) -> String {
        let seed: String
        if src.hasPrefix("data:") {
            seed = src
        } else if let resolvedURL {
            if var components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false) {
                let filteredQueryItems = components.queryItems?.filter {
                    !["token", "access_token", "auth", "sign", "signature"].contains($0.name.lowercased())
                }
                components.queryItems = filteredQueryItems
                seed = components.url?.absoluteString ?? resolvedURL.absoluteString
            } else {
                seed = resolvedURL.absoluteString
            }
        } else {
            seed = src
        }
        let digest = SHA256.hash(data: Data(seed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func rawKey(namespace: String) -> String { "v4|raw|\(namespace)" }
    static func cleanedKey(namespace: String, reference: UIColor, accent: UIColor? = nil) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        _ = reference.getRed(&r, green: &g, blue: &b, alpha: &a)
        let rgb = [r, g, b].map { String(Int(($0 * 255).rounded())) }.joined(separator: ",")
        // accent 参与清洗结果（徽标重映射），必须进 key，否则换主题会串色。
        let accentRgb: String
        if let accent {
            var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
            _ = accent.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
            accentRgb = [ar, ag, ab].map { String(Int(($0 * 255).rounded())) }.joined(separator: ",")
        } else {
            accentRgb = "-"
        }
        return "v5|cleaned|\(cleaningVersion)|\(rgb)|\(accentRgb)|\(namespace)"
    }

    func rawImage(namespace: String) -> UIImage? { image(forKey: Self.rawKey(namespace: namespace)) }
    func cleanedImage(namespace: String, reference: UIColor, accent: UIColor? = nil) -> UIImage? {
        image(forKey: Self.cleanedKey(namespace: namespace, reference: reference, accent: accent))
    }
    func setRaw(_ image: UIImage, namespace: String) {
        set(image, forKey: Self.rawKey(namespace: namespace))
    }
    func setCleaned(_ image: UIImage, namespace: String, reference: UIColor, accent: UIColor? = nil) {
        set(image, forKey: Self.cleanedKey(namespace: namespace, reference: reference, accent: accent))
    }

    /// 章节级「本章讨论」卡片图分类（只取决于原图，与主题无关）：由
    /// DpCardImageLoader.load 在拿到原图时算一次，1 字节落盘 sidecar；
    /// cleaned 命中时直接读，不再扫像素。key 与 cleaned key 分开，不随主题变；
    /// v5 清盘时 sidecar 与卡片图一并清掉（同 cardimg- 前缀），下次加载重算。
    /// nil = 从未分类（图片未走过新版 load，或原图不可用），调用方按“不是
    /// 章节卡”放行，不静默藏卡。
    private var chapterCardFlags: [String: Bool] = [:]

    static func chapterCardKey(namespace: String) -> String { "v1|chapter-card|\(namespace)" }

    func isChapterDiscussionCard(namespace: String) -> Bool? {
        if let cached = chapterCardFlags[namespace] { return cached }
        guard let data = ReaderCache.loadCardImageData(key: Self.chapterCardKey(namespace: namespace)),
              let byte = data.first else { return nil }
        let value = byte != 0
        chapterCardFlags[namespace] = value
        return value
    }

    func setChapterDiscussionCard(_ value: Bool, namespace: String) {
        chapterCardFlags[namespace] = value
        ReaderCache.saveCardImageData(key: Self.chapterCardKey(namespace: namespace), data: Data([value ? UInt8(1) : UInt8(0)]))
    }

    private func image(forKey key: String) -> UIImage? {
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let data = ReaderCache.loadCardImageData(key: key),
              let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key as NSString, cost: Self.byteCost(of: image))
        return image
    }

    private func set(_ image: UIImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString, cost: Self.byteCost(of: image))
        Task.detached(priority: .utility) {
            guard let data = image.pngData() else { return }
            ReaderCache.saveCardImageData(key: key, data: data)
        }
    }
}
