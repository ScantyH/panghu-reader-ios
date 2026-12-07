import SwiftUI
import UIKit

enum CurlPageKind: Equatable {
    case text
    case comments
}

/// 一页正文。页码、字符偏移都来自整章唯一的 NSLayoutManager，
/// 每页只记录自己要绘制的字形范围和顶部位置，不再二次排版。
struct CurlPage {
    let kind: CurlPageKind
    let glyphRange: NSRange
    let pageTop: CGFloat
    let start: Int
    let paragraph: Int

    static func comments(start: Int, paragraph: Int) -> CurlPage {
        CurlPage(
            kind: .comments,
            glyphRange: NSRange(location: 0, length: 0),
            pageTop: 0,
            start: start,
            paragraph: paragraph
        )
    }
}

/// 整章排版结果：文字、附件、分页都共用这一份 layout manager。
/// 翻页时只是换一个字形范围绘制，布局本身不重算，所以页与页之间不可能跳字。
final class CurlChapterLayout {
    let storage: NSTextStorage
    let layoutManager: NSLayoutManager
    let textContainer: NSTextContainer
    let textInsets: UIEdgeInsets
    let theme: ReaderTheme
    let backgroundImage: UIImage?
    let backgroundDim: Double
    let pages: [CurlPage]
    let textLength: Int
    /// 第一页顶部给浮层大章节名留的高度；只有第一页正文的绘制/命中换算要多让出这一截。
    let firstPageTitleReserve: CGFloat

    private func isFirstTextPage(_ page: CurlPage) -> Bool {
        guard page.kind == .text,
              let first = pages.first(where: { $0.kind == .text }) else { return false }
        return page.start == first.start && page.glyphRange == first.glyphRange
    }

    /// 这一页正文第一行的实际顶部：第一页在常规上边距之外再加标题预留。
    func topInset(for page: CurlPage) -> CGFloat {
        textInsets.top + (isFirstTextPage(page) ? firstPageTitleReserve : 0)
    }

    /// 分页只决定“这一页装哪些行”；绘制时把这一页的剩余高度平均摊到行与行之间，
    /// 使第一行贴住上边距、最后一行贴住下边距。这样页首、页底基线都稳定，
    /// 不会再把段距余量堆到页首或页底。
    struct RenderedLine {
        let glyphRange: NSRange
        let rect: CGRect
    }

    func renderedLines(for page: CurlPage) -> [RenderedLine] {
        guard page.glyphRange.length > 0 else { return [] }
        var lines: [RenderedLine] = []
        layoutManager.enumerateLineFragments(forGlyphRange: page.glyphRange) { rect, _, _, glyphRange, _ in
            lines.append(RenderedLine(glyphRange: glyphRange, rect: rect))
        }
        return lines
    }

    /// 行间距均摊量：调用方把已枚举好的行列表传进来（PF-38），不要在这里
    /// 再枚举一次——draw 原来每页对同一字形范围枚举两次。
    func lineGapExtra(for page: CurlPage, lines: [RenderedLine], boundsHeight: CGFloat) -> CGFloat {
        // 本章最后一页正文保持顶部自然排列，底部可以留白；
        // 否则只有几行时会被拉成整页分散对齐。
        if isLastTextPage(page) { return 0 }
        guard lines.count > 1,
              let first = lines.first,
              let last = lines.last else { return 0 }
        let available = max(0, boundsHeight - topInset(for: page) - textInsets.bottom)
        let contentHeight = max(0, last.rect.maxY - first.rect.minY)
        return max(0, (available - contentHeight) / CGFloat(lines.count - 1))
    }

    private func isLastTextPage(_ page: CurlPage) -> Bool {
        guard page.kind == .text,
              let last = pages.last(where: { $0.kind == .text }) else { return false }
        return page.start == last.start && page.glyphRange == last.glyphRange
    }

    /// 把屏幕坐标换算回 TextKit 容器坐标，供段评气泡/链接点击使用。
    /// 分页宽度和页面实际宽度不一致时，把多出来的水平空间平均分到左右，
    /// 避免左边固定、右边多出一截。
    func horizontalOffset(for boundsWidth: CGFloat) -> CGFloat {
        let available = max(1, boundsWidth - textInsets.left - textInsets.right)
        let extra = available - textContainer.size.width
        return textInsets.left + max(0, extra / 2)
    }

    func containerPoint(for point: CGPoint, page: CurlPage,
                        boundsWidth: CGFloat, boundsHeight: CGFloat) -> CGPoint {
        let left = horizontalOffset(for: boundsWidth)
        let top = topInset(for: page)
        let lines = renderedLines(for: page)
        guard let first = lines.first else {
            return CGPoint(x: point.x - left, y: point.y - top)
        }
        let gap = lineGapExtra(for: page, lines: lines, boundsHeight: boundsHeight)
        let contentTop = first.rect.minY
        for (offset, line) in lines.enumerated() {
            let minY = top + (line.rect.minY - contentTop) + CGFloat(offset) * gap
            let maxY = minY + line.rect.height
            if point.y >= minY, point.y <= maxY {
                return CGPoint(
                    x: point.x - left,
                    y: line.rect.minY + (point.y - minY)
                )
            }
        }
        return CGPoint(x: point.x - left, y: point.y - top)
    }

    /// 背景只影响绘制、不影响分页（PF-09）：同一份排版换背景时，
    /// 复用同一份 storage/layoutManager/textContainer/pages，只换背景字段，不重新分页。
    func withBackground(image: UIImage?, dim: Double) -> CurlChapterLayout {
        CurlChapterLayout(
            storage: storage,
            layoutManager: layoutManager,
            textContainer: textContainer,
            textInsets: textInsets,
            theme: theme,
            backgroundImage: image,
            backgroundDim: dim,
            pages: pages,
            firstPageTitleReserve: firstPageTitleReserve
        )
    }

    init(
        storage: NSTextStorage,
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        textInsets: UIEdgeInsets,
        theme: ReaderTheme,
        backgroundImage: UIImage?,
        backgroundDim: Double,
        pages: [CurlPage],
        firstPageTitleReserve: CGFloat = 0
    ) {
        self.storage = storage
        self.layoutManager = layoutManager
        self.textContainer = textContainer
        self.textInsets = textInsets
        self.theme = theme
        self.backgroundImage = backgroundImage
        self.backgroundDim = backgroundDim
        self.pages = pages
        self.textLength = storage.length
        self.firstPageTitleReserve = firstPageTitleReserve
    }
}

