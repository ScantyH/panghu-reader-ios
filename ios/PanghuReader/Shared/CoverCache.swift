import SwiftUI
import UIKit

@MainActor
final class CoverCache {
    static let shared = CoverCache()
    private let memory = NSCache<NSURL, UIImage>()
    private let folder: URL

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        folder = base.appendingPathComponent("CoverImages", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func cached(_ url: URL) -> UIImage? {
        if let image = memory.object(forKey: url as NSURL) { return image }
        if url.isFileURL, let image = UIImage(contentsOfFile: url.path) {
            memory.setObject(image, forKey: url as NSURL)
            return image
        }
        return nil
    }

    func load(_ url: URL) async -> UIImage? {
        if let cached = cached(url) { return cached }
        if url.isFileURL { return nil }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let image = UIImage(data: data) else { return nil }
        memory.setObject(image, forKey: url as NSURL)
        return image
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
            if let cached = CoverCache.shared.cached(url) { image = cached; return }
            image = await CoverCache.shared.load(url)
        }
    }
}
