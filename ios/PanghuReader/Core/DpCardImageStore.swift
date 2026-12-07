import UIKit
import CryptoKit

/// 已下载/已渲染过的段评卡片原图，跨章节共享。
/// 预加载时提前把卡片图放进这里，真正打开章节时可以直接同步组版，避免先无卡片排版再重排。
///
/// PF-19：改用 NSCache（countLimit/totalCostLimit，按像素数计 cost），
/// 内存紧张时系统自动逐出，不再是无上限的普通字典；逐出后下次进章
/// 重新下载，可能再次出现一次“无卡片版先排”的重排，是可接受的 trade-off。
/// 原图同时落磁盘（ReaderCache 文件层），杀进程后仍命中；磁盘清理复用
/// AppCache.enforceLimitIfNeeded（按修改时间逐出）。
/// data: URI 的 key 改用内容 SHA-256，不再把整段 base64 正文（可达数百
/// KB～MB）直接当字典 key。
@MainActor
final class DpCardImageStore {
    static let shared = DpCardImageStore()

    /// 最多 100 张；按像素数计 cost，上限 40M 像素（RGBA 约 160MB）。
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 100
        cache.totalCostLimit = 40_000_000
        return cache
    }()

    private init() {}

    /// 像素数：NSCache cost 按像素数计。
    private static func pixelCost(of image: UIImage) -> Int {
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(1, width * height)
    }

    /// data: URI 的 key：整段 base64 正文直接当 key 既占内存又拖慢哈希；
    /// 改用内容 SHA-256（复用 ReaderBackgroundStore.stableKey 的思路，
    /// 这里对整个 src 字符串哈希——src 本身就是内容）。普通 URL 本来就短，
    /// 直接用原 src。set/image 两侧共用同一换算，调用方不用改。
    private static func storeKey(for src: String) -> String {
        guard src.hasPrefix("data:") else { return src }
        let digest = SHA256.hash(data: Data(src.utf8))
        return "data-sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 内存命中即返回；未命中时同步读一次磁盘（ReaderCache 文件层，
    /// 小文件同步读，与 ReaderCache.loadDP 同模式），命中则回填内存。
    func image(for src: String) -> UIImage? {
        let key = Self.storeKey(for: src)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let data = ReaderCache.loadCardImageData(key: key),
              let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key as NSString, cost: Self.pixelCost(of: image))
        return image
    }

    /// 写穿：先写内存，再异步落磁盘（后台编码 + 写盘，不阻塞主线程）。
    func set(_ image: UIImage, for src: String) {
        let key = Self.storeKey(for: src)
        cache.setObject(image, forKey: key as NSString, cost: Self.pixelCost(of: image))
        Task.detached(priority: .utility) {
            guard let data = image.pngData() else { return }
            ReaderCache.saveCardImageData(key: key, data: data)
        }
    }
}