struct CurlPageConfig {
    var fontSize: Double
    var lineHeight: Double
    var paragraphSpacing: Double
    var firstLineIndent: Double
    var alignment: String
    var fontName: String
    var letterSpacing: Double = 0
    var theme: ReaderTheme
    var textInsets: UIEdgeInsets = UIEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
    var title: String = ""
    var titleFontSize: Double = 24
    /// 第一页顶部为浮层大章节名预留的高度（pt）。大标题已移出正文文本流，
    /// 改由 ReaderView 的浮层在与小章节名 HUD 相同的左上坐标绘制；
    /// 第一页正文整体下移这个高度、少排对应行数，避免与浮层标题重叠。
    /// title 不再拼进正文（makeAttributed 的标题样式因此不会命中），
    /// 字段保留只为兼容既有缓存 key 组成。
    var firstPageTitleReserve: CGFloat = 0
    var backgroundImage: UIImage? = nil
    var backgroundDim: Double = 0
    /// 背景身份（ReaderView.readerBackgroundKey，与 GlassTintCache 共用）：
    /// 卷页气泡/卡片取样底色的缓存 key；只进位图颜色，不进分页几何。
    var backgroundKey: String = ""
    /// 段落序号 → 神评论卡片图（卷页模式把卡片渲染成附件插在正文里）
    var inlineCardImages: [Int: UIImage] = [:]
    /// 单张卡片附件的高度上限（pt）：超过就按页高切成多片（RC-L2）。
    /// 0 表示不切片；CurlPaginator.layout 会按分页尺寸算出该值。
    /// 它由尺寸/标题预留/行高导出（这三项已在分页缓存 key 里），不单独进 key。
    var maxCardAttachmentHeight: CGFloat = 0
    /// 段落序号 → 卡片身份（段评卡片图地址哈希 / 神评 id）：同一段的卡片内容
    /// 或图换了、高度变了，分页键必须变，否则命中旧分页、卡片按旧高度排版被裁剪。
    var inlineCardKeys: [Int: String] = [:]
    /// 本章还有卡片图没加载完：这次排的是无卡片版，不要写入磁盘缓存，
    /// 否则图到了之后还可能命中这份无卡片分页。
    var cardsPending: Bool = false
    var inlineCardWidth: CGFloat = 0
    /// 固定行数分页：按行高把每页切成相同行数，保证每页首/末行在同一基线。
    var fixedLineCount: Bool = true

    var font: UIFont {
        if !fontName.isEmpty, let custom = UIFont(name: fontName, size: fontSize) {
            return custom
        }
        return UIFont.systemFont(ofSize: fontSize)
    }

    var textColor: UIColor {
        UIColor(theme.text)
    }

    /// 卷页段评气泡的近似底色（不是真玻璃）：位图里没有 compositor 背景可采样，
    /// 只能用取样色/主题底色加深后的实色模拟玻璃色调；取样色按 backgroundKey
    /// 缓存、后台算好，未算好时用主题底色兜底。自定义图切图后、主题切换后，
    /// 下次重排即用新色（背景单变不重排，见 TH-L1）。
    var artFill: UIColor {
        let base: Color
        if !backgroundKey.isEmpty, let avg = GlassTintCache.averageColor(forKey: backgroundKey) {
            base = avg
        } else {
            base = theme.tintBaseColor
        }
        return UIColor(base.mixed(toward: theme.text, amount: theme.isDark ? 0.10 : 0.06))
    }

    /// 卷页段评气泡的描边：文字色 35%。
    var artStroke: UIColor {
        textColor.withAlphaComponent(0.35)
    }

