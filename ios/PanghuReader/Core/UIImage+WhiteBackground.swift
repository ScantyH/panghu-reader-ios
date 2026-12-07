import UIKit

extension UIImage {
    /// 把卡片图接近背景色的区域透明化，让玻璃/取样底色透出来。
    /// 只处理接近中性白或与参考底色接近、且位于边缘连通区域的像素，
    /// 避免误删图片内部真实浅色内容；边缘像素做 alpha 羽化，
    /// 透明化时 RGB 与 alpha 一起清零，避免 premultiplied halo。
    /// 大图先下采样到最大显示像素再逐像素处理，避免全分辨率数组。
    func removingNearWhiteBackground(threshold: UInt8 = 232, backgroundColor: UIColor? = nil) -> UIImage {
        let maxDimension: CGFloat = 1600
        let source: UIImage
        if max(size.width * scale, size.height * scale) > maxDimension {
            let ratio = maxDimension / max(size.width * scale, size.height * scale)
            let target = CGSize(width: size.width * ratio, height: size.height * ratio)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            source = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                draw(in: CGRect(origin: .zero, size: target))
            }
        } else {
            source = self
        }
        guard let cgImage = source.cgImage else { return source }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width * height <= 4_000_000 else { return source }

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
        ) else { return source }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let t = Int(threshold)
        var bgR = -1000, bgG = 0, bgB = 0
        if let backgroundColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if backgroundColor.getRed(&r, green: &g, blue: &b, alpha: &a),
               r >= 0.39, g >= 0.39, b >= 0.39 {
                bgR = Int((r * 255).rounded())
                bgG = Int((g * 255).rounded())
                bgB = Int((b * 255).rounded())
            }
        }

        func isBackground(_ index: Int) -> Bool {
            let offset = index * 4
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            let a = Int(pixels[offset + 3])
            if a < 8 { return true }
            let nearNeutral = r >= t && g >= t && b >= t
                && max(r, max(g, b)) - min(r, min(g, b)) <= 28
            let nearReference = bgR >= 0
                && abs(r - bgR) <= 30 && abs(g - bgG) <= 30 && abs(b - bgB) <= 30
            return nearNeutral || nearReference
        }

        // 从四边 flood fill，只透明化与边缘连通的背景区。
        var visited = [Bool](repeating: false, count: width * height)
        var queue: [Int] = []
        queue.reserveCapacity(width * 2 + height * 2)
        for x in 0..<width {
            queue.append(x)
            queue.append((height - 1) * width + x)
        }
        for y in 0..<height {
            queue.append(y * width)
            queue.append(y * width + width - 1)
        }
        var head = 0
        while head < queue.count {
            let index = queue[head]
            head += 1
            guard !visited[index] else { continue }
            visited[index] = true
            guard isBackground(index) else { continue }
            let offset = index * 4
            pixels[offset] = 0
            pixels[offset + 1] = 0
            pixels[offset + 2] = 0
            pixels[offset + 3] = 0
            let x = index % width
            let y = index / width
            if x > 0 { queue.append(index - 1) }
            if x + 1 < width { queue.append(index + 1) }
            if y > 0 { queue.append(index - width) }
            if y + 1 < height { queue.append(index + width) }
        }

        // 边缘羽化：与透明区相邻的浅色像素降 alpha，减少白边。
        let snapshot = pixels
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                let offset = index * 4
                guard snapshot[offset + 3] > 0 else { continue }
                let neighbors = [
                    x > 0 ? index - 1 : index,
                    x + 1 < width ? index + 1 : index,
                    y > 0 ? index - width : index,
                    y + 1 < height ? index + width : index,
                ]
                guard neighbors.contains(where: { snapshot[$0 * 4 + 3] == 0 }) else { continue }
                let r = Int(snapshot[offset])
                let g = Int(snapshot[offset + 1])
                let b = Int(snapshot[offset + 2])
                if min(r, min(g, b)) >= 200 {
                    let alpha = UInt8(Int(snapshot[offset + 3]) / 2)
                    pixels[offset] = UInt8(Int(snapshot[offset]) / 2)
                    pixels[offset + 1] = UInt8(Int(snapshot[offset + 1]) / 2)
                    pixels[offset + 2] = UInt8(Int(snapshot[offset + 2]) / 2)
                    pixels[offset + 3] = alpha
                }
            }
        }

        guard let output = context.makeImage() else { return source }
        return UIImage(cgImage: output, scale: source.scale, orientation: source.imageOrientation)
    }

    /// 把卡片图里高饱和的红/绿徽标像素重映射到当前主题强调色色相。
    /// 后端下发的卡片图自带红「神评」/绿「本章讨论」徽标：去白只能去底色、
    /// 改不了徽标色；这里按色相替换（明度不变，饱和度取两者较小值），
    /// 让徽标跟随阅读背景走——紫底变紫、黄底变黄，绝不写死紫色。
    /// 安全门：只有“白底/透明占比 > 50% 且候选像素 < 不透明像素 20%”
    /// 的图才处理（典型卡片图），否则原图返回，避免误伤图内彩色插画；
    /// 半透明像素（alpha < 200）不动，避免 premultiplied 颜色失真。
    func recoloringBadgePixels(accent: UIColor) -> UIImage {
        let maxDimension: CGFloat = 1600
        let source: UIImage
        if max(size.width * scale, size.height * scale) > maxDimension {
            let ratio = maxDimension / max(size.width * scale, size.height * scale)
            let target = CGSize(width: size.width * ratio, height: size.height * ratio)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            source = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                draw(in: CGRect(origin: .zero, size: target))
            }
        } else {
            source = self
        }
        guard let cgImage = source.cgImage else { return source }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width * height <= 4_000_000 else { return source }

        var accentHue: CGFloat = 0, accentSaturation: CGFloat = 0
        var accentBrightness: CGFloat = 0, accentAlpha: CGFloat = 0
        guard accent.getHue(&accentHue, saturation: &accentSaturation,
                            brightness: &accentBrightness, alpha: &accentAlpha) else { return source }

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
        ) else { return source }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        func hueOf(r: CGFloat, g: CGFloat, b: CGFloat) -> (hue: CGFloat, saturation: CGFloat, value: CGFloat) {
            let maxV = max(r, max(g, b))
            let minV = min(r, min(g, b))
            let delta = maxV - minV
            let saturation: CGFloat = maxV == 0 ? 0 : delta / maxV
            var hue: CGFloat = 0
            if delta > 0 {
                if maxV == r { hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
                else if maxV == g { hue = (b - r) / delta + 2 }
                else { hue = (r - g) / delta + 4 }
                hue /= 6
                if hue < 0 { hue += 1 }
            }
            return (hue, saturation, maxV)
        }

        func isBadgePixel(r: CGFloat, g: CGFloat, b: CGFloat, a: UInt8) -> Bool {
            guard a >= 200 else { return false }
            let (hue, saturation, _) = hueOf(r: r, g: g, b: b)
            guard saturation > 0.35 else { return false }
            let isRed = hue >= 0.95 || hue < 0.08
            let isGreen = hue >= 0.25 && hue < 0.45
            return isRed || isGreen
        }

        // 先计数：白底/透明占比与候选像素占比，决定是否启用重映射。
        var opaqueCount = 0
        var whiteCount = 0
        var candidateCount = 0
        for index in 0..<(width * height) {
            let offset = index * 4
            let a = pixels[offset + 3]
            if a < 8 { whiteCount += 1; continue }
            opaqueCount += 1
            let r = CGFloat(pixels[offset]) / 255
            let g = CGFloat(pixels[offset + 1]) / 255
            let b = CGFloat(pixels[offset + 2]) / 255
            if r >= 0.9 && g >= 0.9 && b >= 0.9 { whiteCount += 1 }
            if isBadgePixel(r: r, g: g, b: b, a: a) { candidateCount += 1 }
        }
        guard opaqueCount > 0,
              Double(whiteCount) / Double(width * height) > 0.5,
              Double(candidateCount) / Double(opaqueCount) < 0.2 else { return source }

        for index in 0..<(width * height) {
            let offset = index * 4
            let a = pixels[offset + 3]
            guard a >= 200 else { continue }
            let r = CGFloat(pixels[offset]) / 255
            let g = CGFloat(pixels[offset + 1]) / 255
            let b = CGFloat(pixels[offset + 2]) / 255
            guard isBadgePixel(r: r, g: g, b: b, a: a) else { continue }
            let (_, saturation, value) = hueOf(r: r, g: g, b: b)
            let newSaturation = min(saturation, accentSaturation)
            let color = UIColor(hue: accentHue, saturation: newSaturation, brightness: value, alpha: 1)
            var nr: CGFloat = 0, ng: CGFloat = 0, nb: CGFloat = 0, na: CGFloat = 0
            guard color.getRed(&nr, green: &ng, blue: &nb, alpha: &na) else { continue }
            pixels[offset] = UInt8((nr * 255).rounded())
            pixels[offset + 1] = UInt8((ng * 255).rounded())
            pixels[offset + 2] = UInt8((nb * 255).rounded())
        }

        guard let output = context.makeImage() else { return source }
        return UIImage(cgImage: output, scale: source.scale, orientation: source.imageOrientation)
    }

    /// 章节级「本章讨论」卡片图识别：后端把整章讨论渲染成一张图下发，图里带一块
    /// 实色绿徽标（本章讨论）；段级神评卡带红徽标，插图没有徽标。必须在徽标重映射
    /// 之前、对原图判断——重映射会把红/绿徽标都改成主题强调色，再也分不出来。
    /// 判定：白底/透明占比 > 50% 且红绿候选像素 < 不透明像素 20%（与
    /// recoloringBadgePixels 同一套“典型卡片图”安全门），绿徽标像素足够多且
    /// 明显多于红徽标像素。绿徽标实测饱和度约 0.21（截图采样），绿阈值取 0.15，
    /// 不能沿用重映射的 0.35，否则这张卡认不出来；用户名也是绿色，但只是细笔画，
    /// 数量级上远少于实色徽标块，靠“绿 ≥ 3× 红”区分。插图一般过不了白底安全门。
    func isChapterDiscussionCardImage() -> Bool {
        let maxDimension: CGFloat = 1600
        let source: UIImage
        if max(size.width * scale, size.height * scale) > maxDimension {
            let ratio = maxDimension / max(size.width * scale, size.height * scale)
            let target = CGSize(width: size.width * ratio, height: size.height * ratio)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            source = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                draw(in: CGRect(origin: .zero, size: target))
            }
        } else {
            source = self
        }
        guard let cgImage = source.cgImage else { return false }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width * height <= 4_000_000 else { return false }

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
        ) else { return false }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        func hueOf(r: CGFloat, g: CGFloat, b: CGFloat) -> (hue: CGFloat, saturation: CGFloat) {
            let maxV = max(r, max(g, b))
            let minV = min(r, min(g, b))
            let delta = maxV - minV
            let saturation: CGFloat = maxV == 0 ? 0 : delta / maxV
            var hue: CGFloat = 0
            if delta > 0 {
                if maxV == r { hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
                else if maxV == g { hue = (b - r) / delta + 2 }
                else { hue = (r - g) / delta + 4 }
                hue /= 6
                if hue < 0 { hue += 1 }
            }
            return (hue, saturation)
        }

        var opaqueCount = 0
        var whiteCount = 0
        var greenCount = 0
        var redCount = 0
        for index in 0..<(width * height) {
            let offset = index * 4
            let a = pixels[offset + 3]
            if a < 8 { whiteCount += 1; continue }
            opaqueCount += 1
            let r = CGFloat(pixels[offset]) / 255
            let g = CGFloat(pixels[offset + 1]) / 255
            let b = CGFloat(pixels[offset + 2]) / 255
            if r >= 0.9 && g >= 0.9 && b >= 0.9 { whiteCount += 1 }
            guard a >= 200 else { continue }
            let (hue, saturation) = hueOf(r: r, g: g, b: b)
            if saturation > 0.15 && hue >= 0.25 && hue < 0.45 {
                greenCount += 1
            } else if saturation > 0.30 && (hue >= 0.95 || hue < 0.08) {
                redCount += 1
            }
        }
        guard opaqueCount > 0,
              Double(whiteCount) / Double(width * height) > 0.5,
              Double(greenCount + redCount) / Double(opaqueCount) < 0.2 else { return false }
        // 徽标块约占图 1%：绝对下限防小图误判，相对下限防大图漏判。
        let minimumGreen = max(400, width * height / 1000)
        return greenCount >= minimumGreen && greenCount >= 3 * redCount
    }
}
