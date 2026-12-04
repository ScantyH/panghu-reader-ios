import UIKit

/// 已下载/已渲染过的段评卡片原图，跨章节共享。
/// 预加载时提前把卡片图放进这里，真正打开章节时可以直接同步组版，避免先无卡片排版再重排。
@MainActor
final class DpCardImageStore {
    static let shared = DpCardImageStore()
    private var images: [String: UIImage] = [:]

    private init() {}

    func image(for src: String) -> UIImage? {
        images[src]
    }

    func set(_ image: UIImage, for src: String) {
        images[src] = image
    }
}