    static func dpAttachment(count: Int, paragraph: Int, color: UIColor, fill: UIColor, stroke: UIColor, maxHeight: CGFloat = 26) -> NSAttributedString? {
        // 需求 4：>99 显示 99+（链接里仍用原始 count，点按取段号不受影响）。
        let label = count > 99 ? "99+" : "\(count)"
        let height = max(14, min(26, maxHeight))
        let font = UIFont.systemFont(ofSize: min(12, height * 0.46), weight: .semibold)
        let textWidth = (label as NSString).size(withAttributes: [.font: font]).width
        let width = 38 + textWidth
        // 需求 4：尾巴占底部 tailHeight，总高不变（不改行高、不触发重排）；
        // 胶囊体 = 总高 − 尾巴，文字/图标按胶囊体居中。
        let tailHeight: CGFloat = 5
        let bodyHeight = height - tailHeight
        let cornerRadius = bodyHeight / 2
        let tailTipX: CGFloat = 20
        let tailHalfWidth: CGFloat = 6
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        let image = renderer.image { _ in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: cornerRadius, y: 0))
            path.addLine(to: CGPoint(x: width - cornerRadius, y: 0))
            path.addArc(withCenter: CGPoint(x: width - cornerRadius, y: cornerRadius), radius: cornerRadius, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            path.addLine(to: CGPoint(x: width, y: bodyHeight - cornerRadius))
            path.addArc(withCenter: CGPoint(x: width - cornerRadius, y: bodyHeight - cornerRadius), radius: cornerRadius, startAngle: 0, endAngle: .pi / 2, clockwise: true)
            path.addLine(to: CGPoint(x: tailTipX + tailHalfWidth, y: bodyHeight))
            path.addLine(to: CGPoint(x: tailTipX, y: height))
            path.addLine(to: CGPoint(x: tailTipX - tailHalfWidth, y: bodyHeight))
            path.addLine(to: CGPoint(x: cornerRadius, y: bodyHeight))
            path.addArc(withCenter: CGPoint(x: cornerRadius, y: bodyHeight - cornerRadius), radius: cornerRadius, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
            path.addLine(to: CGPoint(x: 0, y: cornerRadius))
            path.addArc(withCenter: CGPoint(x: cornerRadius, y: cornerRadius), radius: cornerRadius, startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
            path.close()
            // 需求 2：近似玻璃——实色取样底 + 描边，不是真玻璃
            //（位图经 NSTextAttachment 进 TextKit，没有 backdrop 可采样）。
            fill.setFill()
            path.fill()
            stroke.setStroke()
            path.lineWidth = 1
            path.stroke()
            if let symbol = UIImage(systemName: "text.bubble")?.withTintColor(color.withAlphaComponent(0.65), renderingMode: .alwaysOriginal) {
                symbol.draw(in: CGRect(x: 9, y: (bodyHeight - 12) / 2, width: 12, height: 12))
            }
            (label as NSString).draw(
                at: CGPoint(x: 25, y: (bodyHeight - font.lineHeight) / 2),
                withAttributes: [.font: font, .foregroundColor: color.withAlphaComponent(0.7)]
            )
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -(height - font.lineHeight) / 2, width: width, height: height)
        let attributed = NSMutableAttributedString(attachment: attachment)
        attributed.addAttribute(.link, value: "panghu-dp://\(count)/\(paragraph)", range: NSRange(location: 0, length: attributed.length))
        return attributed
    }

    static func cardAttachment(image: UIImage, width: CGFloat, paragraph: Int, maxHeight: CGFloat = 0) -> NSAttributedString? {
        guard image.size.width > 0 else { return nil }
        let targetWidth = max(120, width)
        let height = image.size.height * targetWidth / image.size.width
        // 单张卡片高于一页时不能整行塞进一页：分页在行首不拆行、绘制又按页框裁剪，
        // 下半部分永远看不到。超高时按页高切成多片，每片单独成行，分页可在片间断页（RC-L2）。
        if maxHeight > 0, height > maxHeight,
           let sliced = Self.slicedCardAttachment(image: image, targetWidth: targetWidth, maxHeight: maxHeight, paragraph: paragraph) {
            return sliced
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: 0, width: targetWidth, height: height)
        let attributed = NSMutableAttributedString(attachment: attachment)
        attributed.addAttribute(
            .link,
            value: "panghu-card://\(paragraph)",
            range: NSRange(location: 0, length: attributed.length)
        )
        return attributed
    }

    /// 把超高卡片图按像素等分成若干片，每片高度不超过 maxHeight。
    /// 只处理 orientation 为 up 的图（ImageRenderer 产出的卡片图都是 up）：
    /// 其它朝向的像素行列与显示尺寸对不上，切片会切错方向，直接返回 nil 走单片老路。
    private static func slicedCardAttachment(image: UIImage, targetWidth: CGFloat, maxHeight: CGFloat, paragraph: Int) -> NSAttributedString? {
        guard image.imageOrientation == .up,
              let cgImage = image.cgImage, cgImage.width > 0, cgImage.height > 0 else { return nil }
        let totalHeight = image.size.height * targetWidth / image.size.width
        let count = max(2, Int(ceil(totalHeight / maxHeight)))
        let scale = image.scale
        let result = NSMutableAttributedString()
        for index in 0..<count {
            // 按像素等分、末片收余数，避免累计舍入丢行或越界。
            let y0 = Int((Double(index) * Double(cgImage.height) / Double(count)).rounded(.down))
            let y1 = index + 1 == count
                ? cgImage.height
                : Int((Double(index + 1) * Double(cgImage.height) / Double(count)).rounded(.down))
            guard y1 > y0,
                  let sliceCG = cgImage.cropping(to: CGRect(x: 0, y: y0, width: cgImage.width, height: y1 - y0)) else { return nil }
            let attachment = NSTextAttachment()
            attachment.image = UIImage(cgImage: sliceCG, scale: scale, orientation: .up)
            attachment.bounds = CGRect(x: 0, y: 0, width: targetWidth, height: CGFloat(y1 - y0) / scale)
            let piece = NSMutableAttributedString(attachment: attachment)
            piece.addAttribute(
                .link,
                value: "panghu-card://\(paragraph)",
                range: NSRange(location: 0, length: piece.length)
            )
            result.append(piece)
            // 片间换行：每片单独成一个行片段，分页可在片间断页；
            // 同一段内换行不计段距，片与片之间不产生额外行高。
            if index + 1 < count {
                result.append(NSAttributedString(string: "\n"))
            }
        }
        return result
    }

    /// 生成排版用的富文本，同时记录「富文本下标 → 纯文本下标」的映射。
    /// 段评气泡/神评论卡片会被替换成附件，长度和纯文本不同，进度映射靠这张表。
    func makeAttributed(_ text: String) -> (attributed: NSMutableAttributedString, plainMap: [Int]) {
        let nsText = text as NSString

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = max(0, fontSize * (lineHeight - 1))
        paragraph.paragraphSpacing = max(0, fontSize * paragraphSpacing)
        paragraph.alignment = alignment == "center" ? .center : (alignment == "justify" ? .justified : .left)
        paragraph.firstLineHeadIndent = max(0, firstLineIndent) * fontSize
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
            .kern: NSNumber(value: letterSpacing),
        ]

        let output = NSMutableAttributedString()
        var plainMap: [Int] = []

        func appendPlain(_ range: NSRange) {
            guard range.length > 0 else { return }
            output.append(NSAttributedString(string: nsText.substring(with: range), attributes: baseAttributes))
            for offset in 0..<range.length {
                plainMap.append(range.location + offset)
            }
        }

        var cursor = 0
        if let regex = try? NSRegularExpression(pattern: "💬(-?\\d+)(?:/(-?\\d+))?|\u{0003}CARD(-?\\d+)\u{0003}\n?") {
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                let matchRange = match.range
                let matchedText = nsText.substring(with: matchRange)
                appendPlain(NSRange(location: cursor, length: matchRange.location - cursor))
                if match.range(at: 1).location != NSNotFound {
                    let count = Int(nsText.substring(with: match.range(at: 1))) ?? 0
                    let paragraph = match.range(at: 2).location != NSNotFound
                        ? (Int(nsText.substring(with: match.range(at: 2))) ?? 0)
                        : 0
                    if let attachment = Self.dpAttachment(
                        count: count,
                        paragraph: paragraph,
                        color: textColor,
                        fill: artFill,
                        stroke: artStroke,
                        maxHeight: font.lineHeight
                    ) {
                        output.append(attachment)
                        plainMap.append(matchRange.location)
                    } else {
                        appendPlain(matchRange)
                    }
                } else if match.range(at: 3).location != NSNotFound {
                    let paragraph = Int(nsText.substring(with: match.range(at: 3))) ?? 0
                    let cardParagraph = NSMutableParagraphStyle()
                    // 卡片高度已经取整到行高倍数；卡片行本身不加行距，
                    // 但与前后正文保留相同的段距，让卡片上下留白一致。
                    cardParagraph.lineSpacing = 0
                    cardParagraph.paragraphSpacing = max(0, fontSize * paragraphSpacing)
                    // 神评论卡片单独占满一行，不跟正文首行缩进
                    cardParagraph.firstLineHeadIndent = 0
                    cardParagraph.alignment = .left
                    let cardAttributes: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: textColor,
                        .paragraphStyle: cardParagraph,
                    ]
                    if let image = inlineCardImages[paragraph],
                       let attachment = Self.cardAttachment(image: image, width: inlineCardWidth, paragraph: paragraph, maxHeight: maxCardAttachmentHeight) {
                        let styled = NSMutableAttributedString(attributedString: attachment)
                        styled.addAttribute(.paragraphStyle, value: cardParagraph, range: NSRange(location: 0, length: styled.length))
                        output.append(styled)
                        // plainMap 与富文本下标一一对应：切片后的卡片占多个字符，
                        // 每个字符都要有一条映射，否则其后页面的 plainStart 全错位。
                        for _ in 0..<styled.length { plainMap.append(matchRange.location) }
                        if matchedText.hasSuffix("\n") {
                            output.append(NSAttributedString(string: "\n", attributes: cardAttributes))
                            plainMap.append(matchRange.location + matchRange.length - 1)
                        }
                    } else if matchedText.hasSuffix("\n") {
                        output.append(NSAttributedString(string: "\n", attributes: baseAttributes))
                        plainMap.append(matchRange.location + matchRange.length - 1)
                    }
                } else {
                    appendPlain(matchRange)
                }
                cursor = matchRange.location + matchRange.length
            }
        }
        appendPlain(NSRange(location: cursor, length: nsText.length - cursor))
        plainMap.append(nsText.length)

        if !title.isEmpty, text.hasPrefix(title) {
            let titleParagraph = NSMutableParagraphStyle()
            titleParagraph.lineSpacing = 6
            titleParagraph.paragraphSpacing = max(10, fontSize * 0.8)
            titleParagraph.alignment = alignment == "center" ? .center : (alignment == "justify" ? .justified : .left)
            let range = (output.string as NSString).range(of: title)
            if range.location != NSNotFound {
                output.addAttributes([
                    .font: UIFont.boldSystemFont(ofSize: titleFontSize),
                    .paragraphStyle: titleParagraph,
                ], range: range)
            }
        }
        return (output, plainMap)
    }
}

/// 阅读器分页结果缓存：切章前预排后 5 章，切换时直接复用。
@MainActor
final class CurlLayoutCache {
    static let shared = CurlLayoutCache()
    private var storage: [String: CurlChapterLayout] = [:]
    private var order: [String] = []

    func get(_ key: String) -> CurlChapterLayout? {
        storage[key]
    }

    func set(_ key: String, _ layout: CurlChapterLayout) {
        storage[key] = layout
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > 8 {
            let old = order.removeFirst()
            storage.removeValue(forKey: old)
        }
    }
}

