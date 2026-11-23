import Foundation
import UIKit

/// 本地模式头像：保存在 Application Support，不随后端走。
@MainActor
final class UserAvatarStore: ObservableObject {
    static let shared = UserAvatarStore()

    @Published private(set) var image: UIImage?

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let folder = base.appendingPathComponent("LocalProfile", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("avatar.jpg")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL), let image = UIImage(data: data) {
            self.image = image
        }
    }

    func save(_ data: Data) {
        let image = UIImage(data: data)
        self.image = image
        // 统一压成较小的 JPEG，避免占用过大
        if let image, let jpeg = Self.resizedJPEG(image, maxSide: 512, quality: 0.85) {
            try? jpeg.write(to: fileURL, options: .atomic)
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func remove() {
        image = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    static func resizedJPEG(_ image: UIImage, maxSide: CGFloat, quality: CGFloat) -> Data? {
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: quality)
    }

    /// 后端头像：setAvatar 存的是 data URL；也兼容普通图片 URL。
    static func image(from avatar: String) -> UIImage? {
        if avatar.hasPrefix("data:image/"),
           let comma = avatar.firstIndex(of: ","),
           let data = Data(base64Encoded: String(avatar[avatar.index(after: comma)...])) {
            return UIImage(data: data)
        }
        return nil
    }

    static func avatarURL(_ avatar: String) -> URL? {
        guard avatar.hasPrefix("http://") || avatar.hasPrefix("https://") else { return nil }
        return URL(string: avatar)
    }
}
