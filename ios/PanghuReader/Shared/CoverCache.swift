import SwiftUI
import UIKit
import ImageIO
import CryptoKit

/// PF-12：封面缓存。以前全尺寸原图在主线程解码、无缩放、无内存上限、
/// 无磁盘落盘、无在途去重，缓存 key 还带 token（换 token 全失效）。
/// 现在：按显示尺寸下采样（最大边 420px，覆盖 3x 屏上最大的 112pt 封面）、
/// 解码/下载都在后台线程、缩略图进 NSCache（80MB，按像素计 cost）+
/// CoverImages 磁盘缓存（去 token 后的 URL 做 SHA-256 key，存降采样后的
/// JPEG，200MB / 500 个文件上限，LRU 清理）、同一 URL 在途只发一次请求。
@MainActor
final class CoverCache {
    static let shared = CoverCache()
    private let memory = NSCache<NSURL, UIImage>()
    private let folder: URL
    /// 在途请求去重表：key = 去 token 后 URL 的 SHA-256。
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    /// 1.9.142 高清封面独立内存缓存（封面放大动画全屏用，不落盘）：
    /// 缩略图最大边 420px 放大到全屏必糊，动画中异步换原图（上限
    /// 1400px）。单张约 10MB，上限 60MB。
    private let hiResMemory = NSCache<NSURL, UIImage>()
    private var hiResInFlight: [String: Task<UIImage?, Never>] = [:]
    /// 1.9.144 A：动画用图钉住表——最近打开过的约 4 本封面（缩略+
    /// 高清）强引用驻留，不被 NSCache 内存压力逐出。多点几次开合
    /// 阅读器制造内存压力时，动画取图不再落到灰字占位。
    private var pinned: [(key: String, thumb: UIImage?, hiRes: UIImage?)] = []
    private static let pinLimit = 4

    /// 把一本书的封面图钉住（打开/关闭动画与 load 成功时调用）。
    func pin(url: URL, thumb: UIImage? = nil, hiRes: UIImage? = nil) {
        let key = Self.cacheKey(for: url)
        if let i = pinned.firstIndex(where: { $0.key == key }) {
            var entry = pinned.remove(at: i)
            if let thumb { entry.thumb = thumb }
            if let hiRes { entry.hiRes = hiRes }
            pinned.append(entry)
        } else {
            pinned.append((key, thumb, hiRes))
        }
        while pinned.count > Self.pinLimit { pinned.removeFirst() }
    }

    func pinnedImage(for url: URL) -> UIImage? {
        let key = Self.cacheKey(for: url)
        guard let entry = pinned.first(where: { $0.key == key }) else { return nil }
        return entry.hiRes ?? entry.thumb
    }