/// 整章只排版一次：分页只记录每页要绘制的字形范围和顶部 y。
enum CurlPaginator {
    /// - storeInMemoryCache：为 false 时只读共享内存缓存、不写入。
    ///   滚动统计（refreshPageStats）每次只取页首列表，不需要把这次的布局
    ///   常驻缓存：它与分页器、预热布局的 key 常因卡片到达时机不同而不同，
    ///   写入会把预热好的后 5 章布局挤出 8 条上限（RC-L1）。
    @MainActor
    static func layout(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int] = [],
        storeInMemoryCache: Bool = true,
        /// 正文哈希（PF-39）：调用方在正文缓存里已算好时传进来，不再每次全文 SHA-256；
        /// 传 nil 时这里现算（预热等一次性路径）。
        textHash: String? = nil
    ) -> CurlChapterLayout {
        // 卡片签名 = 段号 + 卡片身份 + 图片尺寸：只拼段号时，同一段的神评内容变化、
        // 卡片图重新生成高度变化（或图片缓存淘汰后重建尺寸不同），只要段号与文本不变
        // 就命中旧分页，卡片被按旧高度排版、底部裁剪或留出错误空白。
        // 尺寸取 0.01pt 精度：同图不同渲染高度必须区分；身份用调用方给的哈希/id。
        let cardSignature = config.inlineCardImages
            .sorted(by: { $0.key < $1.key })
            .map { "\( $0.key):\(config.inlineCardKeys[$0.key] ?? "-"):\(Int($0.value.size.width * 100))x\(Int($0.value.size.height * 100))" }
            .joined(separator: ",")
        // v4：对齐由两态改为三态，旧缓存里 leading 被排成 justified，必须失效。
        // v5：超高卡片按页高切片（RC-L2），CARD 标记在富文本里由 1 字符变成多字符，
        //     旧缓存的 glyphRange 对不上新富文本，必须失效。
        // v6：正文哈希由 64 位 FNV-1a 改为 SHA-256（RC-L3），旧 key 整体失效。
        // v7：背景移出分页 key（PF-09）——背景只影响绘制，不影响断行/行高/页数；
        // 换背景不再整章重分页、重写磁盘缓存，只重绘。theme.rawValue 保留，
        // 字色等主题属性确实影响排版。背景字段仍经 withBackground 换进布局对象。
        // 注意：磁盘快照只存页范围（CurlLayoutDiskCache.PageRecord），不存位图，
        // key 里去掉背景不会让旧背景 baked 进缓存页；旧 v6 快照因 key 全量
        // 比对不上直接失效，不会串背景。
        // v8：段评气泡 99+ 封顶改变附件宽度（4 位数以上变窄）、加尾巴，
        // 旧分页的 glyphRange 可能对不上新富文本，必须失效。
        let key = "v8|\(textHash ?? CurlLayoutDiskCache.sha256Hex(text))|\(Int(size.width))x\(Int(size.height))|\(config.fontSize)|\(config.lineHeight)|\(config.paragraphSpacing)|\(config.firstLineIndent)|\(config.letterSpacing)|\(config.title)|\(config.titleFontSize)|\(Int(config.firstPageTitleReserve))|\(config.fontName)|\(config.alignment)|\(config.theme.rawValue)|\(config.textInsets.top),\(config.textInsets.left),\(config.textInsets.bottom),\(config.textInsets.right)|\(config.fixedLineCount)|\(config.inlineCardWidth)|\(cardSignature)"
        if let cached = CurlLayoutCache.shared.get(key) {
            // PF-09：背景不在 key 里，命中时布局对象可能还带着旧背景——
            // 只换背景字段、复用同一份 storage/layoutManager/pages，不重新分页。
            if !Self.sameBackgroundImage(cached.backgroundImage, config.backgroundImage)
                || cached.backgroundDim != config.backgroundDim {
                let updated = cached.withBackground(image: config.backgroundImage, dim: config.backgroundDim)
                CurlLayoutCache.shared.set(key, updated)
                return updated
            }
            return cached
        }
        // 切片上限：单片必须连第一页（容量最小、要扣标题预留）都放得下，
        // 再留两行余量给段距与取整误差；超过就按此高度切片。
        var effectiveConfig = config
        if effectiveConfig.maxCardAttachmentHeight <= 0 {
            let rowHeight = max(1, config.font.lineHeight + max(0, config.fontSize * (config.lineHeight - 1)))
            effectiveConfig.maxCardAttachmentHeight = max(120, size.height - config.firstPageTitleReserve - 2 * rowHeight)
        }
        if let persisted = CurlLayoutDiskCache.pages(for: key) {
            let result = buildLayout(text: text, size: size, config: effectiveConfig, paragraphMap: paragraphMap, cachedPages: persisted)
            if storeInMemoryCache { CurlLayoutCache.shared.set(key, result) }
            return result
        }
        let result = buildLayout(text: text, size: size, config: effectiveConfig, paragraphMap: paragraphMap)
        if storeInMemoryCache { CurlLayoutCache.shared.set(key, result) }
        // 卡片图还没加载完时不要把无卡片版写入磁盘：图到了会换新 key，
        // 但旧的无卡片版会一直占着磁盘，下次图又没加载完时又被命中。
        if !config.cardsPending {
            CurlLayoutDiskCache.save(pages: result.pages, layoutKey: key)
        }
        return result
    }

    /// 两张背景图是否同一份：UIImage(named:) 与位图缓存返回的都是同一实例，
    /// 用实例同一性比较；自定义图换了会是新实例。
    private static func sameBackgroundImage(_ a: UIImage?, _ b: UIImage?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return x === y
        default: return false
        }
    }

    /// 落盘快照的页边界校验：每页 glyphRange 必须在当前排版内、从 0 起连续、
    /// 覆盖到章尾，pageTop 非负且单调。任一不满足就丢弃快照、重新分页（RC-L3）。
    /// 快照只存范围不存排版对象，key 本应随文本/参数变化而失效；校验是
    /// 最后一道防线，避免错页或把页锚到章首。
    private static func validCachedPages(_ pages: [CurlPage], glyphCount: Int) -> Bool {
        guard glyphCount > 0 else { return pages.isEmpty }
        guard !pages.isEmpty else { return false }
        var expectedStart = 0
        var previousTop: CGFloat?
        for page in pages {
            let range = page.glyphRange
            guard range.location == expectedStart,
                  range.length > 0,
                  NSMaxRange(range) <= glyphCount,
                  page.pageTop >= 0 else { return false }
            if let previousTop, page.pageTop < previousTop { return false }
            previousTop = page.pageTop
            expectedStart = NSMaxRange(range)
        }
        return expectedStart == glyphCount
    }

    @MainActor
    private static func buildLayout(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int],
        cachedPages: [CurlPage]? = nil
    ) -> CurlChapterLayout {
        if config.fixedLineCount {
            return fixedLineLayout(text: text, size: size, config: config, paragraphMap: paragraphMap, cachedPages: cachedPages)
        }
        let (attributed, plainMap) = config.makeAttributed(text)
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        // PF-39：磁盘缓存命中时跳过全章 ensureLayout——页范围直接取自快照；
        // 绘制时 TextKit 对可见页按需布局（drawGlyphs / enumerateLineFragments
        // 会对所取字形范围做懒布局），不需要事先排完整章。快照无效或未命中
        // 时仍全章排版。numberOfGlyphs 只触发字形生成，不做行布局。
        // 须真机验证：首帧与各页必须正常出字（懒布局是 TextKit 的标准行为，
        // 但本工程首次依赖它，见 PF-39 汇报）。
        let glyphCount = layoutManager.numberOfGlyphs
        if let cachedPages, validCachedPages(cachedPages, glyphCount: glyphCount) {
            return CurlChapterLayout(
                storage: storage,
                layoutManager: layoutManager,
                textContainer: container,
                textInsets: config.textInsets,
                theme: config.theme,
                backgroundImage: config.backgroundImage,
                backgroundDim: config.backgroundDim,
                pages: cachedPages,
                firstPageTitleReserve: config.firstPageTitleReserve
            )
        }
        layoutManager.ensureLayout(for: container)

        // 统一给底部留一行行高：分页与绘制使用同一块正文矩形，
        // 避免上一页刚好切在段尾、下一页却多塞一行贴到底部。
        let limit = max(1, size.height - config.font.lineHeight - 0.5)
        // 第一页顶部要给浮层大标题让出预留高度，本页容量相应减小；第二页起恢复常规容量。
        var currentLimit = max(1, limit - config.firstPageTitleReserve)
        var pages: [CurlPage] = []

        if glyphCount > 0 {
            var pageGlyphStart = 0
            var pageCharStart = 0
            var pageTop: CGFloat = 0
            var started = false

            layoutManager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: glyphCount)) { rect, _, _, glyphRange, _ in
                if !started {
                    started = true
                    pageTop = rect.minY
                }
                let bottom = rect.maxY - pageTop
                if bottom > currentLimit, glyphRange.location > pageGlyphStart {
                    let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                    pages.append(makePage(
                        glyphStart: pageGlyphStart,
                        glyphEnd: glyphRange.location,
                        pageTop: pageTop,
                        charStart: pageCharStart,
                        plainMap: plainMap,
                        paragraphMap: paragraphMap
                    ))
                    pageGlyphStart = glyphRange.location
                    pageCharStart = charRange.location
                    pageTop = rect.minY
                    currentLimit = limit
                }
            }
            if pageGlyphStart < glyphCount {
                pages.append(makePage(
                    glyphStart: pageGlyphStart,
                    glyphEnd: glyphCount,
                    pageTop: pageTop,
                    charStart: pageCharStart,
                    plainMap: plainMap,
                    paragraphMap: paragraphMap
                ))
            }
        }

        return CurlChapterLayout(
            storage: storage,
            layoutManager: layoutManager,
            textContainer: container,
            textInsets: config.textInsets,
            theme: config.theme,
            backgroundImage: config.backgroundImage,
            backgroundDim: config.backgroundDim,
            pages: pages,
            firstPageTitleReserve: config.firstPageTitleReserve
        )
    }

    /// 固定行数分页：每页固定 N 行，首行永远落在同一顶部基线，末行也落在同一底部基线。
    /// 段落间距在固定行数模式下不参与（否则行高不恒定）；神评论卡片按行高折算成多行。
    private static func fixedLineLayout(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int],
        cachedPages: [CurlPage]? = nil
    ) -> CurlChapterLayout {
        // 字号吸附 0.5 磅、行距吸附 0.05；段距保留原始值，下面按实际占行计算。
        var adjusted = config
        adjusted.fontSize = max(12, (config.fontSize * 2).rounded() / 2)
        adjusted.lineHeight = max(1.0, (config.lineHeight * 20).rounded() / 20)
        adjusted.titleFontSize = adjusted.fontSize * (config.titleFontSize / max(1, config.fontSize))
        let baseLineHeight = max(
            1,
            adjusted.font.lineHeight + max(0, adjusted.fontSize * (adjusted.lineHeight - 1))
        )
        let maxRows = max(1, Int(floor((size.height + 0.5) / baseLineHeight)))
        let lineHeight = max(1, size.height / CGFloat(maxRows))
        // 第一页顶部给浮层大标题留白：预留高度按网格行高折算成行数，只削减第一页的容量，
        // 绘制端再按同样的点数把第一页正文下移（CurlChapterLayout.topInset），两边对齐不重叠。
        let reserveRows = config.firstPageTitleReserve > 0
            ? Int(ceil(config.firstPageTitleReserve / lineHeight)) : 0
        var currentMaxRows = max(1, maxRows - reserveRows)
        adjusted.lineHeight = 1 + max(0, lineHeight - adjusted.font.lineHeight) / max(1, adjusted.fontSize)
        let (attributed, plainMap) = adjusted.makeAttributed(text)
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        // PF-39：与 buildLayout 同理，磁盘缓存命中时跳过全章 ensureLayout，
        // 页范围直接取自快照，绘制时按需布局；快照无效或未命中时仍全章排版。
        let glyphCount = layoutManager.numberOfGlyphs
        if let cachedPages, validCachedPages(cachedPages, glyphCount: glyphCount) {
            return CurlChapterLayout(
                storage: storage,
                layoutManager: layoutManager,
                textContainer: container,
                textInsets: adjusted.textInsets,
                theme: adjusted.theme,
                backgroundImage: adjusted.backgroundImage,
                backgroundDim: adjusted.backgroundDim,
                pages: cachedPages,
                firstPageTitleReserve: config.firstPageTitleReserve
            )
        }
        layoutManager.ensureLayout(for: container)

        var pages: [CurlPage] = []

        var pageOpen = false
        var pageGlyphStart = 0
        var pageCharStart = 0
        var pageTop: CGFloat = 0
        var rows: CGFloat = 0
        var lastEndGlyph = 0
        var lastLineBottom: CGFloat = 0

        layoutManager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: glyphCount)) { rect, _, _, glyphRange, _ in
            let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let rawGap = lastLineBottom > 0 ? max(0, rect.minY - lastLineBottom) : 0
            let gapRows = max(0, rawGap / lineHeight)
            // 卡片附件可能占多行，按行高折算行数；普通文本行恒为 1 行。
            // 卡片用 ceil：卡片图实际高度只要比预留行多一点点，round 会少算一行，
            // 绘制到底部时就会被 textRect 裁掉。文本仍用 round，避免像素误差多算一行。
            let charIndex = layoutManager.characterIndexForGlyph(at: glyphRange.location)
            let isAttachment = layoutManager.textStorage?.attribute(
                .attachment,
                at: min(charIndex, max(0, (layoutManager.textStorage?.length ?? 1) - 1)),
                effectiveRange: nil
            ) != nil
            let rawRows = rect.height / lineHeight
            let lineRows: CGFloat = isAttachment ? max(1, ceil(rawRows - 0.01)) : max(1, rawRows.rounded())
            if !pageOpen {
                pageOpen = true
                // 页首如果承接段后间距，把这段空白也算进行格，避免下一页多出一行。
                pageTop = rect.minY - gapRows * lineHeight
                pageGlyphStart = glyphRange.location
                pageCharStart = charRange.location
                rows = gapRows
            } else {
                // 页中间的段距同样占行。之前只算页首页尾，段距一大，
                // 一页里塞进的行数会超过页高，底部就会空出一大块（甚至裁掉正文）。
                rows += gapRows
            }
            if rows + lineRows > CGFloat(currentMaxRows), rows > 0 {
                pages.append(makePage(
                    glyphStart: pageGlyphStart,
                    glyphEnd: lastEndGlyph,
                    pageTop: pageTop,
                    charStart: pageCharStart,
                    plainMap: plainMap,
                    paragraphMap: paragraphMap
                ))
                pageTop = rect.minY - gapRows * lineHeight
                pageGlyphStart = glyphRange.location
                pageCharStart = charRange.location
                rows = gapRows
                currentMaxRows = maxRows
            }
            rows += lineRows
            lastEndGlyph = NSMaxRange(glyphRange)
            lastLineBottom = rect.maxY
            if rows >= CGFloat(currentMaxRows) {
                pages.append(makePage(
                    glyphStart: pageGlyphStart,
                    glyphEnd: lastEndGlyph,
                    pageTop: pageTop,
                    charStart: pageCharStart,
                    plainMap: plainMap,
                    paragraphMap: paragraphMap
                ))
                pageOpen = false
                currentMaxRows = maxRows
            }
        }
        if pageOpen, pageGlyphStart < glyphCount {
            pages.append(makePage(
                glyphStart: pageGlyphStart,
                glyphEnd: glyphCount,
                pageTop: pageTop,
                charStart: pageCharStart,
                plainMap: plainMap,
                paragraphMap: paragraphMap
            ))
        }

        return CurlChapterLayout(
            storage: storage,
            layoutManager: layoutManager,
            textContainer: container,
            textInsets: config.textInsets,
            theme: config.theme,
            backgroundImage: config.backgroundImage,
            backgroundDim: config.backgroundDim,
            pages: pages,
            firstPageTitleReserve: config.firstPageTitleReserve
        )
    }

    private static func makePage(
        glyphStart: Int,
        glyphEnd: Int,
        pageTop: CGFloat,
        charStart: Int,
        plainMap: [Int],
        paragraphMap: [Int]
    ) -> CurlPage {
        let plainStart = plainMap.indices.contains(charStart) ? plainMap[charStart] : 0
        let paragraph = paragraphMap.indices.contains(plainStart) ? paragraphMap[plainStart] : 0
        return CurlPage(
            kind: .text,
            glyphRange: NSRange(location: glyphStart, length: max(0, glyphEnd - glyphStart)),
            pageTop: pageTop,
            start: plainStart,
            paragraph: paragraph
        )
    }
}

