import UIKit

extension UIImage {
    /// 把卡片图里接近白色的背景去掉，让底下的液态玻璃背景透出来。
    /// 只处理“接近中性白/浅灰”的像素，保留深色文字和有颜色的图案。
    /// 需求 2 放宽判定：阈值 238→232、色差 16→24，偏紫/偏暖的白底
    ///（如淡紫 #EDE0F2 的 g=224＜238）原来会残留；再加 backgroundColor
    /// 分支——与当前主题底色接近的像素（每通道差 ≤28）也当背景去掉，
    /// 否则 tint 底色上的旧白底洗不掉。不传 backgroundColor 时只走中性规则。
    func removingNearWhiteBackground(threshold: UInt8 = 232, backgroundColor: UIColor? = nil) -> UIImage {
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
        var bgR = 0, bgG = 0, bgB = 0
        if let backgroundColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if backgroundColor.getRed(&r, green: &g, blue: &b, alpha: &a) {
                bgR = Int((r * 255).rounded())
                bgG = Int((g * 255).rounded())
                bgB = Int((b * 255).rounded())
                // 深色底（如夜间 #0E0E10）不用主题接近判定：近黑像素多是
                // 正文/线条，洗掉会丢内容；偏色白底只出现在浅色主题。
                if bgR < 100 || bgG < 100 || bgB < 100 { bgR = -1000 }
            } else {
                bgR = -1000
            }
        } else {
            bgR = -1000
        }
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            // 中性浅色才当背景；彩色卡纸/图片不会被误删。
            let nearNeutral = r >= t && g >= t && b >= t
                && max(r, max(g, b)) - min(r, min(g, b)) <= 24
            // 与当前主题底色接近即透明：去 tint 底色上的偏色白底。
            let nearTheme = bgR >= 0
                && abs(r - bgR) <= 28 && abs(g - bgG) <= 28 && abs(b - bgB) <= 28
            if nearNeutral || nearTheme {
                pixels[offset + 3] = 0
            }
        }

        guard let output = context.makeImage() else { return self }
        return UIImage(cgImage: output, scale: scale, orientation: imageOrientation)
    }
}