    /// 封面磁盘缓存目录（存储页统计/清理用，与 init 同口径）。
    nonisolated static var diskFolder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("CoverImages", isDirectory: true)
    }

    nonisolated static func diskBytes() -> Int64 {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: diskFolder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.reduce(0) { total, url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return total }
            return total + Int64(values.fileSize ?? 0)
        }
    }

    /// 清封面缓存：磁盘文件 + 内存/高清/钉住表一并清（钉住不清，
    /// 清完打开动画还会拿旧图，与「已清除」口径不符）。
    func clearAll() {
        memory.removeAllObjects()
        hiResMemory.removeAllObjects()
        pinned.removeAll()
        try? FileManager.default.removeItem(at: Self.diskFolder)
        try? FileManager.default.createDirectory(
            at: Self.diskFolder, withIntermediateDirectories: true)
    }

    /// 内存上限 80MB；磁盘上限 200MB / 500 个文件。
    private static let memoryLimit = 80 * 1024 * 1024
    private static let diskLimitBytes: Int64 = 200 * 1024 * 1024
    private static let diskLimitCount = 500
    /// 下采样最大边：书架最大封面 112pt，3x = 336px，留余量取 420。
    private static let maxPixelSize = 420

    private init() {
        memory.totalCostLimit = Self.memoryLimit
        hiResMemory.totalCostLimit = 60 * 1024 * 1024
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        folder = base.appendingPathComponent("CoverImages", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // MARK: - key：去掉 token 参数，只按图片地址区分

    /// 去掉 `token` 查询参数后的 URL 字符串（同一设备单用户，封面按地址区分不会串）。
    static func strippedString(for url: URL) -> String {
        if url.isFileURL { return url.path }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.queryItems = components.queryItems?.filter { $0.name != "token" }
        return components.url?.absoluteString ?? url.absoluteString
    }

    /// 磁盘缓存 key：去 token 后 URL 的 SHA-256。
    static func cacheKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(strippedString(for: url).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func memoryKey(for url: URL) -> NSURL {
        NSURL(string: Self.strippedString(for: url)) ?? (url as NSURL)
    }

    private func diskURL(forKey key: String) -> URL {
        folder.appendingPathComponent(key + ".jpg")
    }

    // MARK: - 读

    /// 只查内存：同步、无 IO，CachedCoverImage 的快路径。
    /// 1.9.144 A：钉住表优先，内存被逐出也不丢动画用图。
    func cached(_ url: URL) -> UIImage? {
        pinnedImage(for: url) ?? memory.object(forKey: memoryKey(for: url))
    }

    /// 1.9.144 A：同步磁盘兜底——内存未命中时读盘上 420px 缩略图
    /// （单文件 JPEG 解码约 5–20ms，动画第一帧可接受），命中即钉住。
    /// 盘上有图永不占位；真无图才返回 nil 走占位+异步补图。
    func cachedFromDisk(_ url: URL) -> UIImage? {
        if let image = cached(url) { return image }
        let file = diskURL(forKey: Self.cacheKey(for: url))
        guard let data = try? Data(contentsOf: file),
              let image = UIImage(data: data) else { return nil }
        memory.setObject(image, forKey: memoryKey(for: url), cost: Self.cost(of: image))
        pin(url: url, thumb: image)
        return image
    }

    func load(_ url: URL) async -> UIImage? {
        if let image = cached(url) { return image }
        let key = Self.cacheKey(for: url)
        if let existing = inFlight[key] { return await existing.value }
        let folder = folder
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            await Self.fetch(url: url, key: key, folder: folder)
        }
        inFlight[key] = task
        let image = await task.value
        inFlight.removeValue(forKey: key)
        if let image {
            memory.setObject(image, forKey: memoryKey(for: url), cost: Self.cost(of: image))
            pin(url: url, thumb: image)
        }
        return image
    }

    /// 1.9.142：高清封面（最大边 1400px）——封面放大动画全屏显示用。
    /// 磁盘里存的已是 420px 缩略图，高清必须回源下载或读本地文件原图；
    /// 只进独立内存缓存、不落盘。取不到返回 nil，动画层保持缩略图。
    func loadHiRes(_ url: URL) async -> UIImage? {
        if let image = hiResMemory.object(forKey: memoryKey(for: url)) { return image }
        let key = Self.cacheKey(for: url)
        if let existing = hiResInFlight[key] { return await existing.value }
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            await Self.fetchHiRes(url: url)
        }
        hiResInFlight[key] = task
        let image = await task.value
        hiResInFlight.removeValue(forKey: key)
        if let image {
            hiResMemory.setObject(image, forKey: memoryKey(for: url), cost: Self.cost(of: image))
            pin(url: url, hiRes: image)
        }
        return image
    }

    private nonisolated static func fetchHiRes(url: URL) async -> UIImage? {
        if url.isFileURL {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return downsampledImage(from: data, maxPixelSize: 1400)
        }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
        return downsampledImage(from: data, maxPixelSize: 1400)
    }

    private static func cost(of image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 0 }
        return cg.width * cg.height * 4
    }

    /// 后台取图：磁盘缓存 → 本地文件解码 → 远程下载，全部下采样后返回。
    /// 磁盘里存的就是降采样后的缩略图，命中时直接解码，不再二次下采样。
    private nonisolated static func fetch(url: URL, key: String, folder: URL) async -> UIImage? {
        let diskURL = folder.appendingPathComponent(key + ".jpg")
        if let data = try? Data(contentsOf: diskURL),
           let image = UIImage(data: data) {
            return image
        }
        if url.isFileURL {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return downsampledImage(from: data, maxPixelSize: maxPixelSize)
        }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let image = downsampledImage(from: data, maxPixelSize: maxPixelSize) else { return nil }
        // 落盘：缩略图 JPEG + LRU 清理（超限才扫目录）。
        if let jpeg = image.jpegData(compressionQuality: 0.85) {
            try? jpeg.write(to: diskURL, options: .atomic)
            enforceDiskLimit(folder: folder)
        }
        return image
    }

    /// 按显示尺寸下采样（CGImageSource 缩略图，带方向修正）；失败时回落原图。
    private nonisolated static func downsampledImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }

    /// 磁盘超限时按修改时间删最旧的，直到总量/数量都回落到上限内。
    private nonisolated static func enforceDiskLimit(folder: URL) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var total: Int64 = 0
        var infos: [(url: URL, size: Int64, modified: Date)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize else { continue }
            total += Int64(size)
            infos.append((url, Int64(size), values.contentModificationDate ?? .distantPast))
        }
        guard total > diskLimitBytes || infos.count > diskLimitCount else { return }
        infos.sort { $0.modified < $1.modified }
        for info in infos {
            guard total > diskLimitBytes || infos.count > diskLimitCount else { break }
            if (try? FileManager.default.removeItem(at: info.url)) != nil {
                total -= info.size
                infos.removeAll { $0.url == info.url }
            }
        }
    }
}

struct CachedCoverImage: View {
    let url: URL?
    let name: String

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color(uiColor: .secondarySystemFill)
                    Text(String(name.prefix(6)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(6)
                }
            }
        }
        .task(id: url) {
            guard let url else { image = nil; return }
            // 1.9.144 A：先同步查内存/磁盘，避免回书架瞬间灰字闪烁。
            if let cached = CoverCache.shared.cachedFromDisk(url) { image = cached; return }
            image = await CoverCache.shared.load(url)
        }
    }
}