/// 仿真翻页：系统 UIPageViewController 的 pageCurl，手指拖动时纸张跟手卷起。
struct CurlPagerView: UIViewControllerRepresentable {
    let layout: CurlChapterLayout
    let pages: [CurlPage]
    let chapterKey: String
    let canGoPrevious: Bool
    let canGoNext: Bool
    let turnMode: String
    @Binding var currentIndex: Int
    @Binding var boundaryRequest: Int
    @Binding var cancelBoundaryRequest: Int
    /// 本章说页返回上一页的带动画翻页请求（单调递增计数，与 cancelBoundaryRequest
    /// 同一模式）：点左区／右滑时外层 +1，updateUIViewController 在 sync 分支前
    /// 消费一次，走 Coordinator.go/startGo，与正文点按翻页同一管线。
    @Binding var animatedTurnRequest: Int
    let onPageChanged: (Int, Int) -> Void
    let onBoundary: (Bool) -> Void
    /// 跨章翻页触发时（问题 2-1/2-3）：外层把显示标题钉在旧章并淡出，
    /// 等落点确认后（onPageChanged）再切到新章标题。
    let onBoundaryTurnStarted: () -> Void
    let onCenterTap: () -> Void
    let onDpTap: (Int, Int) -> Void
    let onCardTap: (Int) -> Void
    let commentsContent: AnyView?
    let onSizeChange: (CGSize) -> Void
    /// 段评/卡片/讨论数据指纹（段数、卡片数、讨论数、卡片图数）：只改讨论内容时
    /// 正文 layout 不变、页数也不变，但章末本章说页的内容变了，同样要重建。
    let contentRevision: String

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let transition: UIPageViewController.TransitionStyle = turnMode == "curl" ? .pageCurl : .scroll
        let controller = UIPageViewController(
            transitionStyle: transition,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue]
        )
        controller.isDoubleSided = false
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = UIColor(layout.theme.background)
        context.coordinator.controller = controller
        context.coordinator.rebuild(pages: pages, current: currentIndex, chapterKey: chapterKey)
        let coordinator = context.coordinator
        let callback = onSizeChange

        // 边界手势统一由外层正文页/本章说页处理，分页器内部不再额外挂 swipe，
        // 避免一次滑动同时触发多次跨章加载。

        DispatchQueue.main.async {
            let size = controller.view.bounds.size
            if size.width > 1, size.height > 1 {
                coordinator.lastSize = size
                callback(size)
            }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        if boundaryRequest != 0 {
            let forward = boundaryRequest > 0
            DispatchQueue.main.async {
                boundaryRequest = 0
                context.coordinator.performBoundaryTurn(forward: forward)
            }
        }
        // 取消请求必须在 isWaitingForBoundary 早退之前处理，否则等待中永远收不到。
        if cancelBoundaryRequest != 0, cancelBoundaryRequest != context.coordinator.lastCancelRequest {
            context.coordinator.lastCancelRequest = cancelBoundaryRequest
            context.coordinator.cancelBoundary()
        }
        let size = controller.view.bounds.size
        if size.width > 1, size.height > 1, size != context.coordinator.lastSize {
            context.coordinator.lastSize = size
            let callback = onSizeChange
            DispatchQueue.main.async {
                callback(size)
            }
        }
        if context.coordinator.chapterKey != chapterKey || context.coordinator.pageCount != pages.count {
            context.coordinator.rebuild(pages: pages, current: currentIndex, chapterKey: chapterKey)
            return
        }
        if context.coordinator.isWaitingForBoundary { return }
        if context.coordinator.layoutIdentity != ObjectIdentifier(self.layout)
            || context.coordinator.layoutPageStarts != pages.map(\.start)
            || context.coordinator.contentRevision != contentRevision {
            // 页数不变不等于布局没变：段评/卡片回填可能只改了页内内容（气泡、卡片图），
            // 旧的 CurlTextPageController 还拿着创建时捕获的旧 layout，会一直画旧页。
            // 布局标识、页首序列、内容指纹任一变化就重建，让已访问过的页也用新布局。
            // 注意：这支必须放在 isWaitingForBoundary 判断之后——跨章等待期间重建
            // 会走 rebuild 的 pending 分支，用旧章页面做一次假翻页。
            context.coordinator.rebuild(pages: pages, current: currentIndex, chapterKey: chapterKey)
            return
        }
        let target = currentIndex < 0 ? max(0, pages.count - 1) : currentIndex
        // 本章说页返回上一页：用户主动翻页，走 go/startGo 带动画入口
        // （turnMode == "none" 时 startGo 同样无动画，不写死 animated: true）。
        // 放在 isWaitingForBoundary 早退之后：跨章等待期间不消费，等边界翻页
        // 落定后再结算；若已落到新章第 0 页，go 会因 target == current 而空转。
        // 注意：不要把下面 sync(animated: false) 改成 true——sync 同时服务
        // 定位／重排恢复，那些场景一旦带动画每次重排都会无故卷一页。
        if animatedTurnRequest != 0, animatedTurnRequest != context.coordinator.lastAnimatedTurnRequest {
            context.coordinator.lastAnimatedTurnRequest = animatedTurnRequest
            context.coordinator.goToPreviousPage()
        }
        context.coordinator.sync(to: target, animated: false)
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: CurlPagerView
        weak var controller: UIPageViewController?
        private var pageList: [CurlPage] = []
        private var pageControllers: [Int: UIViewController] = [:]
        private var current = 0
        private var turning = false
        private var boundaryTurning = false
        private var pendingBoundary: Int?
        private var queuedTarget: Int?
        var chapterKey = ""
        var isWaitingForBoundary: Bool { pendingBoundary != nil }
        var lastSize: CGSize = .zero
        var lastCancelRequest = 0
        /// 已消费的 animatedTurnRequest 计数（水位线，与 lastCancelRequest 同一模式）。
        var lastAnimatedTurnRequest = 0
        /// 当前已渲染布局的标识与页首序列：同一章内 layout 对象换了（段评/卡片回填改了
        /// 正文）或页首序列变了，即使页数不变也要重建，否则已访问过的页继续画旧布局。
        var layoutIdentity: ObjectIdentifier?
        var layoutPageStarts: [Int] = []
        var contentRevision = ""

        var pageCount: Int { pageList.count }

        init(_ parent: CurlPagerView) {
            self.parent = parent
        }

        func rebuild(pages: [CurlPage], current: Int, chapterKey: String) {
            let incomingKey = chapterKey
            let pending = pendingBoundary
            pendingBoundary = nil
            queuedTarget = nil
            boundaryTurning = false
            self.chapterKey = incomingKey
            self.layoutIdentity = ObjectIdentifier(parent.layout)
            self.layoutPageStarts = pages.map(\.start)
            self.contentRevision = parent.contentRevision
            pageList = pages
            pageControllers.removeAll()
            guard let controller, !pages.isEmpty else { return }

            if let pending {
                // 跨章时不在旧页上做假动画：等下一章真实页面准备好，
                // 再用同一个系统分页控制器从旧页翻到真实的新页/上一章最后一页。
                let target = pending > 0 ? 0 : pages.count - 1
                self.current = target
                parent.currentIndex = target
                turning = true
                controller.setViewControllers(
                    [pageController(for: target)],
                    direction: pending > 0 ? .forward : .reverse,
                    animated: parent.turnMode != "none"
                ) { [weak self] _ in
                    guard let self else { return }
                    self.turning = false
                    self.parent.currentIndex = target
                    if pages.indices.contains(target) {
                        self.parent.onPageChanged(target, pages[target].start)
                    }
                }
                return
            }

            // current < 0 表示“落到本章最后一页”（上一章回来时定位到本章说）
            let index = current < 0 ? pages.count - 1 : min(max(0, current), pages.count - 1)
            self.current = index
            let vc = pageController(for: index)
            controller.setViewControllers([vc], direction: .forward, animated: false)
            if current < 0 {
                let start = pages[index].start
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.parent.currentIndex = index
                    self.parent.onPageChanged(index, start)
                }
            }
        }

        /// 外层确认跨章加载失败（章节未切换）：取消挂起的边界翻页，
        /// 让分页器立即恢复响应，不要等超时。
        func cancelBoundary() {
            pendingBoundary = nil
            boundaryTurning = false
        }

        /// 跨章节翻页：先让外层加载相邻章节，等真实页面准备好后由 `rebuild` 用系统分页动画翻过去。
        /// 旧实现先翻当前页快照、再加载章节，会在快照和真实页之间闪一下。
        func performBoundaryTurn(forward: Bool) {
            guard forward ? parent.canGoNext : parent.canGoPrevious else { return }
            guard !boundaryTurning, !turning, !isWaitingForBoundary, controller != nil else { return }
            boundaryTurning = true
            pendingBoundary = forward ? 1 : -1
            // 问题 2-1/2-3：触发时先把显示标题钉在旧章并淡出，
            // 新标题只在 rebuild 落点回调（onPageChanged）后才淡入。
            parent.onBoundaryTurnStarted()
            parent.onBoundary(forward)
            // 外层加载失败/没有相邻章节时，别把整个分页器卡死在等待状态。
            // 5 秒足够覆盖慢网络；预加载完成时通常 1 秒内就会重建。
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.pendingBoundary != nil else { return }
                self.pendingBoundary = nil
                self.boundaryTurning = false
            }
        }

        func sync(to index: Int, animated: Bool) {
            // 注意：这里不要清 queuedTarget——翻页动画还没结束时用户的点按
            // 已经排队在这里，updateUIViewController 的每次状态更新都会调 sync，
            // 一清就把排队中的翻页丢了。只在真正消费时清（startGo 完成回调 /
            // didFinishAnimating），或在 go(to:) 被新的点按意图取代时清。
            guard !turning, !pageList.isEmpty, index != current else { return }
            guard let controller else { turning = false; return }
            let target = min(max(0, index), pageList.count - 1)
            let direction: UIPageViewController.NavigationDirection = target > current ? .forward : .reverse
            turning = true
            controller.setViewControllers([pageController(for: target)], direction: direction, animated: animated) { [weak self] _ in
                guard let self else { return }
                let changed = self.current != target
                self.current = target
                self.turning = false
                if changed {
                    self.parent.currentIndex = target
                    self.parent.onPageChanged(target, self.pageList[target].start)
                }
            }
        }

        private func pageController(for index: Int) -> UIViewController {
            if let existing = pageControllers[index] { return existing }
            let page = pageList[index]
            if page.kind == .comments {
                let vc = CurlCommentsController(
                    page: page,
                    content: parent.commentsContent ?? AnyView(EmptyView()),
                    background: parent.layout.theme.background,
                    backgroundImage: parent.layout.backgroundImage,
                    backgroundDim: parent.layout.backgroundDim,
                    theme: parent.layout.theme
                )
                pageControllers[index] = vc
                return vc
            }
            let vc = CurlTextPageController(layout: parent.layout, page: page)
            vc.onDpTap = parent.onDpTap
            vc.onCardTap = parent.onCardTap
            vc.onTap = { [weak self] x in
                guard let self else { return }
                let width = self.controller?.view.bounds.width ?? 1
                let logical = self.queuedTarget ?? self.current
                if x < width * 0.3 {
                    if logical > 0 { self.go(to: logical - 1) }
                    else { self.performBoundaryTurn(forward: false) }
                } else if x > width * 0.7 {
                    if logical + 1 < self.pageList.count { self.go(to: logical + 1) }
                    else { self.performBoundaryTurn(forward: true) }
                } else {
                    self.parent.onCenterTap()
                }
            }
            pageControllers[index] = vc
            return vc
        }

        private func index(of viewController: UIViewController) -> Int? {
            pageControllers.first(where: { $0.value === viewController })?.key
        }

        /// 本章说页返回上一页：与正文点按翻页同一入口（go/startGo），
        /// animated 由 turnMode != "none" 决定。本章说页恒为序列最后一页，
        /// current - 1 ≥ 0，章内翻页，不走跨章的 boundaryRequest。
        /// go 自带 turning/isWaitingForBoundary 排队（queuedTarget）。
        /// 目标按 queuedTarget ?? current 算（与正文页 onTap 左区同款），
        /// 翻页动画进行中快速连点时逐次追翻，不丢点击。
        func goToPreviousPage() {
            let logical = queuedTarget ?? current
            go(to: logical - 1)
        }

        private func go(to index: Int) {
            guard !pageList.isEmpty else { return }
            let target = min(max(0, index), pageList.count - 1)
            guard target != current else { return }
            // 翻页动画期间不丢弃快速输入，先记录最终目标；
            // 当前动画结束后再逐次追过去，保证每次点击都算数且状态不乱。
            if turning || isWaitingForBoundary {
                queuedTarget = target
                return
            }
            // 动画没在跑：之前排队的目标所等的动画已经结束/被取消，不再有效，
            // 新的点按意图优先，丢弃旧排队目标，避免 startGo 完成回调又跳回旧目标。
            queuedTarget = nil
            startGo(to: target)
        }

        private func startGo(to target: Int) {
            guard let controller, !pageList.isEmpty else { return }
            let direction: UIPageViewController.NavigationDirection = target > current ? .forward : .reverse
            turning = true
            controller.setViewControllers([pageController(for: target)], direction: direction, animated: parent.turnMode != "none") { [weak self] _ in
                guard let self else { return }
                self.current = target
                self.turning = false
                self.parent.currentIndex = target
                self.parent.onPageChanged(target, self.pageList[target].start)
                if let next = self.queuedTarget {
                    self.queuedTarget = nil
                    if next != self.current {
                        self.startGo(to: next)
                    }
                }
            }
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let index = index(of: viewController), index > 0 else { return nil }
            return pageController(for: index - 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let index = index(of: viewController), index + 1 < pageList.count else { return nil }
            return pageController(for: index + 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed,
                  let vc = pageViewController.viewControllers?.first,
                  let index = index(of: vc) else { return }
            current = index
            parent.currentIndex = index
            parent.onPageChanged(index, pageList[index].start)
            // 手势翻页完成：排队中的点按目标在这里消费（startGo 的完成回调只覆盖
            // 程序翻页，手势动画不走 startGo）；只消费一次，取完就清。
            let next = queuedTarget
            queuedTarget = nil
            if let next, next != index {
                startGo(to: next)
            }
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            spineLocationFor orientation: UIInterfaceOrientation
        ) -> UIPageViewController.SpineLocation {
            .min
        }
    }
}

