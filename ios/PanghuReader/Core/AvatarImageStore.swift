import UIKit
import CryptoKit

/// 头像预取/下采样缓存：卷页位图不再只靠 URLCache 偶然命中。
/// 只预取 hot/Top-3 头像，批量去重，下采样到约 96px，NSCache 限量。
///
/// 孤岛口径（抢占）：预取是最低优先级后台活，切章/当前章抢占时要能
/// 把已发出的头像请求真取消，而不是等它跑完。同 URL 多批次共享一个
/// 下载任务并按批次引用计数：某批次取消只摘自己，最后一个等待批次
/// 取消才 cancel 共享 Task；还在被别的批次等着的头像不误杀。
@MainActor
final class AvatarImageStore {
    static let shared = AvatarImageStore()

    /// 一次 prefetch 的可取消句柄。cancel() 只摘本批次的等待，
    /// 共享下载还有别的批次在等时继续跑；本批次已下到的头像
    /// 仍会触发一次 onReady（位图已更新，不让 UI 拿旧图）。
    @MainActor
    final class PrefetchHandle {
        fileprivate let batchID: UUID
        private weak var store: AvatarImageStore?
        fileprivate init(batchID: UUID, store: AvatarImageStore) {
            self.batchID = batchID
            self.store = store
        }
        func cancel() { store?.cancelPrefetch(batchID: batchID) }
    }

    private final class Batch {
        var remaining: Set<String>
        var anyLoaded = false
        let onReady: @MainActor () -> Void
        init(remaining: Set<String>, onReady: @escaping @MainActor () -> Void) {
            self.remaining = remaining
            self.onReady = onReady
        }
    }

    private final class Flight {
        let id = UUID()
        var task: Task<Void, Never>?
        /// 等待批次引用计数（按批次 ID 去重）。
        var waiters: Set<UUID> = []
    }

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    private var flights: [String: Flight] = [:]
    private var batches: [UUID: Batch] = [:]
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
    /// 返回可取消句柄（旧调用点可忽略）；同 URL 已在下载时只登记等待，
    /// 不重复发请求。没有要下的头像时不回调、句柄 cancel 为无操作。
    @discardableResult
    func prefetch(urls: [URL], onReady: @escaping @MainActor () -> Void) -> PrefetchHandle {
        let batchID = UUID()
        let handle = PrefetchHandle(batchID: batchID, store: self)
        let unique = Array(Set(urls.map(\.absoluteString))).compactMap(URL.init(string:))
        let wanted = unique.filter { url in
            self.image(for: url) == nil
                && (flights[url.absoluteString] != nil
                    || (failedAt[url.absoluteString].map { Date().timeIntervalSince($0) > 60 } ?? true))
        }
        guard !wanted.isEmpty else { return handle }
        let batch = Batch(remaining: Set(wanted.map(\.absoluteString)), onReady: onReady)
        batches[batchID] = batch
        for url in wanted {
            let key = url.absoluteString
            if let flight = flights[key] {
                flight.waiters.insert(batchID)
                continue
            }
            let flight = Flight()
            flight.waiters.insert(batchID)
            flights[key] = flight
            let flightID = flight.id
            flight.task = Task { [weak self] in
                let image = await Self.download(url)
                guard let self else { return }
                self.finishFlight(key: key, flightID: flightID, image: image)
            }
        }
        return handle
    }

    /// 取消某个 prefetch 批次：只摘本批次等待；某 URL 再无等待批次
    /// 时才 cancel 其共享下载。批次不存在/已结束时无操作（幂等）。
    func cancelPrefetch(batchID: UUID) {
        guard let batch = batches.removeValue(forKey: batchID) else { return }
        for key in batch.remaining {
            guard let flight = flights[key] else { continue }
            flight.waiters.remove(batchID)
            if flight.waiters.isEmpty {
                flights.removeValue(forKey: key)
                flight.task?.cancel()
            }
        }
        if batch.anyLoaded { batch.onReady() }
    }

    /// 取消句柄对应的批次（同 handle.cancel()）。
    func cancelPrefetch(_ handle: PrefetchHandle) {
        cancelPrefetch(batchID: handle.batchID)
    }

    /// 抢占式全清：取消全部预取批次与在途头像下载（当前章开拉前用）。
    /// 已下到的批次仍各回调一次 onReady；被取消的下载不记失败负缓存，
    /// 下次预取照常重试。
    func cancelPrefetch() {
        let pending = batches
        batches.removeAll()
        let running = flights
        flights.removeAll()
        for flight in running.values { flight.task?.cancel() }
        for batch in pending.values where batch.anyLoaded { batch.onReady() }
    }

    private func finishFlight(key: String, flightID: UUID, image: UIImage?) {
        // 被抢占取消后任务才返回：登记已摘除/已被新下载替换，
        // 旧结果不入缓存、不记失败、不惊动新等待者。
        guard let flight = flights[key], flight.id == flightID else { return }
        flights.removeValue(forKey: key)
        if let image {
            cache.setObject(image, forKey: key as NSString, cost: Self.cost(of: image))
            if let url = URL(string: key), let png = image.pngData() {
                try? FileManager.default.createDirectory(
                    at: Self.diskFolder, withIntermediateDirectories: true)
                try? png.write(to: Self.diskURL(for: url), options: .atomic)
            }
            failedAt.removeValue(forKey: key)
        } else if !Task.isCancelled {
            failedAt[key] = Date()
        }
        for batchID in flight.waiters {
            guard let batch = batches[batchID] else { continue }
            if image != nil { batch.anyLoaded = true }
            batch.remaining.remove(key)
            if batch.remaining.isEmpty {
                batches.removeValue(forKey: batchID)
                if batch.anyLoaded { batch.onReady() }
            }
        }
    }

    /// 下载+下采样在后台执行；取消时 URLSession 抛错返回 nil，
    /// finishFlight 靠登记校验区分「被取消」与「真失败」。
    private nonisolated static func download(_ url: URL) async -> UIImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (((response as? HTTPURLResponse)?.statusCode) ?? 200) < 400,
              let image = UIImage(data: data) else {
            return nil
        }
        return Self.downsampled(image)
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
