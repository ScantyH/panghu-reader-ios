import UIKit

extension UIImage {
    /// 把卡片图里接近白色的背景去掉，让底下的液态玻璃背景透出来。
    /// 只处理“接近中性白/浅灰”的像素，保留深色文字和有颜色的图案。
    func removingNearWhiteBackground(threshold: UInt8 = 238) -> UIImage {
        guard let cgImage else { return self }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return self }

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return self }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let t = Int(threshold)
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            // 中性浅色才当背景；彩色卡纸/图片不会被误删。
            if r >= t, g >= t, b >= t,
               max(r, max(g, b)) - min(r, min(g, b)) <= 16 {
                pixels[offset + 3] = 0
            }
        }

        guard let output = context.makeImage() else { return self }
        return UIImage(cgImage: output, scale: scale, orientation: imageOrientation)
    }
}