/// 正文页：直接绘制整章 layout 里本页的字形范围，不重新排版。
private final class CurlTextPageView: UIView {
    private let layout: CurlChapterLayout
    private let page: CurlPage

    init(layout: CurlChapterLayout, page: CurlPage) {
        self.layout = layout
        self.page = page
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = UIColor(layout.theme.background)
        contentMode = .redraw
        isMultipleTouchEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        if let image = layout.backgroundImage {
            let bounds = self.bounds
            // 牛皮纸原图仅 375×667（@3x 下 125×222pt），拉伸满铺会发糊（TH-M7）：
            // 纯色打底（backgroundColor 已是主题色）+ 原图原生尺寸平铺，不再拉伸。
            // 其余主题图：横屏下 9:16 竖图拉伸约 285% 会严重变形，改 aspectFill 裁切；
            // 自定义图在滚动模式已是 aspectFill，这里保持一致；
            // 山水图是风景照片（750×1334），竖屏拉伸约 22% 也看得出变形，同样裁切；
            // 其余竖屏主题图仍拉伸满铺。
            let isThemeImage = layout.theme.backgroundImage != nil
            if layout.theme == .kraft {
                UIColor(patternImage: image).setFill()
                context.fill(bounds)
            } else if (layout.theme == .landscape || bounds.width > bounds.height || !isThemeImage)
                && image.size.width > 0 && image.size.height > 0 {
                let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                let origin = CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2)
                image.draw(in: CGRect(origin: origin, size: size))
            } else {
                // 背景图拉伸满铺：整图铺满整页，不裁切、不留白（纹理图拉伸无感）。
                image.draw(in: bounds)
            }
            if layout.backgroundDim > 0 {
                UIColor.black.withAlphaComponent(layout.backgroundDim).setFill()
                context.fill(bounds)
            }
        } else {
            UIColor(layout.theme.background).setFill()
            context.fill(bounds)
        }
        // 第一页正文要让出浮层大标题的预留高度，顶部起点比其它页更低（topInset(for:) 已含预留）。
        let pageTopInset = layout.topInset(for: page)
        let textRect = CGRect(
            x: 0,
            y: pageTopInset,
            width: bounds.width,
            height: max(1, bounds.height - pageTopInset - layout.textInsets.bottom)
        )
        context.clip(to: textRect)
        let lines = layout.renderedLines(for: page)
        let gap = layout.lineGapExtra(for: page, lines: lines, boundsHeight: bounds.height)
        guard let first = lines.first else {
            context.restoreGState()
            return
        }
        let contentTop = first.rect.minY
        for (offset, line) in lines.enumerated() {
            context.saveGState()
            context.translateBy(
                x: layout.horizontalOffset(for: bounds.width),
                y: pageTopInset - contentTop + CGFloat(offset) * gap
            )
            layout.layoutManager.drawGlyphs(forGlyphRange: line.glyphRange, at: .zero)
            context.restoreGState()
        }
        context.restoreGState()
    }
}

