import UIKit
import CryptoKit

/// 头像预取/下采样缓存：卷页位图不再只靠 URLCache 偶然命中。
/// 只预取 hot/Top-3 头像，批量去重，下采样到约 96px，NSCache 限量。
@MainActor
final class AvatarImageStore {
    static let shared = AvatarImageStore()

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    private var inFlight = Set<String>()
    private var failedAt: [String: Date] = [:]

    private init() {}

    static func token(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 1.9.157：头像永久落盘缓存（Caches/AvatarCache），只由主人清缓存消失。
    private static var diskFolder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("AvatarCache", isDirectory: true)
    }
    private static func diskURL(for url: URL) -> URL {
        diskFolder.appendingPathComponent(Self.token(for: url) + ".png")
    }

    func image(for url: URL) -> UIImage? {
        if let cached = cache.object(forKey: url.absoluteString as NSString) {
            return cached
        }
        if let data = try? Data(contentsOf: Self.diskURL(for: url)),
           let image = UIImage(data: data) {
            cache.setObject(image, forKey: url.absoluteString as NSString,
                            cost: Self.cost(of: image))
            return image
        }
        if let response = URLCache.shared.cachedResponse(for: URLRequest(url: url)),
           let image = UIImage(data: response.data) {
            let small = Self.downsampled(image)
            cache.setObject(small, forKey: url.absoluteString as NSString,
                            cost: Self.cost(of: small))
            return small
        }
        return nil
    }

    /// 批量预取；全部结束后回调一次（调用方 bump revision 触发位图更新）。
    func prefetch(urls: [URL], onReady: @escaping @MainActor () -> Void) {
        let unique = Array(Set(urls.map(\.absoluteString))).compactMap(URL.init(string:))
        let missing = unique.filter { url in
            self.image(for: url) == nil
                && !inFlight.contains(url.absoluteString)
                && (failedAt[url.absoluteString].map { Date().timeIntervalSince($0) > 60 } ?? true)
        }
        guard !missing.isEmpty else { return }
        for url in missing { inFlight.insert(url.absoluteString) }
        Task {
            await withTaskGroup(of: (String, UIImage?).self) { group in
                for url in missing {
                    group.addTask {
                        var request = URLRequest(url: url)
                        request.timeoutInterval = 10
                        guard let (data, response) = try? await URLSession.shared.data(for: request),
                              (((response as? HTTPURLResponse)?.statusCode) ?? 200) < 400,
                              let image = UIImage(data: data) else {
                            return (url.absoluteString, nil)
                        }
                        return (url.absoluteString, Self.downsampled(image))
                    }
                }
                var anyLoaded = false
                for await (key, image) in group {
                    inFlight.remove(key)
                    if let image {
                        cache.setObject(image, forKey: key as NSString, cost: Self.cost(of: image))
                        if let url = URL(string: key), let png = image.pngData() {
                            try? FileManager.default.createDirectory(
                                at: Self.diskFolder, withIntermediateDirectories: true)
                            try? png.write(to: Self.diskURL(for: url), options: .atomic)
                        }
                        failedAt.removeValue(forKey: key)
                        anyLoaded = true
                    } else {
                        failedAt[key] = Date()
                    }
                }
                if anyLoaded { onReady() }
            }
        }
    }

    private nonisolated static func downsampled(_ image: UIImage) -> UIImage {
        let maxPixel: CGFloat = 96
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        guard max(pixelWidth, pixelHeight) > maxPixel else { return image }
        let ratio = maxPixel / max(pixelWidth, pixelHeight)
        let target = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    private static func cost(of image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }
}

/// 位图/卡片 canonical identity：长度前缀字段 SHA-256，
/// 不再用 src.length、content.prefix、hot.id 代替完整内容。
enum ReaderArtIdentity {
    static func hash(_ fields: [String]) -> String {
        var data = Data()
        for field in fields {
            var count = UInt64(field.utf8.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(Data(field.utf8))
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func comment(_ comment: DpComment, avatarToken: String) -> String {
        hash([
            comment.id, comment.user, comment.avatar, avatarToken,
            comment.content, comment.displayText, String(comment.agree),
            String(comment.time), comment.images.joined(separator: ","),
            comment.audio,
        ])
    }

    static func card(_ card: DpCard, imageToken: String) -> String {
        hash([String(card.paragraph), card.src, card.alt, imageToken])
    }
}