private final class CurlTextPageController: UIViewController {
    let page: CurlPage
    private let layout: CurlChapterLayout
    private let pageView: CurlTextPageView
    var onTap: ((CGFloat) -> Void)?
    var onDpTap: ((Int, Int) -> Void)?
    var onCardTap: ((Int) -> Void)?

    init(layout: CurlChapterLayout, page: CurlPage) {
        self.layout = layout
        self.page = page
        self.pageView = CurlTextPageView(layout: layout, page: page)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = pageView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: pageView)
        let containerPoint = layout.containerPoint(
            for: point,
            page: page,
            boundsWidth: view.bounds.width,
            boundsHeight: view.bounds.height
        )

        let glyphIndex = layout.layoutManager.glyphIndex(for: containerPoint, in: layout.textContainer)
        if glyphIndex < layout.layoutManager.numberOfGlyphs {
            let lineRect = layout.layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            if lineRect.contains(containerPoint) {
                let charIndex = layout.layoutManager.characterIndexForGlyph(at: glyphIndex)
                if charIndex < layout.storage.length,
                   let link = layout.storage.attribute(.link, at: charIndex, effectiveRange: nil) as? String {
                    if link.hasPrefix("panghu-dp://") {
                        let payload = link.replacingOccurrences(of: "panghu-dp://", with: "")
                        let parts = payload.split(separator: "/")
                        if let first = parts.first, let count = Int(first) {
                            let paragraph = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
                            onDpTap?(count, paragraph)
                            return
                        }
                    }
                    if link.hasPrefix("panghu-card://"),
                       let paragraph = Int(link.replacingOccurrences(of: "panghu-card://", with: "")) {
                        onCardTap?(paragraph)
                        return
                    }
                }
            }
        }

        onTap?(point.x)
    }
}

/// 跨章节翻页用的静态页：系统 pageCurl 翻到当前页快照，动画结束后外层再加载相邻章节。
/// 卷页模式最后一页：章末本章说，直接铺卡片。
private final class CurlCommentsController: UIViewController {    let page: CurlPage
    private let content: AnyView
    private let background: Color
    private let backgroundImage: UIImage?
    private let backgroundDim: Double
    private let theme: ReaderTheme
    private var imageView: UIImageView?

    init(page: CurlPage, content: AnyView, background: Color, backgroundImage: UIImage?, backgroundDim: Double, theme: ReaderTheme) {
        self.page = page
        self.content = content
        self.background = background
        self.backgroundImage = backgroundImage
        self.backgroundDim = backgroundDim
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 与正文页（CurlTextPageView.draw）同一背景策略（TH-L9）：
    /// 自定义图与横屏用 aspectFill 裁切，山水主题始终 aspectFill，
    /// 其余竖屏主题图拉伸满铺。
    private var resolvedContentMode: UIView.ContentMode {
        if theme.backgroundImage == nil || theme == .landscape || view.bounds.width > view.bounds.height {
            return .scaleAspectFill
        }
        return .scaleToFill
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 旋转后重算：竖屏拉伸、横屏裁切，与正文页一致。
        if let imageView { imageView.contentMode = resolvedContentMode }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(background)
        if let image = backgroundImage {
            if theme == .kraft {
                // 牛皮纸与正文页一样原图平铺，不拉伸（TH-M7）。
                let tile = UIView()
                tile.backgroundColor = UIColor(patternImage: image)
                tile.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(tile)
                NSLayoutConstraint.activate([
                    tile.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    tile.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    tile.topAnchor.constraint(equalTo: view.topAnchor),
                    tile.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                ])
            } else {
                let imageView = UIImageView(image: image)
                imageView.contentMode = resolvedContentMode
                imageView.clipsToBounds = true
                imageView.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(imageView)
                NSLayoutConstraint.activate([
                    imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    imageView.topAnchor.constraint(equalTo: view.topAnchor),
                    imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                ])
                self.imageView = imageView
            }
            if backgroundDim > 0 {
                let dim = UIView()
                dim.backgroundColor = UIColor.black.withAlphaComponent(backgroundDim)
                dim.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(dim)
                NSLayoutConstraint.activate([
                    dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    dim.topAnchor.constraint(equalTo: view.topAnchor),
                    dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                ])
            }
        }

        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }
}