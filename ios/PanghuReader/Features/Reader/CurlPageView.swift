import SwiftUI
import UIKit

enum CurlPageKind: Equatable, Sendable {
    case text
    /// 1.9.168 邻章占位页：邻章 bundle 还没备齐时先占一页原地等待，
    /// 备齐后 rebuild 原地替换成真实页，不回退整章 loadChapter。
    case placeholder
}

/// 一页正文。页码、字符偏移都来自整章唯一的 NSLayoutManager，
/// 每页只记录自己要绘制的字形范围和顶部位置，不再二次排版。
struct CurlPage: Sendable {
    let kind: CurlPageKind
    let glyphRange: NSRange
    let pageTop: CGFloat
    let start: Int
    let paragraph: Int
    /// 页首段内 UTF-16 偏移（锚点用）：长段跨多页时区分同段
    /// 各页，恢复/重排不再 lastIndex 落到该段最后一页。
    var charOffset: Int = 0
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
    let palette: ReaderPalette?
    /// 排版时气泡取样底色用的背景身份（阶段 D：不进分页 key，
    /// 命中缓存时与新 config 比对，不同则原地换色不重排）。
    let backgroundKey: String
    /// 菜单落位：气泡/热评模板的颜色指纹（只改色不改几何）。内存命中时
    /// 与新 config 比对，不同则 recolor 原地换色，不重排。
    let commentColorKey: String
    /// 四期 CSS 颜色指纹：只改色时与新 config 比对，不同则 recolor。
    let cssColorKey: String
    let pages: [CurlPage]
    let textLength: Int
    /// 第一页顶部给浮层大章节名留的高度；只有第一页正文的绘制/命中换算要多让出这一截。
    /// 1.9.129：恢复 1.9.95 的浮层标题——大标题回左上角，第 1 页正文再让出这截。
    let firstPageTitleReserve: CGFloat
    /// 1.9.98：本章行内气泡附件（段号 → 附件），init 时枚举 storage 一次建成。
    /// withBackground 复用同一份 storage 时登记的是同一批附件对象，
    /// 揭示进度天然共享；新排版（新 storage）则从 0 开始，由 Coordinator
    /// 按已揭示状态整批置满，不重播淡入。
    let bubbleAttachments: [Int: DpBubbleAttachment]

    /// 把指定段的气泡揭示进度置为 progress（0…1），返回是否找到附件。
    /// 只改附件的透明度图、不改 bounds，layoutManager 不重新排版；
    /// 调用方负责对可见页 setNeedsDisplay。快照里没有的段（本章无槽位）
    /// 返回 false，调用方直接跳过——评论到了也不在本章现排。
    @discardableResult
    func setBubbleReveal(_ paragraph: Int, progress: CGFloat) -> Bool {
        guard let attachment = bubbleAttachments[paragraph] else { return false }
        attachment.revealProgress = min(1, max(0, progress))
        return true
    }

    private func isFirstTextPage(_ page: CurlPage) -> Bool {
        guard page.kind == .text,
              let first = pages.first(where: { $0.kind == .text }) else { return false }
        return page.start == first.start && page.glyphRange == first.glyphRange
    }

    /// 这一页正文第一行的实际顶部：第一页在常规上边距之外再加标题预留。
    /// 1.9.129：恢复 1.9.95 的浮层标题预留（1.9.96 标题进流时删掉）。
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

    /// 背景/调色只影响绘制、不影响分页几何（PF-09/阶段 D）：同一份
    /// 排版换背景或换 palette 时，复用同一份 storage/layoutManager/
    /// textContainer/pages，只换绘制字段，不重新分页。storage 里的
    /// 字色与气泡/卡片位图颜色由 CurlPaginator.recolor 原地更新。
    func withBackground(image: UIImage?, dim: Double,
                        palette: ReaderPalette?, backgroundKey: String,
                        commentColorKey: String? = nil,
                        cssColorKey: String? = nil) -> CurlChapterLayout {
        CurlChapterLayout(
            storage: storage,
            layoutManager: layoutManager,
            textContainer: textContainer,
            textInsets: textInsets,
            theme: theme,
            backgroundImage: image,
            backgroundDim: dim,
            palette: palette,
            backgroundKey: backgroundKey,
            commentColorKey: commentColorKey ?? self.commentColorKey,
            cssColorKey: cssColorKey ?? self.cssColorKey,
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
        palette: ReaderPalette? = nil,
        backgroundKey: String = "",
        commentColorKey: String = "",
        cssColorKey: String = "",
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
        self.palette = palette
        self.backgroundKey = backgroundKey
        self.commentColorKey = commentColorKey
        self.cssColorKey = cssColorKey
        self.pages = pages
        self.textLength = storage.length
        self.firstPageTitleReserve = firstPageTitleReserve
        var found: [Int: DpBubbleAttachment] = [:]
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, _, _ in
            if let bubble = value as? DpBubbleAttachment {
                found[bubble.paragraph] = bubble
            }
        }
        self.bubbleAttachments = found
    }
}

/// 段评气泡的行内附件（1.9.98）：气泡是排版文本里的一个字符，随段落
/// 末行一起排版，永不压字。baseImage 是开章快照的条数渲出的位图；
/// 揭示动画只改透明度、不改 bounds，所以淡入不触发布局。
/// 绘制时 layoutManager 调 image(forBounds:...) 取图——这里按揭示进度
/// 返回带透明度的版本；进度 0 时返回全透明图（槽位仍占排版位置，
/// 画出来什么都没有，不留“有字没气泡”的错位）。
final class DpBubbleAttachment: NSTextAttachment {
    let paragraph: Int
    private(set) var baseImage: UIImage
    /// 揭示进度 0…1：0 全透明、1 全显。只影响绘制取图，不影响排版。
    var revealProgress: CGFloat = 0
    /// 按 0.05 步进缓存的淡入图：动画 5 步只渲 5 张，不每帧重渲。
    private var fadedCache: [Int: UIImage] = [:]

    init(paragraph: Int, baseImage: UIImage) {
        self.paragraph = paragraph
        self.baseImage = baseImage
        super.init(data: nil, ofType: nil)
        self.image = baseImage
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 阶段 D 换色：换成新 palette/背景取样色重渲的同尺寸气泡图。
    /// bounds 与 revealProgress 不动，排版几何不变、不重排；
    /// 淡入缓存作废，下次取图按新图重渲淡入版本。
    func replaceBaseImage(_ image: UIImage) {
        baseImage = image
        self.image = image
        fadedCache.removeAll()
    }

    override func image(forBounds imageBounds: CGRect, textContainer: NSTextContainer?, characterIndex charIndex: Int) -> UIImage? {
        let progress = min(1, max(0, revealProgress))
        if progress >= 1 { return baseImage }
        let step = Int((progress * 20).rounded())
        if let cached = fadedCache[step] { return cached }
        let rendered = Self.faded(baseImage, alpha: CGFloat(step) / 20)
        fadedCache[step] = rendered
        return rendered
    }

    private static func faded(_ image: UIImage, alpha: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            // alpha 0 时画出来就是全透明同尺寸图，占位还在。
            image.draw(at: .zero, blendMode: .normal, alpha: alpha)
        }
    }
}

/// 三点脉冲卡附件（artv11）：加载中 Top-3 卡图是后台渲的
/// 9 帧动图（ReaderCardBitmapRenderer），附件按墙钟取当前
/// 帧，bounds 不变、不重排；可见页由 CurlTextPageView 的
/// 10fps display link 轻量重绘驱动轮播，主线程不重渲整卡。
/// recolor 换图走 image 的 didSet 同步帧集：新图是动图换
/// 新帧、静态图退回单帧，几何一律不动。
final class PulseCardAttachment: NSTextAttachment {
    private var frames: [UIImage] = []
    private var cycleDuration: TimeInterval = 1.0 / 1.1

    override var image: UIImage? {
        didSet { syncFrames() }
    }

    init(animatedImage: UIImage) {
        super.init(data: nil, ofType: nil)
        self.image = animatedImage
        // init 内赋值不保证触发 didSet，显式同步一次。
        syncFrames()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func syncFrames() {
        if let image, let images = image.images, images.count > 1 {
            frames = images
            cycleDuration = image.duration > 0 ? image.duration : 1.0 / 1.1
        } else if let image {
            frames = [image]
        } else {
            frames = []
        }
    }

    override func image(
        forBounds imageBounds: CGRect,
        textContainer: NSTextContainer?,
        characterIndex charIndex: Int
    ) -> UIImage? {
        guard frames.count > 1 else { return frames.first ?? image }
        let phase = Date().timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: cycleDuration) / cycleDuration
        let index = min(
            frames.count - 1, max(0, Int(phase * Double(frames.count))))
        return frames[index]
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
    /// 1.9.129：恢复 1.9.95 的预留（1.9.96 标题进流时删掉）；title 字段
    /// 不再拼进正文，只保留作分页键组成的一部分。
    var firstPageTitleReserve: CGFloat = 0
    var backgroundImage: UIImage? = nil
    var backgroundDim: Double = 0
    /// 背景身份（ReaderView.readerBackgroundKey，与 GlassTintCache 共用）：
    /// 卷页气泡/卡片取样底色的缓存 key；只进位图颜色，不进分页几何。
    var backgroundKey: String = ""
    var palette: ReaderPalette? = nil
    /// 段落序号 → 热评卡片图（卷页模式把卡片渲染成附件插在正文里）
    var inlineCardImages: [Int: UIImage] = [:]
    /// 单张卡片附件的高度上限（pt）：超过就按页高切成多片（RC-L2）。
    /// 0 表示不切片；CurlPaginator.layout 会按分页尺寸算出该值。
    /// 它由尺寸/标题预留/行高导出（这三项已在分页缓存 key 里），不单独进 key。
    var maxCardAttachmentHeight: CGFloat = 0
    /// 段落序号 → 卡片身份（段评卡片图地址哈希 / 神评 id）：同一段的卡片内容
    /// 或图换了、高度变了，分页键必须变，否则命中旧分页、卡片按旧高度排版被裁剪。
    var inlineCardKeys: [Int: String] = [:]
    /// 章末 Top-3 本章说卡片在 inlineCardImages 里的段号键（= 段数，恒越界）：
    /// 该键对应的附件点按走 panghu-top3://（整卡一个动作 → 全章扁平列表），
    /// 而不是 panghu-card://段号。nil 表示本章无 Top-3 卡片。
    var top3CardParagraph: Int? = nil
    /// 本章还有卡片图没加载完：这次排的是无卡片版，不要写入磁盘缓存，
    /// 否则图到了之后还可能命中这份无卡片分页。
    var cardsPending: Bool = false
    var inlineCardWidth: CGFloat = 0
    /// 菜单落位：段评气泡样式与热评卡模板（外观面板配置）。
    /// 尺寸字段进 commentSizeKey（排版失效键），颜色字段进
    /// commentColorKey（recolor，不重排）。
    var bubble: BubbleStyleConfig = BubbleStyleConfig()
    var hotTemplate: HotCardTemplate = HotCardTemplate()
    var commentSizeKey: String { bubble.sizeKey + ";" + hotTemplate.sizeKey }
    var commentColorKey: String { bubble.colorKey + ";" + hotTemplate.fullKey }
    /// 四期 CSS 叠加层（空 = 现有行为）。几何指纹进 layoutKey，
    /// 颜色指纹走 recolor；逐段求值在 makeAttributed。
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false
    var cssPageMode: String = "curl"
    /// body 下标 → 段号（分页器传入，CSS 逐段 ctx 用）。
    var cssParagraphMap: [Int] = []
    /// 固定行数分页：按行高把每页切成相同行数，保证每页首/末行在同一基线。
    var fixedLineCount: Bool = true
    /// 主线程快照（阶段2 TextKit 后台分页，孤岛口径：后台排版不碰
    /// UIScreen.main / GlassTintCache）。CurlPaginator 三个入口
    /// （layout / cachedLayout / layoutOffMain）在主线程把屏幕
    /// scale、viewport、气泡取样底色快照进这三个字段再下发，
    /// makeAttributed / dpAttachment / recolor 只读快照。
    /// 默认值 0 / .zero / nil 表示未快照，此时 effective* 回退
    /// 读 UIScreen.main（仅主线程同步兜底路径会走到）。
    /// 快照字段不进 layoutKey：scale/viewport 只影响 CSS 求值与
    /// 气泡位图分辨率，口径与旧版读 UIScreen.main 时一致；
    /// artFill 本就是颜色类，走 recolor 不重排。
    var snapshotScale: CGFloat = 0
    var snapshotViewport: CGSize = .zero
    var snapshotArtFill: UIColor? = nil

    /// CSS 求值用的 viewport：优先主线程快照，未快照才读屏幕
    /// （后台路径必经入口快照，不会走到回退分支）。
    var effectiveViewport: CGSize {
        snapshotViewport == .zero ? UIScreen.main.bounds.size : snapshotViewport
    }

    /// 气泡位图渲染 scale：优先主线程快照，未快照才读屏幕。
    var effectiveScale: CGFloat {
        snapshotScale > 0 ? snapshotScale : UIScreen.main.scale
    }

    var font: UIFont {
        if !fontName.isEmpty, let custom = UIFont(name: fontName, size: fontSize) {
            return custom
        }
        return UIFont.systemFont(ofSize: fontSize)
    }

    var textColor: UIColor {
        UIColor(palette?.text ?? theme.text)
    }

    /// 标题色：1.9.100 自定义主题可单独改；没自定义主题时就是正文色（今天的行为）。
    var titleColor: UIColor {
        UIColor(palette?.titleText ?? theme.text)
    }

    var accentColor: UIColor {
        UIColor(palette?.accent ?? theme.text)
    }

    /// 卷页段评气泡的近似底色（不是真玻璃）：位图里没有 compositor 背景可采样，
    /// 只能用取样色/主题底色加深后的实色模拟玻璃色调；取样色按 backgroundKey
    /// 缓存、后台算好，未算好时用主题底色兜底。自定义图切图后、主题切换后，
    /// 下次重排即用新色（背景单变不重排，见 TH-L1）。
    /// 1.9.100：自定义主题的气泡色单独走 palette.bubbleFill，不再与热评卡共用 artFill。
    var artFill: UIColor {
        // 主线程已快照时直接用快照，后台排版不触碰 GlassTintCache
        // （其线程安全性未核实，保守不在后台读）。
        if let snapshotArtFill { return snapshotArtFill }
        if let palette { return UIColor(palette.bubbleFill) }
        let base: Color
        if !backgroundKey.isEmpty, let avg = GlassTintCache.averageColor(forKey: backgroundKey) {
            base = avg
        } else {
            base = theme.tintBaseColor
        }
        return UIColor(base.mixed(toward: theme.text, amount: theme.isDark ? 0.10 : 0.06))
    }

    var artStroke: UIColor {
        accentColor.withAlphaComponent(0.55)
    }

    /// renderScale：主线程快照的屏幕 scale（后台排版传入，避免
    /// UIGraphicsImageRenderer 默认格式读 UIScreen.main）；0 = 默认格式。
    static func dpAttachment(count: Int, paragraph: Int, color: UIColor, fill: UIColor, stroke: UIColor, maxHeight: CGFloat = 26, bubble: BubbleStyleConfig = BubbleStyleConfig(), palette: ReaderPalette? = nil, isDark: Bool = false, cssLabel: String? = nil, cssStyle: String? = nil, cssFill: UIColor? = nil, cssTextColor: UIColor? = nil, cssFontScale: Double = 1, cssBubbleImage: String? = nil, cssCornerRadius: CGFloat? = nil, renderScale: CGFloat = 0) -> NSAttributedString? {
        // 菜单落位：样式三选一（对话气泡/胶囊/纯数字）+ 数字模式 +
        // 热度阈值换色/换样式。尺寸随样式与 label 变，调用方已把
        // bubble.sizeKey 并入排版失效键；只改色时 recolor 按同尺寸重渲。
        let label = cssLabel ?? bubble.label(count: count)
        let style = cssStyle ?? bubble.effectiveStyle(count: count)
        var colors = bubble.uiColors(
            count: count, palette: palette, accent: color,
            fill: fill, stroke: stroke, isDark: isDark)
        if let cssFill { colors = (text: colors.text, fill: cssFill, stroke: colors.stroke) }
        if let cssTextColor { colors = (text: cssTextColor, fill: colors.fill, stroke: colors.stroke) }
        let height = max(14, min(26 * CGFloat(cssFontScale), maxHeight))
        let font = UIFont.systemFont(ofSize: min(12 * CGFloat(cssFontScale), height * 0.46), weight: .semibold)
        let textWidth = (label as NSString).size(withAttributes: [.font: font]).width
        // 五期图片气泡：-cay-bubble: url(asset:/data:/https:)，
        // SVG 先替换 {{count}}/{{color}}，数字居中叠在图上
        // （SVG 已含 {{count}} 时可用 -cay-bubble-text: none 去重）。
        let bubbleImage = cssBubbleImage.map {
            ReaderCSSImageLoader.shared.image(
                for: $0, count: count,
                colorHex: (cssTextColor ?? colors.text).cssHexString)
        }
        let width: CGFloat
        if let bubbleImage, bubbleImage.size.height > 0 {
            width = min(96, max(24, height * bubbleImage.size.width
                                / bubbleImage.size.height))
        } else {
            switch style {
            case "plain":
                width = max(16, textWidth + 8)
            case "capsule":
                width = max(30, textWidth + 18)
            default:
                width = max(34, textWidth + 20)
            }
        }
        let rendererFormat = UIGraphicsImageRendererFormat.default()
        if renderScale > 0 { rendererFormat.scale = renderScale }
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height), format: rendererFormat)
        let image = renderer.image { _ in
            if let bubbleImage {
                bubbleImage.draw(in: CGRect(x: 0, y: 0,
                                            width: width, height: height))
            } else if style != "plain" {
                let path = UIBezierPath()
                if let cssCornerRadius, cssCornerRadius < 999 {
                    path.append(UIBezierPath(
                        roundedRect: CGRect(x: 0.5, y: 0.5, width: width - 1, height: height - 1),
                        cornerRadius: min(cssCornerRadius, height / 2)))
                } else if style == "capsule" {
                    let radius = height / 2
                    path.append(UIBezierPath(
                        roundedRect: CGRect(x: 0.5, y: 0.5, width: width - 1, height: height - 1),
                        cornerRadius: radius))
                } else {
                    // 对话气泡：尾巴占底部 tailHeight，总高不变（不改行高）；
                    // 胶囊体 = 总高 − 尾巴，文字按胶囊体居中（原口径）。
                    let tailHeight: CGFloat = 5
                    let bodyHeight = height - tailHeight
                    let cornerRadius = bodyHeight / 2
                    let tailTipX: CGFloat = min(16, width / 2)
                    let tailHalfWidth: CGFloat = 6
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
                }
                // 近似玻璃：实色取样底 + 描边（位图无 backdrop 可采样）。
                colors.fill.setFill()
                path.fill()
                colors.stroke.setStroke()
                path.lineWidth = 1
                path.stroke()
            }
            let bodyHeight = bubbleImage != nil
                ? height
                : (style == "dialogue" ? height - 5 : height)
            (label as NSString).draw(
                at: CGPoint(x: (width - textWidth) / 2, y: (bodyHeight - font.lineHeight) / 2),
                withAttributes: [.font: font, .foregroundColor: colors.text]
            )
        }
        // 气泡附件：揭示动画只改透明度图、不改 bounds，淡入不触发布局。
        let attachment = DpBubbleAttachment(paragraph: paragraph, baseImage: image)
        attachment.bounds = CGRect(x: 0, y: -(height - font.lineHeight) / 2, width: width, height: height)
        let attributed = NSMutableAttributedString(attachment: attachment)
        attributed.addAttribute(.link, value: "panghu-dp://\(count)/\(paragraph)", range: NSRange(location: 0, length: attributed.length))
        return attributed
    }

    static func cardAttachment(image: UIImage, width: CGFloat, paragraph: Int, maxHeight: CGFloat = 0, link: String? = nil) -> NSAttributedString? {
        guard image.size.width > 0 else { return nil }
        let targetWidth = max(120, width)
        let height = image.size.height * targetWidth / image.size.width
        // 单张卡片高于一页时不能整行塞进一页：分页在行首不拆行、绘制又按页框裁剪，
        // 下半部分永远看不到。超高时按页高切成多片，每片单独成行，分页可在片间断页（RC-L2）。
        if maxHeight > 0, height > maxHeight,
           let sliced = Self.slicedCardAttachment(image: image, targetWidth: targetWidth, maxHeight: maxHeight, paragraph: paragraph, link: link) {
            return sliced
        }
        // 动图（加载中 Top-3 三点脉冲）走脉冲附件轮播帧；
        // 普通卡图仍是静态附件。两者 bounds 口径一致。
        let attachment: NSTextAttachment
        if (image.images?.count ?? 0) > 1 {
            attachment = PulseCardAttachment(animatedImage: image)
        } else {
            attachment = NSTextAttachment()
            attachment.image = image
        }
        attachment.bounds = CGRect(x: 0, y: 0, width: targetWidth, height: height)
        let attributed = NSMutableAttributedString(attachment: attachment)
        attributed.addAttribute(
            .link,
            value: link ?? "panghu-card://\(paragraph)",
            range: NSRange(location: 0, length: attributed.length)
        )
        return attributed
    }

    /// 卡图占位附件（目标2）：卡图还在后台渲时先按固定高度占位，
    /// 分页只算一次；后台图到了换成同宽同高的真卡附件，
    /// 附件 bounds 不变，页范围/页数不变，不重排。
    /// height 必须传 ReaderCardBitmapRenderer spec 的
    /// measuredHeight（与后台渲出的图同高）；若缓存里已有旧版
    /// ImageRenderer 卡图且高度不同，应直接用旧图排版，
    /// 不要占位后换图（高度差会改页数）。
    /// 占位图是 1×1 透明图拉伸到 bounds，纯占位不占内存；
    /// 点按链接与真卡一致，等待期间点按行为不变。
    static func placeholderCardAttachment(width: CGFloat, height: CGFloat, paragraph: Int, link: String? = nil) -> NSAttributedString? {
        guard width > 0, height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let transparent = UIGraphicsImageRenderer(
            size: CGSize(width: 1, height: 1), format: format
        ).image { _ in }
        let attachment = NSTextAttachment()
        attachment.image = transparent
        attachment.bounds = CGRect(
            x: 0, y: 0, width: max(120, width), height: height
        )
        let attributed = NSMutableAttributedString(attachment: attachment)
        attributed.addAttribute(
            .link,
            value: link ?? "panghu-card://\(paragraph)",
            range: NSRange(location: 0, length: attributed.length)
        )
        return attributed
    }

    /// 把超高卡片图按像素等分成若干片，每片高度不超过 maxHeight。
    /// 只处理 orientation 为 up 的图（ImageRenderer 产出的卡片图都是 up）：
    /// 其它朝向的像素行列与显示尺寸对不上，切片会切错方向，直接返回 nil 走单片老路。
    private static func slicedCardAttachment(image: UIImage, targetWidth: CGFloat, maxHeight: CGFloat, paragraph: Int, link: String? = nil) -> NSAttributedString? {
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
                value: link ?? "panghu-card://\(paragraph)",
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
    /// 段评气泡/热评卡片会被替换成附件，长度和纯文本不同，进度映射靠这张表。
    /// 非主线程隔离（阶段2）：只读 config 快照字段
    /// （effectiveViewport/effectiveScale/snapshotArtFill），
    /// 不读 UIScreen.main、不碰 GlassTintCache；CSS 非空时
    /// 会碰 ReaderCSS 求值与 ReaderCSSImageLoader（均已核实线程安全），入口已
    /// 保守回退主线程（见 CurlPaginator.layoutOffMain），
    /// 故后台调用时 CSS 必为空。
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

        // 四期 CSS-1：逐段求值。段号优先查分页器传入的 paragraphMap，
        // 没有时按换行序推；段文本剥标记后喂 [text~=] 等条件，count
        // 取该段气泡标记条数。CSS 为空时整段跳过，行为与旧版逐字一致。
        let cssEnabled = !css.content.isEmpty
        var cssCountByParagraph: [Int: Int] = [:]
        var cssTextByParagraph: [Int: String] = [:]
        if cssEnabled {
            if let markerRegex = try? NSRegularExpression(pattern: "💬(-?\\d+)(?:/(-?\\d+))?") {
                for match in markerRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
                where match.range(at: 2).location != NSNotFound {
                    let count = Int(nsText.substring(with: match.range(at: 1))) ?? 0
                    let para = Int(nsText.substring(with: match.range(at: 2))) ?? 0
                    cssCountByParagraph[para] = count
                }
            }
            let segments = text.components(separatedBy: "\n")
            for (idx, segment) in segments.enumerated() {
                let cleaned = segment
                    .replacingOccurrences(of: "💬[0-9/-]+", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "\u{0003}CARD-?[0-9]+\u{0003}", with: "", options: .regularExpression)
                cssTextByParagraph[idx] = cleaned
            }
        }
        func paragraphIndex(at location: Int) -> Int {
            if cssParagraphMap.indices.contains(location) {
                return max(0, cssParagraphMap[location])
            }
            return nsText.substring(to: min(location, nsText.length))
                .components(separatedBy: "\n").count - 1
        }
        var cssStyleCache: [Int: ReaderCSSStyle] = [:]
        func cssStyle(forParagraph para: Int) -> ReaderCSSStyle {
            if let cached = cssStyleCache[para] { return cached }
            let context = ReaderCSSContext(
                text: cssTextByParagraph[para] ?? "",
                count: cssCountByParagraph[para] ?? 0,
                index: para,
                total: max(1, cssTextByParagraph.count),
                dark: cssDark,
                width: Double(effectiveViewport.width),
                height: Double(effectiveViewport.height),
                pageMode: cssPageMode)
            let style = css.content.resolve(part: nil, context: context, baseFontSize: fontSize)
            cssStyleCache[para] = style
            return style
        }
        func cssBubbleStyle(forParagraph para: Int, count: Int) -> ReaderCSSStyle {
            let context = ReaderCSSContext(
                text: cssTextByParagraph[para] ?? "", count: count,
                index: para, total: max(1, cssTextByParagraph.count),
                dark: cssDark,
                width: Double(effectiveViewport.width),
                height: Double(effectiveViewport.height),
                pageMode: cssPageMode)
            return css.content.resolve(part: "bubble", context: context, baseFontSize: fontSize)
        }
        func attributes(forParagraph para: Int) -> [NSAttributedString.Key: Any] {
            guard cssEnabled else { return baseAttributes }
            let style = cssStyle(forParagraph: para)
            if style.isEmpty { return baseAttributes }
            var attrs = baseAttributes
            let paraStyle = NSMutableParagraphStyle()
            paraStyle.lineSpacing = paragraph.lineSpacing
            paraStyle.paragraphSpacing = paragraph.paragraphSpacing
            paraStyle.alignment = paragraph.alignment
            paraStyle.firstLineHeadIndent = paragraph.firstLineHeadIndent
            paraStyle.headIndent = paragraph.headIndent
            paraStyle.tailIndent = paragraph.tailIndent
            let viewport = effectiveViewport
            var size = fontSize
            if let v = style.length("font-size", baseFontSize: fontSize, viewport: viewport) {
                size = min(48, max(8, v))
            }
            var uiFont = fontName.isEmpty
                ? UIFont.systemFont(ofSize: size)
                : (UIFont(name: fontName, size: size) ?? UIFont.systemFont(ofSize: size))
            if let family = style["font-family"] {
                for candidate in family.split(separator: ",") {
                    let name = candidate.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    let mapped: String?
                    switch name.lowercased() {
                    case "serif": mapped = "Songti SC"
                    case "rounded": mapped = nil
                    case "monospace": mapped = "Menlo"
                    case "system-ui", "-apple-system", "sans-serif": mapped = nil
                    default: mapped = name
                    }
                    if let mapped, let custom = UIFont(name: mapped, size: size) {
                        uiFont = custom
                        break
                    }
                    if mapped == nil {
                        uiFont = name.lowercased() == "rounded"
                            ? UIFont.systemFont(ofSize: size, weight: .regular)
                            : UIFont.systemFont(ofSize: size)
                        break
                    }
                }
            }
            if let weightRaw = style["font-weight"]?.lowercased() {
                let weight: UIFont.Weight
                switch weightRaw {
                case "bold", "700": weight = .bold
                case "semibold", "600": weight = .semibold
                case "medium", "500": weight = .medium
                case "light", "300": weight = .light
                case "heavy", "800", "900": weight = .heavy
                default: weight = .regular
                }
                if let descriptor = uiFont.fontDescriptor.withSymbolicTraits(
                    weight == .bold || weight == .heavy || weight == .semibold ? .traitBold : []) {
                    uiFont = UIFont(descriptor: descriptor, size: size)
                }
            }
            if style["font-style"]?.lowercased() == "italic"
                || style["font-style"]?.lowercased() == "oblique" {
                if let descriptor = uiFont.fontDescriptor.withSymbolicTraits(.traitItalic) {
                    uiFont = UIFont(descriptor: descriptor, size: size)
                }
            }
            attrs[.font] = uiFont
            if let color = style.color("color") {
                attrs[.foregroundColor] = color
            }
            if let opacity = style.number("opacity") {
                let base = (attrs[.foregroundColor] as? UIColor) ?? textColor
                attrs[.foregroundColor] = base.withAlphaComponent(CGFloat(min(1, max(0, opacity))))
            }
            if let bg = style.color("text-background") ?? style.color("-cay-text-background")
                ?? style.color("mark") {
                attrs[.backgroundColor] = bg
            }
            if let spacing = style.length("letter-spacing", baseFontSize: size, viewport: viewport) {
                attrs[.kern] = NSNumber(value: spacing)
            } else if style["letter-spacing"]?.lowercased() == "normal" {
                attrs[.kern] = NSNumber(value: 0)
            }
            if let lh = style["line-height"] {
                if let multiple = Double(lh) {
                    paraStyle.lineSpacing = max(0, size * (multiple - 1))
                } else if let v = style.length("line-height", baseFontSize: size, viewport: viewport) {
                    paraStyle.lineSpacing = max(0, v - uiFont.lineHeight)
                }
            }
            if let indent = style.length("text-indent", baseFontSize: size, viewport: viewport) {
                paraStyle.firstLineHeadIndent = max(0, indent)
            }
            if let align = style["text-align"]?.lowercased() {
                paraStyle.alignment = align == "center" ? .center
                    : (align == "right" ? .right
                       : (align == "justify" ? .justified : .left))
            }
            if let v = style.length("margin-bottom", baseFontSize: size, viewport: viewport) {
                paraStyle.paragraphSpacing = max(0, v)
            }
            if let v = style.length("margin-left", baseFontSize: size, viewport: viewport) {
                paraStyle.headIndent = max(0, v)
                paraStyle.firstLineHeadIndent += max(0, v)
            }
            if let v = style.length("margin-right", baseFontSize: size, viewport: viewport) {
                paraStyle.tailIndent = -max(0, v)
            }
            if let decoration = style["text-decoration"]?.lowercased()
                ?? style["text-decoration-line"]?.lowercased() {
                if decoration.contains("underline") {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                if decoration.contains("line-through") {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            if let decoColor = style.color("text-decoration-color") {
                attrs[.underlineColor] = decoColor
                attrs[.strikethroughColor] = decoColor
            }
            if let stroke = style["-webkit-text-stroke"] ?? style["text-stroke"] {
                let parts = stroke.split(separator: " ").map(String.init)
                if let first = parts.first,
                   let width = ReaderCSSValue.length(first, baseFontSize: size,
                                                     percentBase: size, viewport: viewport) {
                    attrs[.strokeWidth] = NSNumber(value: -width / size * 100)
                }
                for part in parts.dropFirst() {
                    if let color = ReaderCSSValue.color(part) {
                        attrs[.strokeColor] = color
                    }
                }
            }
            if style.isInvisible {
                attrs[.foregroundColor] = UIColor.clear
            }
            attrs[.paragraphStyle] = paraStyle
            attrs[NSAttributedString.Key("panghu.cssParagraph")] = NSNumber(value: para)
            return attrs
        }

        func appendPlain(_ range: NSRange) {
            guard range.length > 0 else { return }
            if !cssEnabled {
                output.append(NSAttributedString(
                    string: nsText.substring(with: range),
                    attributes: baseAttributes))
                for offset in 0..<range.length {
                    plainMap.append(range.location + offset)
                }
                return
            }
            // 五期逐段处理：按换行切段，content 替换、::before/::after
            // 文字与图片进排版、::match 片段高亮；plainMap 对替换/
            // 伪元素字符映射到段首偏移，进度换算不串段。
            var chunkStart = range.location
            let rangeEnd = NSMaxRange(range)
            while chunkStart < rangeEnd {
                var chunkEnd = chunkStart
                while chunkEnd < rangeEnd
                        && nsText.character(at: chunkEnd) != 10 {
                    chunkEnd += 1
                }
                let chunk = NSRange(location: chunkStart,
                                    length: chunkEnd - chunkStart)
                let hasNewline = chunkEnd < rangeEnd
                appendParagraphChunk(chunk)
                if hasNewline {
                    let para = paragraphIndex(at: chunk.location)
                    if !cssStyle(forParagraph: para).isHidden {
                        output.append(NSAttributedString(
                            string: "\n",
                            attributes: attributes(forParagraph: para)))
                        plainMap.append(chunkEnd)
                    }
                }
                chunkStart = chunkEnd + (hasNewline ? 1 : 0)
            }
        }

        func appendParagraphChunk(_ chunk: NSRange) {
            let para = paragraphIndex(at: chunk.location)
            let style = cssStyle(forParagraph: para)
            if style.isHidden {
                // display:none 整段去掉（几何类，已进 layoutKey）。
                return
            }
            let attrs = attributes(forParagraph: para)
            let baseFont = (attrs[.font] as? UIFont) ?? font
            let count = cssCountByParagraph[para] ?? 0
            let isParagraphStart = chunk.location == 0
                || nsText.character(at: chunk.location - 1) == 10
            let chunkEnd = NSMaxRange(chunk)
            // 段末判定只看下一 UTF-16 单元（换行/💬代理对首/\u{0003}），
            // 不取后缀子串，避免整章 O(n²)。
            let nextUnit: unichar? = chunkEnd < nsText.length
                ? nsText.character(at: chunkEnd) : nil
            let isParagraphEnd = nextUnit == nil || nextUnit == 10
                || nextUnit == 0xD83D || nextUnit == 3
            func appendAdvanced(_ attributed: NSAttributedString) {
                output.append(attributed)
                for _ in 0..<attributed.length {
                    plainMap.append(chunk.location)
                }
            }
            if isParagraphStart {
                let before = style.beforeStyle
                if !before.contentParts.isEmpty && !before.isHidden {
                    appendAdvanced(ReaderCSSAttributed.attributedContent(
                        parts: before.contentParts, style: before,
                        baseAttributes: attrs, baseFont: baseFont,
                        count: count))
                }
            }
            let contentParts = style.contentParts
            if isParagraphStart && !contentParts.isEmpty {
                // content 替换整段（{{text}} 已在求值期展开为原文）。
                appendAdvanced(ReaderCSSAttributed.attributedContent(
                    parts: contentParts, style: style,
                    baseAttributes: attrs, baseFont: baseFont,
                    count: count))
            } else if chunk.length > 0 {
                var string = nsText.substring(with: chunk)
                if let transform = style["text-transform"]?.lowercased() {
                    switch transform {
                    case "uppercase": string = string.uppercased()
                    case "lowercase": string = string.lowercased()
                    case "capitalize": string = string.capitalized
                    default: break
                    }
                }
                let start = output.length
                output.append(NSAttributedString(string: string,
                                                 attributes: attrs))
                for offset in 0..<chunk.length {
                    plainMap.append(chunk.location + offset)
                }
                // ::match 片段高亮（字号恒跟正文，重叠后者赢）。
                ReaderCSSAttributed.applyMatch(
                    style.matchRules, to: output,
                    range: NSRange(location: start,
                                   length: output.length - start),
                    baseFont: baseFont)
            }
            if isParagraphEnd {
                let after = style.afterStyle
                if !after.contentParts.isEmpty && !after.isHidden {
                    appendAdvanced(ReaderCSSAttributed.attributedContent(
                        parts: after.contentParts, style: after,
                        baseAttributes: attrs, baseFont: baseFont,
                        count: count))
                }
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
                    // 四期 CSS 气泡：整体 -cay-bubble/-text 与 .bubble 部分，
                    // .bubble 优先（CSS_GUIDE 明示）；none 隐藏气泡。
                    var cssBubbleLabel: String?
                    var cssBubbleStyleName: String?
                    var cssBubbleFill: UIColor?
                    var cssBubbleText: UIColor?
                    var cssBubbleScale = 1.0
                    var cssBubbleHidden = false
                    var cssBubbleImage: String?
                    var cssBubbleRadius: CGFloat?
                    if cssEnabled {
                        let overall = cssStyle(forParagraph: paragraph)
                        let bubblePart = cssBubbleStyle(forParagraph: paragraph, count: count)
                        if bubblePart.isHidden { cssBubbleHidden = true }
                        let bubbleValue = bubblePart["-cay-bubble"] ?? overall["-cay-bubble"]
                        if let bubbleValue {
                            let v = bubbleValue.trimmingCharacters(in: .whitespaces)
                            if v.lowercased() == "none" {
                                cssBubbleHidden = true
                            } else if v.contains("对话气泡") {
                                cssBubbleStyleName = "dialogue"
                            } else if v.contains("胶囊") {
                                cssBubbleStyleName = "capsule"
                            } else if v.contains("纯数字") {
                                cssBubbleStyleName = "plain"
                            }
                            // 五期图片气泡：url(asset:/data:/https:)。
                            cssBubbleImage = ReaderCSSContent.urlInner(v)
                        }
                        if let textValue = bubblePart["-cay-bubble-text"] ?? overall["-cay-bubble-text"] {
                            let v = textValue.trimmingCharacters(in: .whitespaces)
                            if v.lowercased() == "none" {
                                cssBubbleLabel = ""
                            } else {
                                cssBubbleLabel = v
                                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                                    .replacingOccurrences(of: "{{count}}", with: String(count))
                            }
                        }
                        if cssBubbleImage == nil {
                            cssBubbleImage = ReaderCSSContent.urlInner(
                                bubblePart["-cay-bubble-image"]
                                ?? overall["-cay-bubble-image"]
                                ?? bubblePart["background-image"]
                                ?? overall["background-image"])
                        }
                        cssBubbleFill = bubblePart.color("color")
                            ?? bubblePart.color("background-color")
                            ?? bubblePart.color("background")
                        let radiusValues = ReaderCSSRegionValues(
                            style: bubblePart, baseFontSize: 12)
                        cssBubbleRadius = radiusValues.hasShape
                            ? radiusValues.cornerRadius : nil
                        cssBubbleText = bubblePart.color("-cay-bubble-number-color")
                        if let fs = bubblePart.length("font-size", baseFontSize: fontSize,
                                                      viewport: effectiveViewport) {
                            cssBubbleScale = min(2, max(0.5, fs / 12))
                        }
                    }
                    if cssBubbleHidden {
                        // 隐藏气泡：不拼附件，plainMap 不留位。
                    } else if let attachment = Self.dpAttachment(
                        count: count,
                        paragraph: paragraph,
                        color: accentColor,
                        fill: artFill,
                        stroke: artStroke,
                        maxHeight: font.lineHeight,
                        bubble: bubble,
                        palette: palette,
                        isDark: palette?.isDark ?? theme.isDark,
                        cssLabel: cssBubbleLabel,
                        cssStyle: cssBubbleStyleName,
                        cssFill: cssBubbleFill,
                        cssTextColor: cssBubbleText,
                        cssFontScale: cssBubbleScale,
                        cssBubbleImage: cssBubbleImage,
                        cssCornerRadius: cssBubbleRadius,
                        renderScale: effectiveScale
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
                    cardParagraph.paragraphSpacing = max(0, fontSize * paragraphSpacing * 0.15)
                    // 热评卡片单独占满一行，不跟正文首行缩进
                    cardParagraph.firstLineHeadIndent = 0
                    cardParagraph.alignment = .left
                    let cardAttributes: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: textColor,
                        .paragraphStyle: cardParagraph,
                    ]
                    if let image = inlineCardImages[paragraph],
                       let attachment = Self.cardAttachment(image: image, width: inlineCardWidth, paragraph: paragraph, maxHeight: paragraph == top3CardParagraph ? maxCardAttachmentHeight : 0, link: paragraph == top3CardParagraph ? "panghu-top3://" : nil) {
                        let styled = NSMutableAttributedString(attributedString: attachment)
                        styled.addAttribute(.paragraphStyle, value: cardParagraph, range: NSRange(location: 0, length: styled.length))
                        output.append(styled)
                        // plainMap 与富文本下标一一对应：切片后的卡片占多个字符，
                        // 每个字符都要有一条映射，否则其后页面的 plainStart 全错位。
                        for offset in 0..<styled.length {
                            plainMap.append(
                                matchRange.location + min(offset, max(0, matchRange.length - 1))
                            )
                        }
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

        // 1.9.129：标题已移出正文流（浮层大标题/小标题 HUD），正文不再含
        // 标题段，这里不再给标题加粗体大字样式。
        return (output, plainMap)
    }
}

/// 阅读器分页结果缓存：切章前预排后 5 章，切换时直接复用。
/// 阶段2：内存缓存只在主线程读写（孤岛口径——后台只算排版，
/// 算完单所有权交回主线程存入）；在途去重表也放这里同受
/// MainActor 保护，不另加锁。
@MainActor
final class CurlLayoutCache {
    static let shared = CurlLayoutCache()
    private var storage: [String: CurlChapterLayout] = [:]
    private var order: [String] = []
    /// 在途后台排版（key → 共享任务）：同 key 并发只算一次，
    /// 多等待者共享同一结果。任务为非结构化 Task，等待者取消
    /// 不会取消它，算完照常按 inFlightStoreKeys 存入缓存。
    /// 任务只回 Void（CurlChapterLayout 非 Sendable，不跨任务
    /// 边界传），成品放 inFlightResults 由等待者在主线程取；
    /// 登记保留到最后一个等待者取走为止（期间新调用仍可加入
    /// 已完成的任务直接拿结果，不重复算）。
    var inFlightLayouts: [String: Task<Void, Never>] = [:]
    var inFlightResults: [String: CurlChapterLayout] = [:]
    var inFlightWaiters: [String: Int] = [:]
    /// 在途任务中至少有一个等待者要求存入内存缓存的 key 集合
    /// （storeInMemoryCache=false 的统计路径不强迫常驻，RC-L1；
    /// 只要后来有等待者要求存，仍存）。
    var inFlightStoreKeys: Set<String> = []

    init() {
        // 内存压力淘汰：整章 layout 全清，当前页由分页器强引用不受影响，
        // 回翻时按磁盘页范围重建，不崩、不丢页。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.storage.removeAll()
                self?.order.removeAll()
            }
        }
    }

    func get(_ key: String) -> CurlChapterLayout? {
        guard let value = storage[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return value
    }

    func set(_ key: String, _ layout: CurlChapterLayout) {
        storage[key] = layout
        order.removeAll { $0 == key }
        order.append(key)
        // 阶段 D：上限 8→16，预加载窗口（当前 ± 后 5 章 + 统计变体）
        // 不再互相挤出；每条是一章的 storage/layoutManager，16 章内存
        // 仍在可接受范围（位图附件为主，系统内存警告时靠进程回收）。
        while order.count > 16 {
            let old = order.removeFirst()
            storage.removeValue(forKey: old)
        }
    }
}

/// 后台排版任务包：主线程组装（config 已快照 scale/viewport/
/// 气泡底色），经交接盒单所有权交给执行器，后台取走后主线程
/// 不再触碰这份 config 副本（UIImage 等引用型字段只读共享）。
private struct CurlLayoutJob {
    let key: String
    let text: String
    let size: CGSize
    let config: CurlPageConfig
    let paragraphMap: [Int]
}

/// 单所有权交接盒（阶段2，孤岛口径）：TextKit 栈
/// （NSTextStorage/NSLayoutManager/NSTextContainer）不是
/// Sendable，后台建完整 layout 后装盒交回主线程，主线程
/// take 后才存入内存缓存与绘制；后台 resume 后不再触碰，
/// 主线程交出 job 后也不再触碰。@unchecked Sendable 的
/// 依据是所有权转移而非并发共享：同一时刻只有一侧持有，
/// take 一次即清空，重复 take 直接崩（编程错误，早暴露）。
private final class CurlLayoutTransferBox<Value>: @unchecked Sendable {
    private var value: Value?

    init(_ value: Value) {
        self.value = value
    }

    func take() -> Value {
        guard let value else {
            preconditionFailure("CurlLayoutTransferBox 重复 take：所有权已交出")
        }
        self.value = nil
        return value
    }
}

/// 串行后台排版执行器（阶段2）：一章一章排，不与主线程抢
/// TextKit、不多章并发抢 CPU（孤岛口径：整章在后台一次算齐，
/// 主线程只收成品）。磁盘页范围读、buildLayout、落盘入队
/// 全在执行器队列上；每章新建独立 TextKit 栈，与主线程
/// 正在绘制的 layout 无共享对象。等待者取消不取消队列里的
/// 计算（continuation 不感知取消），算完照常交回存缓存。
/// 唯一存储属性是 DispatchQueue（本身线程安全），故
/// @unchecked Sendable。
private final class CurlLayoutExecutor: @unchecked Sendable {
    static let shared = CurlLayoutExecutor()

    private let queue = DispatchQueue(
        label: "com.panghu.reader.layout-executor", qos: .utility)
    /// 当前章优先通道（1.9.171）：不被邻章/预加载串行队列堵住。
    private let priorityQueue = DispatchQueue(
        label: "com.panghu.reader.layout-executor.current", qos: .userInteractive)

    private init() {}

    func layout(
        jobBox: CurlLayoutTransferBox<CurlLayoutJob>,
        priority: Bool = false
    ) async -> CurlLayoutTransferBox<CurlChapterLayout> {
        await withCheckedContinuation { continuation in
            (priority ? priorityQueue : queue).async {
                let job = jobBox.take()
                let result = CurlPaginator.buildLayoutOffMain(job)
                continuation.resume(
                    returning: CurlLayoutTransferBox(result))
                // resume 后不再触碰 result：所有权已交主线程。
            }
        }
    }
}

/// 整章只排版一次：分页只记录每页要绘制的字形范围和顶部 y。
/// 阶段2 分工（孤岛口径）：主线程只查内存缓存 / recolor /
/// 存入成品；磁盘页范围读、buildLayout、落盘编码与 PNG
/// 全移后台。入口三件套：
/// - cachedLayout：主线程 peek，只查内存不计算，供 body 只读；
/// - layoutOffMain：后台排版（在途去重），交付/预热任务用；
/// - layout：同步兜底，仅首开/尺寸未知兜底。
enum CurlPaginator {
    /// 分页 key：同步与后台共用同一口径、同一页边界，磁盘
    /// 快照互通。本次只改执行线程、不改分页算法与 key 口径，
    /// 故不升版，仍为 v28（基线 1.9.168 已是 v28）。
    private static func layoutKey(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int],
        textHash: String?
    ) -> String {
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
        // v10：段评卡片优先级改为原生热评优先、图卡兜底——有热评的段从图卡
        // 换成本地渲染卡，CARD 标记的身份（dp:→god:）与高度都变了，旧分页
        // 的 glyphRange 对不上新富文本，必须失效。
        // v11：本章说 Top-3 段引 fallback 删除，改加载中/真空态/部分失败+重试——
        // 章末卡片内容与高度都变了，旧分页的 glyphRange 对不上新富文本；
        // 预热 Top-3 身份补 complete/failed，key 口径与正式排版对齐，必须失效。
        // v12：章节级「本章讨论」图卡去掉、只留原生 Top-3——末页少一张卡片，
        // 正文总长与末页断行都变了，旧分页的 glyphRange 对不上新富文本，必须失效。
        // v13：纯正文分页（1.9.91）——气泡/热评卡/本章说不再烤进排版文本，
        // 正文与旧版含标记文本的哈希不同、页范围也不同，旧快照必须失效。
        // v14：文本行行数折算 round→ceil(rawRows - 0.01)（1.9.94）——行高
        // 稍超网格的行不再少算，页边界可能移动，旧快照必须失效。
        // v15：标题进正文流、热评/本章说卡片恢复内联（1.9.96）——排版
        // 文本从纯正文变成标题前缀 + CARD 标记文本，浮层标题预留已删，
        // 旧快照必须失效。
        // v16：段评气泡行内化（1.9.98）——排版文本在段末拼 💬 标记，
        // makeAttributed 把它换成气泡附件，字形范围与页边界都变了，
        // 旧快照必须失效。
        // v17：标题移出正文流、恢复浮层标题预留（1.9.129）——排版文本
        // 去掉标题前缀，第一页容量恢复扣预留，旧快照必须失效。
        // v18：阶段 D 排版与颜色解耦——key 去掉 backgroundKey 与
        // palette.signature。两者只决定颜色（字色、气泡填充/描边、
        // 卡片图配色），不影响断行/行高/页边界等几何；theme.rawValue
        // 保留（主题还牵涉背景图/明暗等绘制口径，且与 palette 的
        // 组合关系不在本阶段动）。注意 layout 结果确实含烤进颜色的
        // 位图（气泡附件图、inlineCardImages 卡片图）与字色属性，
        // 所以去 key 的前提是内存命中时 recolor 原地换色（见下）；
        // 磁盘快照只存页范围不存位图，换色不影响磁盘命中。
        // 换背景/换主题色不再整章重排，旧 v17 快照因 key 比对失效。
        // v19：1.9.144 B 全缓存章预排版——产物包格式升级（页范围+
        // paragraphMap+bookUrl、卡位图落盘、300MB 字节 LRU），
        // 旧 v18 快照失效，后台队列按优先级全量补齐。
        // v20：菜单落位——key 追加 commentSizeKey（气泡样式/数字模式/
        // 热度换样式 + 热评模板尺寸字段，与 palette.signature 同级失效键）。
        // 分页逻辑语义不变，只是气泡/卡片几何进指纹；旧 v19 快照失效，
        // 预排队列按优先级补齐。只改色（followTheme/热度换色/模板颜色）
        // 不进此 key，走 recolor。
        // v21：三期分页真页流——页流跨章拼接、作者说/本章说独立分页
        // 展示，分页产物口径随大改版连升；旧 v20 快照失效，预排队列
        // 按优先级后台补齐（当前章>相邻>窗口>其余缓存章）。
        // v22：四期 CSS-1 叠加层——几何类 CSS 指纹进 key（逐段字号/
        // 行距/缩进/气泡尺寸等改断行），颜色类指纹不进 key 走 recolor
        // （几何/颜色二分，方案 §1.4）；旧 v21 快照失效，预排队列
        // 按优先级后台补齐。CSS 为空时指纹为空串，行为与 v21 一致。
        // v23：五期 CSS-2/3——content 替换/::before/::after 进排版、
        // ::match 字重字体、图片气泡、js()/http() 值改变富文本长度
        // 与附件尺寸，排版语义变化，旧 v22 快照失效，预排队列后台
        // 补齐；新属性双指纹（几何+颜色），远程到数版本号进指纹，
        // 到数重排。CSS 为空时指纹为空串，行为与 v22 一致。
        let paragraphSignature = CurlLayoutDiskCache.stableHash(
            paragraphMap.map(String.init).joined(separator: ",")
        )
        let key = "v29|\(textHash ?? CurlLayoutDiskCache.sha256Hex(text))|\(Int((size.width * 100).rounded()))x\(Int((size.height * 100).rounded()))|\(config.fontSize)|\(config.lineHeight)|\(config.paragraphSpacing)|\(config.firstLineIndent)|\(config.letterSpacing)|\(config.title)|\(config.titleFontSize)|\(Int((config.firstPageTitleReserve * 100).rounded()))|\(config.fontName)|\(config.alignment)|\(config.theme.rawValue)|\(config.textInsets.top),\(config.textInsets.left),\(config.textInsets.bottom),\(config.textInsets.right)|\(config.fixedLineCount)|\(Int((config.inlineCardWidth * 100).rounded()))|\(config.top3CardParagraph ?? -999)|\(paragraphSignature)|\(cardSignature)|\(config.commentSizeKey)|\(config.css.geometryFingerprint)"
        return key
    }

    /// 主线程快照：把 UIScreen scale/viewport、气泡取样底色
    /// （GlassTintCache 只在主线程读，其线程安全性未核实）
    /// 冻进 config 副本，后台排版只读快照。顺带补齐
    /// cssParagraphMap 与卡片切片上限（旧 layout 内联逻辑）。
    @MainActor
    private static func snapshottedConfig(
        _ config: CurlPageConfig,
        size: CGSize,
        paragraphMap: [Int]
    ) -> CurlPageConfig {
        var effective = config
        effective.cssParagraphMap = paragraphMap
        effective.snapshotScale = UIScreen.main.scale
        effective.snapshotViewport = UIScreen.main.bounds.size
        // 调用方 config 若带旧快照，先清掉再现算，保证底色新鲜。
        var probe = config
        probe.snapshotArtFill = nil
        effective.snapshotArtFill = probe.artFill
        // 切片上限：单片必须连第一页（容量最小、要扣标题预留）都放得下，
        // 再留两行余量给段距与取整误差；超过就按此高度切片。
        if effective.maxCardAttachmentHeight <= 0 {
            let rowHeight = max(1, config.font.lineHeight + max(0, config.fontSize * (config.lineHeight - 1)))
            effective.maxCardAttachmentHeight = max(120, size.height - config.firstPageTitleReserve - 2 * rowHeight)
        }
        return effective
    }

    /// 内存命中处理：颜色指纹没变直接返回；变了原地 recolor
    /// （几何不动）并按 storeUpdated 决定是否把新绘制字段
    /// 写回缓存。主线程专用。
    @MainActor
    private static func recoloredIfNeeded(
        _ cached: CurlChapterLayout,
        key: String,
        config: CurlPageConfig,
        storeUpdated: Bool
    ) -> CurlChapterLayout {
        // PF-09/阶段 D：背景与 palette 不在 key 里，命中时布局
        // 对象可能还带着旧背景/旧配色——原地换色（字色属性 +
        // 气泡/卡片位图，几何不变）并换绘制字段，复用同一份
        // storage/layoutManager/pages，不重新分页。
        let paletteChanged = cached.palette?.signature != config.palette?.signature
        let backgroundChanged = !Self.sameBackgroundImage(cached.backgroundImage, config.backgroundImage)
            || cached.backgroundDim != config.backgroundDim
            || cached.backgroundKey != config.backgroundKey
        guard paletteChanged || backgroundChanged
            || cached.commentColorKey != config.commentColorKey
            || cached.cssColorKey != config.css.colorFingerprint
        else { return cached }
        Self.recolor(cached, config: config)
        // 无 palette 时气泡底色靠 backgroundKey 取样；取样色
        // 还没算好时 recolor 烤的是主题兜底色，保留旧
        // backgroundKey 让下次命中再换一次，不把兜底色定死。
        let tintPending = config.palette == nil && !config.backgroundKey.isEmpty
            && GlassTintCache.averageColor(forKey: config.backgroundKey) == nil
        let updated = cached.withBackground(
            image: config.backgroundImage, dim: config.backgroundDim,
            palette: config.palette,
            backgroundKey: tintPending ? cached.backgroundKey : config.backgroundKey,
            commentColorKey: config.commentColorKey,
            cssColorKey: config.css.colorFingerprint
        )
        if storeUpdated {
            CurlLayoutCache.shared.set(key, updated)
        }
        return updated
    }

    /// 只查内存缓存（命中含 recolor 口径），不读盘、不分页。
    @MainActor
    private static func memoryHit(
        key: String,
        config: CurlPageConfig
    ) -> CurlChapterLayout? {
        guard let cached = CurlLayoutCache.shared.get(key) else {
            return nil
        }
        return recoloredIfNeeded(
            cached, key: key, config: config, storeUpdated: true)
    }

    /// 主线程 peek（阶段2）：只查内存缓存、不计算，供 SwiftUI
    /// body 只读——body 求值不再触发整章分页。未命中（含后台
    /// 在途未算完）返回 nil，调用方占位并等 layoutOffMain
    /// 交付后刷新。唯一例外：颜色指纹变时按旧 layout 命中
    /// 口径原地 recolor（不重排），保证换主题/背景后 body
    /// 拿到的颜色不 stale。textHash 应传调用方已算好的哈希，
    /// 传 nil 时主线程现算全文 SHA-256（body 路径勿传 nil）。
    @MainActor
    static func cachedLayout(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int] = [],
        textHash: String? = nil
    ) -> CurlChapterLayout? {
        // peek 不下发后台，无需快照；清掉调用方可能带的旧
        // 快照，让 recolor 在主线程读当前屏幕与取样色。
        var effective = config
        effective.snapshotScale = 0
        effective.snapshotViewport = .zero
        effective.snapshotArtFill = nil
        let key = layoutKey(
            text: text, size: size, config: effective,
            paragraphMap: paragraphMap, textHash: textHash)
        return memoryHit(key: key, config: effective)
    }

    /// 后台排版（阶段2，孤岛口径）：主线程只做快照、查内存
    /// 缓存/recolor、登记在途、收成品存缓存；磁盘页范围读、
    /// buildLayout、落盘全在串行执行器上，与同步 layout()
    /// 同 key、同页边界。同 key 并发只算一次、多等待者共享；
    /// 等待者取消不取消计算（非结构化共享任务 + continuation
    /// 不感知取消），结果照常进缓存——签名非 throwing，取消
    /// 也不提前返回，调用方拿到结果后自行判 Task.isCancelled
    /// 丢弃。storeInMemoryCache=false 时不强迫常驻（RC-L1），
    /// 但任一等待者要求存则存。
    ///
    /// CSS 章也走后台（1.9.169 补完）：已核实 GlassTintCache
    /// （NSLock）、ReaderCSSImageLoader（NSLock+NSCache、
    /// @unchecked Sendable）线程安全，CSS 求值是纯值计算；
    /// GlassTintCache 底色与 UIScreen scale/viewport 仍由
    /// 主线程快照传入，后台只碰独立 TextKit 栈与位图渲染。
    @MainActor
    static func layoutOffMain(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int] = [],
        storeInMemoryCache: Bool = true,
        textHash: String? = nil,
        priority: Bool = false
    ) async -> CurlChapterLayout {
        let effectiveConfig = snapshottedConfig(
            config, size: size, paragraphMap: paragraphMap)
        // 正文哈希未传时后台现算，不占主线程（孤岛口径）。
        let resolvedTextHash: String
        if let textHash {
            resolvedTextHash = textHash
        } else {
            resolvedTextHash = await Task.detached(
                priority: .userInitiated
            ) {
                CurlLayoutDiskCache.sha256Hex(text)
            }.value
        }
        let key = layoutKey(
            text: text, size: size, config: effectiveConfig,
            paragraphMap: paragraphMap, textHash: resolvedTextHash)
        if let hit = memoryHit(key: key, config: effectiveConfig) {
            return hit
        }
        // 在途去重：查表、登记、等待者计数都在主线程无 await
        // 间隔，原子；同 key 只算一次，多等待者共享。
        let task: Task<Void, Never>
        if let inFlight = CurlLayoutCache.shared.inFlightLayouts[key] {
            task = inFlight
        } else {
            let jobBox = CurlLayoutTransferBox(CurlLayoutJob(
                key: key, text: text, size: size,
                config: effectiveConfig, paragraphMap: paragraphMap))
            // 非结构化任务持有计算：等待者取消不连带取消它，
            // 算完仍由它把成品放进结果表并按需存入缓存。
            // 只回 Void，layout 不跨任务边界（非 Sendable）。
            task = Task { @MainActor in
                let resultBox = await CurlLayoutExecutor.shared.layout(
                    jobBox: jobBox, priority: priority)
                let result = resultBox.take()
                // 在途期间同步兜底 layout() 可能已算好存入
                // （颜色更新），优先用已存入者，不覆盖。
                if let alreadyStored = CurlLayoutCache.shared.get(key) {
                    CurlLayoutCache.shared.inFlightResults[key] =
                        alreadyStored
                } else {
                    if CurlLayoutCache.shared.inFlightStoreKeys
                        .contains(key) {
                        CurlLayoutCache.shared.set(key, result)
                    }
                    CurlLayoutCache.shared.inFlightResults[key] = result
                }
            }
            CurlLayoutCache.shared.inFlightLayouts[key] = task
        }
        if storeInMemoryCache {
            CurlLayoutCache.shared.inFlightStoreKeys.insert(key)
        }
        CurlLayoutCache.shared.inFlightWaiters[key, default: 0] += 1
        await task.value
        // 主线程取成品；最后一个等待者清在途登记。
        guard let result = CurlLayoutCache.shared.inFlightResults[key]
        else {
            preconditionFailure("在途排版完成但结果表为空：\(key)")
        }
        let remaining = (CurlLayoutCache.shared.inFlightWaiters[key] ?? 1) - 1
        if remaining <= 0 {
            CurlLayoutCache.shared.inFlightLayouts[key] = nil
            CurlLayoutCache.shared.inFlightResults[key] = nil
            CurlLayoutCache.shared.inFlightWaiters[key] = nil
            CurlLayoutCache.shared.inFlightStoreKeys.remove(key)
        } else {
            CurlLayoutCache.shared.inFlightWaiters[key] = remaining
        }
        // 加入已完成任务的等待者要求存、而完成时无人要求存的
        // 情况，在这里补存（幂等）。
        if storeInMemoryCache,
           CurlLayoutCache.shared.get(key) == nil {
            CurlLayoutCache.shared.set(key, result)
        }
        return recoloredIfNeeded(
            result, key: key, config: effectiveConfig,
            storeUpdated: storeInMemoryCache)
    }

    /// 预排专用：排完并核对产物真落盘才算成功。
    /// - cardsPending（卡图未齐）直接 false：无卡版不落盘，
    ///   记完成会让该章永远停在无卡分页；
    /// - layoutOffMain 后等异步落盘队列排空，再查快照，
    ///   缺失（内存命中未落盘/写失败）同步补写一次，
    ///   补写仍失败回 false，队列退避重试，不记完成。
    @MainActor
    static func prelayoutOffMain(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int] = [],
        textHash: String? = nil
    ) async -> Bool {
        guard !config.cardsPending else { return false }
        let effectiveConfig = snapshottedConfig(
            config, size: size, paragraphMap: paragraphMap)
        let resolvedTextHash = textHash
            ?? CurlLayoutDiskCache.sha256Hex(text)
        let key = layoutKey(
            text: text, size: size, config: effectiveConfig,
            paragraphMap: paragraphMap, textHash: resolvedTextHash)
        let layout = await layoutOffMain(
            text: text, size: size, config: config,
            paragraphMap: paragraphMap,
            storeInMemoryCache: false,
            textHash: resolvedTextHash)
        guard !layout.pages.isEmpty else { return false }
        await Task.detached(priority: .utility) {
            CurlLayoutDiskCache.waitForPendingSaves()
        }.value
        if CurlLayoutDiskCache.hasSnapshot(layoutKey: key) {
            return true
        }
        let pages = layout.pages
        return await Task.detached(priority: .utility) {
            CurlLayoutDiskCache.saveAndWait(
                pages: pages, layoutKey: key,
                paragraphMap: paragraphMap)
        }.value
    }

    /// 同步排版兜底：仅首开/尺寸未知时 body 无成品可读、
    /// 或 CSS 非空回退（见 layoutOffMain）时用；正常路径走
    /// cachedLayout（body 只读）+ layoutOffMain（后台算）。
    /// 本路径磁盘读与 buildLayout 仍在主线程。与在途后台
    /// 同 key 时可能重复算一次，后台完成时优先已存入者、
    /// 不覆盖（同 key 同页边界，无错页风险）。
    /// - storeInMemoryCache：为 false 时只读共享内存缓存、不写入。
    ///   滚动统计（refreshPageStats）每次只取页首列表，不需要把这次的布局
    ///   常驻缓存：它与分页器、预热布局的 key 常因卡片到达时机不同而不同，
    ///   写入会把预热好的后 5 章布局挤出 16 条上限（RC-L1）。
    /// - textHash：正文哈希（PF-39），调用方已算好时传进来，
    ///   不再每次全文 SHA-256；传 nil 时这里现算。
    @MainActor
    static func layout(
        text: String,
        size: CGSize,
        config: CurlPageConfig,
        paragraphMap: [Int] = [],
        storeInMemoryCache: Bool = true,
        textHash: String? = nil
    ) -> CurlChapterLayout {
        let effectiveConfig = snapshottedConfig(
            config, size: size, paragraphMap: paragraphMap)
        let key = layoutKey(
            text: text, size: size, config: effectiveConfig,
            paragraphMap: paragraphMap, textHash: textHash)
        if let hit = memoryHit(key: key, config: effectiveConfig) {
            return hit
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
            CurlLayoutDiskCache.save(pages: result.pages, layoutKey: key, paragraphMap: paragraphMap)
        }
        return result
    }

    /// 执行器队列上执行（非主线程）：磁盘页范围读、buildLayout、
    /// 落盘入队全在后台。buildLayout 内新建独立
    /// NSTextStorage/NSLayoutManager/NSTextContainer，与主线程
    /// 绘制中的 layout 无共享 TextKit 对象；成品经交接盒交回
    /// 后后台不再触碰。仅 CurlLayoutExecutor 调用。
    fileprivate static func buildLayoutOffMain(
        _ job: CurlLayoutJob
    ) -> CurlChapterLayout {
        if let persisted = CurlLayoutDiskCache.pages(for: job.key) {
            return buildLayout(
                text: job.text, size: job.size, config: job.config,
                paragraphMap: job.paragraphMap, cachedPages: persisted)
        }
        let result = buildLayout(
            text: job.text, size: job.size, config: job.config,
            paragraphMap: job.paragraphMap)
        // 卡片图还没加载完时不要把无卡片版写入磁盘（同 layout()）。
        if !job.config.cardsPending {
            CurlLayoutDiskCache.save(
                pages: result.pages, layoutKey: job.key,
                paragraphMap: job.paragraphMap)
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

    /// 阶段 D 原地换色：布局几何（storage 文本、附件 bounds、页范围）
    /// 一律不动，只更新烤进颜色的三处——正文字色属性、气泡附件位图、
    /// 卡片附件位图。气泡按 link 里的条数/段号用新配色重渲同尺寸图；
    /// 卡片用 config.inlineCardImages 的新配色图替换（cardSignature
    /// 在 key 里保证同尺寸，bounds 不变）。超高卡片被切片时附件数
    /// 与单图生成数对不上，跳过替换保留旧配色（下次真正重排时更新），
    /// 宁可颜色旧一档也不错位。字色属性编辑会让 TextKit 失效该范围
    /// 的字形布局，绘制时按需重排字形，但分页/页边界不变。
    @MainActor
    private static func recolor(_ layout: CurlChapterLayout, config: CurlPageConfig) {
        let storage = layout.storage
        guard storage.length > 0 else { return }
        // 先收集附件再改属性，避免枚举中途改 storage。
        var bubbles: [(attachment: DpBubbleAttachment, count: Int)] = []
        var cards: [(attachment: NSTextAttachment, paragraph: Int)] = []
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length), options: []) { attrs, _, _ in
            guard let attachment = attrs[.attachment] as? NSTextAttachment,
                  let link = attrs[.link] as? String else { return }
            if let bubble = attachment as? DpBubbleAttachment {
                // link 形如 panghu-dp://<count>/<paragraph>
                let parts = link.dropFirst("panghu-dp://".count).split(separator: "/")
                if link.hasPrefix("panghu-dp://"), let first = parts.first, let count = Int(first) {
                    bubbles.append((bubble, count))
                }
            } else if link == "panghu-top3://" {
                if let paragraph = config.top3CardParagraph {
                    cards.append((attachment, paragraph))
                }
            } else if link.hasPrefix("panghu-card://"),
                      let paragraph = Int(link.dropFirst("panghu-card://".count)) {
                cards.append((attachment, paragraph))
            }
        }
        storage.addAttribute(.foregroundColor, value: config.textColor,
                             range: NSRange(location: 0, length: storage.length))
        // 四期 CSS 颜色类 recolor：按段标记重算字色/底色，几何不动。
        // 段文本取 storage 分段、count 取气泡 link，与 makeAttributed 同口径。
        if !config.css.content.isEmpty {
            var countByParagraph: [Int: Int] = [:]
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length), options: []) { attrs, _, _ in
                if let link = attrs[.link] as? String, link.hasPrefix("panghu-dp://") {
                    let parts = link.dropFirst("panghu-dp://".count).split(separator: "/")
                    if parts.count == 2, let count = Int(parts[0]), let para = Int(parts[1]) {
                        countByParagraph[para] = count
                    }
                }
            }
            let segments = storage.string.components(separatedBy: "\n")
            var styleCache: [Int: ReaderCSSStyle] = [:]
            var ranges: [(NSRange, Int)] = []
            storage.enumerateAttribute(
                NSAttributedString.Key("panghu.cssParagraph"),
                in: NSRange(location: 0, length: storage.length), options: []
            ) { value, range, _ in
                if let number = value as? NSNumber {
                    ranges.append((range, number.intValue))
                }
            }
            for (range, para) in ranges {
                let style: ReaderCSSStyle
                if let cached = styleCache[para] {
                    style = cached
                } else {
                    let context = ReaderCSSContext(
                        text: segments.indices.contains(para) ? segments[para] : "",
                        count: countByParagraph[para] ?? 0,
                        index: para, total: max(1, segments.count),
                        dark: config.cssDark,
                        width: Double(config.effectiveViewport.width),
                        height: Double(config.effectiveViewport.height),
                        pageMode: config.cssPageMode)
                    style = config.css.content.resolve(
                        part: nil, context: context, baseFontSize: config.fontSize)
                    styleCache[para] = style
                }
                if let color = style.color("color") {
                    storage.addAttribute(.foregroundColor, value: color, range: range)
                }
                if let bg = style.color("text-background")
                    ?? style.color("-cay-text-background") ?? style.color("mark") {
                    storage.addAttribute(.backgroundColor, value: bg, range: range)
                } else {
                    storage.removeAttribute(.backgroundColor, range: range)
                }
                if style.isInvisible {
                    storage.addAttribute(.foregroundColor, value: UIColor.clear, range: range)
                }
            }
        }
        for (bubble, count) in bubbles {
            var cssFill: UIColor?
            var cssText: UIColor?
            var cssLabel: String?
            var cssStyleName: String?
            var cssImage: String?
            var cssRadius: CGFloat?
            var cssScale = 1.0
            if !config.css.content.isEmpty {
                let context = ReaderCSSContext(
                    count: count, index: bubble.paragraph, dark: config.cssDark,
                    width: Double(config.effectiveViewport.width),
                    height: Double(config.effectiveViewport.height),
                    pageMode: config.cssPageMode)
                let overall = config.css.content.resolve(
                    part: nil, context: context, baseFontSize: config.fontSize)
                let part = config.css.content.resolve(
                    part: "bubble", context: context, baseFontSize: config.fontSize)
                cssFill = part.color("color")
                    ?? part.color("background-color")
                    ?? part.color("background")
                let radiusValues = ReaderCSSRegionValues(
                    style: part, baseFontSize: 12)
                cssRadius = radiusValues.hasShape
                    ? radiusValues.cornerRadius : nil
                cssText = part.color("-cay-bubble-number-color")
                if let bubbleValue = part["-cay-bubble"] ?? overall["-cay-bubble"] {
                    if bubbleValue.contains("对话气泡") {
                        cssStyleName = "dialogue"
                    } else if bubbleValue.contains("胶囊") {
                        cssStyleName = "capsule"
                    } else if bubbleValue.contains("纯数字") {
                        cssStyleName = "plain"
                    }
                    cssImage = ReaderCSSContent.urlInner(bubbleValue)
                }
                if cssImage == nil {
                    cssImage = ReaderCSSContent.urlInner(
                        part["-cay-bubble-image"] ?? overall["-cay-bubble-image"]
                        ?? part["background-image"] ?? overall["background-image"])
                }
                if let textValue = part["-cay-bubble-text"]
                    ?? overall["-cay-bubble-text"] {
                    let v = textValue.trimmingCharacters(in: .whitespaces)
                    cssLabel = v.lowercased() == "none" ? "" : v
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                        .replacingOccurrences(of: "{{count}}",
                                              with: String(count))
                }
                if let fs = part.length(
                    "font-size", baseFontSize: config.fontSize,
                    viewport: config.effectiveViewport) {
                    cssScale = min(2, max(0.5, fs / 12))
                }
            }
            guard let rendered = CurlPageConfig.dpAttachment(
                count: count, paragraph: bubble.paragraph,
                color: config.accentColor, fill: config.artFill,
                stroke: config.artStroke, maxHeight: config.font.lineHeight,
                bubble: config.bubble, palette: config.palette,
                isDark: config.palette?.isDark ?? config.theme.isDark,
                cssLabel: cssLabel, cssStyle: cssStyleName,
                cssFill: cssFill, cssTextColor: cssText,
                cssFontScale: cssScale, cssBubbleImage: cssImage,
                cssCornerRadius: cssRadius,
                renderScale: config.effectiveScale
            ), let fresh = rendered.attribute(.attachment, at: 0, effectiveRange: nil) as? DpBubbleAttachment,
               // 固定行数模式字号吸附 0.5 磅，重渲高度可能差 <1pt；
               // bounds 不动、图按 bounds 绘制，容差内直接换。
               abs(fresh.bounds.width - bubble.bounds.width) <= 2,
               abs(fresh.bounds.height - bubble.bounds.height) <= 2 else { continue }
            bubble.replaceBaseImage(fresh.baseImage)
        }
        // 同段多附件 = 超高卡片切片，跳过（见上注释）；单附件才换图。
        // 脉冲附件换图经 image 的 didSet 同步新帧集，动画不断。
        let cardCounts = Dictionary(grouping: cards) { $0.paragraph }.mapValues(\.count)
        for (attachment, paragraph) in cards where cardCounts[paragraph] == 1 {
            guard let image = config.inlineCardImages[paragraph] else { continue }
            attachment.image = image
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

    /// 非主线程隔离（阶段2）：只用入参 config（已快照）与本地
    /// 新建的 TextKit 栈，无 UIScreen/GlassTintCache 依赖
    /// （CSS 非空时入口已回退主线程，见 layoutOffMain），
    /// 可在执行器后台队列跑，也可主线程同步兜底跑。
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
                palette: config.palette,
                backgroundKey: config.backgroundKey,
                commentColorKey: config.commentColorKey,
                cssColorKey: config.css.colorFingerprint,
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
            palette: config.palette,
            backgroundKey: config.backgroundKey,
            commentColorKey: config.commentColorKey,
            cssColorKey: config.css.colorFingerprint,
            pages: pages,
            firstPageTitleReserve: config.firstPageTitleReserve
        )
    }

    /// 固定行数分页：每页固定 N 行，首行永远落在同一顶部基线，末行也落在同一底部基线。
    /// 段落间距在固定行数模式下不参与（否则行高不恒定）；热评卡片按行高折算成多行。
    /// 非主线程隔离（阶段2）：与 buildLayout 同口径，只用入参
    /// config 快照与本地新建 TextKit 栈，后台可跑。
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
                palette: adjusted.palette,
                backgroundKey: adjusted.backgroundKey,
                commentColorKey: adjusted.commentColorKey,
                cssColorKey: adjusted.css.colorFingerprint,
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
            let rawRows = rect.height / lineHeight
            // 1.9.94：文本行与卡片一样用 ceil(rawRows - 0.01)——行高只要比网格
            // 多一点点，round 就会少算一行，页里多塞一行、末行自然高度超页高，
            // lineGapExtra 被钳到 0 后末行被 textRect 拦腰裁掉（1.9.93 录屏
            // f_060 页底行只剩上半截字）。减 0.01 只吃掉像素误差：1.004 行
            // 仍算 1 行，真正超高的行算 2 行。代价是页偶尔少装一行，绝不裁字。
            let lineRows: CGFloat = max(1, ceil(rawRows - 0.01))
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
            if rows + lineRows > CGFloat(currentMaxRows), rows > 0,
               lastEndGlyph > pageGlyphStart {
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

        // 1.9.129：末两页均分已删——均分后的倒数第二页半满又不是末页，
        // 会被 lineGapExtra 拉满整页（主人看到的“最后一页分散对齐”
        // 实际是它）。末页本身保留 gap=0 例外（见 lineGapExtra），
        // 末页行数不足时就留在末页下方留白，不再重切。
        return CurlChapterLayout(
            storage: storage,
            layoutManager: layoutManager,
            textContainer: container,
            textInsets: config.textInsets,
            theme: config.theme,
            backgroundImage: config.backgroundImage,
            backgroundDim: config.backgroundDim,
            palette: config.palette,
            backgroundKey: config.backgroundKey,
            commentColorKey: config.commentColorKey,
            cssColorKey: config.css.colorFingerprint,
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
        // 段内偏移 = 页首 body 偏移 - 该段在 body 里的首个偏移；
        // 气泡/CARD 标记占的字符也在内，消费处钳到段长。
        let paragraphStart = paragraphMap.firstIndex(of: paragraph) ?? plainStart
        return CurlPage(
            kind: .text,
            glyphRange: NSRange(location: glyphStart, length: max(0, glyphEnd - glyphStart)),
            pageTop: pageTop,
            start: plainStart,
            paragraph: paragraph,
            charOffset: max(0, plainStart - paragraphStart)
        )
    }
}

/// 仿真翻页：系统 UIPageViewController 的 pageCurl，手指拖动时纸张跟手卷起。
/// 三期 分页真页流：邻章整章排版包（材料复用二期多章驻留 section +
/// 预排版产物）。分页器把上一章页 + 当前章页 + 下一章页拼成一条
/// 连续页流，章末页下一页即下章首页、章首上一页即上章末页，
/// 九种翻页模式中分页类（curl/slide/cover/fold/vertical/ripple/
/// fade/none）全部同路；邻章未就绪或关 seamless 时 neighbors 为空，
/// 回退旧边界挂起换章。页视图仍是独立 CurlTextPageController，
/// 不进 SwiftUI body 类型链，防栈溢出复发。
struct CurlFlowChapter {
    let chapterIndex: Int
    let layout: CurlChapterLayout
    let pages: [CurlPage]
    /// 该章已揭示气泡段号：入流时整批置满，不重播淡入。
    let revealedBubbles: Set<Int>
    /// 占位包：pages 只有一页 placeholder，layout 借当前章的只作底色，
    /// 备齐后被真实包替换。title 供占位页显示章名。
    var isPlaceholder: Bool = false
    var title: String = ""
    /// 材料指纹短码：邻章讨论更新但页数不变时也触发页流重组。
    var revision: String = ""
    /// 备包时同一次拼装的排版快照（问题4 同页表）：晋升时原样
    /// 过户给当前章 layoutExtrasSnapshot，邻章包与晋升后当前章
    /// 共用同一快照/同一页表，晋升不按 live 快照重排。占位包
    /// 与材料对不上的降级包为 nil，晋升走旧合并兜底。
    var snapshot: LayoutExtrasSnapshot? = nil
    /// 备包分页尺寸与样式代次：晋升过户前校验，旋转/换样式后
    /// 旧尺寸包不冒充当前页表（走兜底重排 + 锚点对齐）。
    var layoutSize: CGSize = .zero
    var styleRevision: Int = -1
}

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
    /// 落点回调第三参：true=用户手势/点按翻页，false=程序定位/
    /// rebuild/重排结算。外层章末意图只认用户手势清零。
    let onPageChanged: (Int, Int, Bool) -> Void
    let onBoundary: (Bool) -> Void
    /// 跨章翻页触发时（问题 2-1/2-3）：外层把显示标题钉在旧章并淡出，
    /// 等落点确认后（onPageChanged）再切到新章标题。
    /// 1.9.129：随浮层标题状态机一起恢复（1.9.96 标题进流时删掉）。
    let onBoundaryTurnStarted: () -> Void
    /// 菜单落位：点击区域自定义（左/中/右动作 prev/next/menu/none，
    /// 设置→操作）。默认左上一页/中菜单/右下一页，与改版前一致。
    /// 气泡/卡片命中在子页 tap 里先行处理，不进这里。
    var tapLeftAction: String = "prev"
    var tapCenterAction: String = "menu"
    var tapRightAction: String = "next"
    let onCenterTap: () -> Void
    let onDpTap: (Int, Int) -> Void
    let onCardTap: (Int) -> Void
    /// 章末 Top-3 卡片整卡一个动作：点任意处进全章扁平列表。
    let onTop3Tap: () -> Void
    let onSizeChange: (CGSize) -> Void
    /// 段评/卡片/讨论数据指纹（段数、卡片数、讨论数、卡片图数）：只改讨论内容时
    /// 正文 layout 不变、页数也不变，但章末 Top-3 卡片的内容变了，同样要重建。
    let contentRevision: String
    /// 1.9.98：已揭示的行内气泡段号（外层 revealedCommentParagraphs）。
    /// Coordinator 据此做逐段淡入；布局换了整批直接置满，不重播。
    let revealedBubbles: Set<Int>
    /// 三期 真页流：当前章号（-1 = 未启用页流，旧行为）。
    var chapterIndex: Int = -1
    /// 邻章页包（上一章/下一章，就绪才传；空 = 旧边界换章）。
    var flowNeighbors: [CurlFlowChapter] = []
    /// 邻章材料指纹：邻章到达/变化时触发页流重组（静默重心，不动画）。
    var flowRevision: String = ""
    /// 落点在邻章页时回调（章号, 章内页码, 页首偏移, 页首段号, 该章总页数）：
    /// 外层晋升该章为当前章（进度/书签/TTS 口径与二期滚动晋升一致）。
    var onFlowPageChanged: ((Int, Int, Int, Int, Int, Bool) -> Void)? = nil
    /// 邻章页内气泡/卡片/Top-3 点按（带章号，外层先晋升再开面板）。
    var onFlowDpTap: ((Int, Int, Int) -> Void)? = nil
    var onFlowCardTap: ((Int, Int) -> Void)? = nil
    var onFlowTop3Tap: ((Int) -> Void)? = nil
    /// 落到邻章占位页：外层立刻补备该章 bundle（不走 loadChapter）。
    var onFlowPlaceholder: ((Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        // 翻页方式（1.9.97）：curl 用系统 pageCurl；其余分页模式都走
        // .scroll 底子——slide 本来就是滑动，fade/none 的动画在
        // Coordinator.animateTurn 里按模式自己做，不靠系统过渡。
        let transition: UIPageViewController.TransitionStyle = turnMode == "curl" ? .pageCurl : .scroll
        let controller = UIPageViewController(
            transitionStyle: transition,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue]
        )
        controller.isDoubleSided = false
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = UIColor(layout.palette?.base ?? layout.theme.background)
        context.coordinator.controller = controller
        if ["fade", "none", "cover", "fold", "vertical", "ripple"].contains(turnMode) {
            // 自定义过渡（1.9.97 fade/none，1.9.101 cover/fold/vertical/ripple）：
            // 系统手势会按滑动过渡拖页，与快照编排的过渡冲突。禁掉后用离散
            // 滑动手势按模式翻页（点按分区走子页自己的 tap 手势，不受影响）；
            // curl/slide 保持原生手势。vertical 用上下滑，其余用左右滑。
            for recognizer in controller.gestureRecognizers ?? [] {
                recognizer.isEnabled = false
            }
            if turnMode == "vertical" {
                let swipeUp = UISwipeGestureRecognizer(
                    target: context.coordinator, action: #selector(Coordinator.handleSwipeUp)
                )
                swipeUp.direction = .up
                let swipeDown = UISwipeGestureRecognizer(
                    target: context.coordinator, action: #selector(Coordinator.handleSwipeDown)
                )
                swipeDown.direction = .down
                controller.view.addGestureRecognizer(swipeUp)
                controller.view.addGestureRecognizer(swipeDown)
            } else {
                let swipeLeft = UISwipeGestureRecognizer(
                    target: context.coordinator, action: #selector(Coordinator.handleSwipeLeft)
                )
                swipeLeft.direction = .left
                let swipeRight = UISwipeGestureRecognizer(
                    target: context.coordinator, action: #selector(Coordinator.handleSwipeRight)
                )
                swipeRight.direction = .right
                controller.view.addGestureRecognizer(swipeLeft)
                controller.view.addGestureRecognizer(swipeRight)
            }
        }
        context.coordinator.rebuild(pages: pages, current: currentIndex, chapterKey: chapterKey)
        let coordinator = context.coordinator
        let callback = onSizeChange

        // 边界手势统一由外层正文页/正文页处理，分页器内部不再额外挂 swipe，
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
        // turning 卡死自愈：翻页开始超过 3 秒未结束，强制复位并重新同步画面。
        context.coordinator.recoverStuckTurn()
        // boundaryRequest 在异步清零前 update 可能连跑多次：只派发
        // 一次，防章首一次滑动双触发跨章加载。
        if boundaryRequest != 0, !context.coordinator.boundaryDispatchPending {
            context.coordinator.boundaryDispatchPending = true
            let forward = boundaryRequest > 0
            DispatchQueue.main.async {
                context.coordinator.boundaryDispatchPending = false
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
        if context.coordinator.chapterKey != chapterKey
            || context.coordinator.currentChapterPageCount != pages.count
            || context.coordinator.flowRevision != flowRevision {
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
        // sync 入参是当前章章内页码，Coordinator 内换算复合下标。
        // 1.9.98：行内气泡揭示——外层 revealedCommentParagraphs 变了就
        // 在这里跟进淡入；重建分支已在 rebuild 末尾跟进过一次，这里
        // 只处理无重建的常规路径（评论到达）。
        // 注意：不要把下面 sync(animated: false) 改成 true——sync 同时服务
        // 定位／重排恢复，那些场景一旦带动画每次重排都会无故卷一页。
        context.coordinator.applyRevealedBubbles(revealedBubbles, animated: true)
        context.coordinator.sync(to: context.coordinator.compositeIndex(local: target), animated: false)
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: CurlPagerView
        weak var controller: UIPageViewController?
        /// 页流条目：复合坐标（章号 + 章内页码），current/queuedTarget
        /// 都是复合下标；currentIndex Binding 仍是当前章章内页码。
        private struct FlowEntry {
            let chapter: Int
            let layout: CurlChapterLayout
            let page: CurlPage
            let localIndex: Int
            var isPlaceholder: Bool = false
            var title: String = ""
        }
        private var flowList: [FlowEntry] = []
        private var pageList: [CurlPage] { flowList.map(\.page) }
        /// 当前章在页流中的起始复合下标（上一章页数）。
        private var flowOffset = 0
        var currentChapterPageCount = 0
        var flowRevision = ""
        /// 1.9.168 页控制器按章+章内页+layout 身份复用：rebuild 不再全清，
        /// 评论到达/邻章到达/晋升换章时已建好的页直接复用，只换回调角色。
        private var pageControllers: [String: UIViewController] = [:]
        private var current = 0
        var turning = false
        var turnStartedAt: Date?

        /// 翻页状态唯一入口：只改 flag 与计时。1.9.98 前这里还通知外层
        /// 在翻页动画期间藏覆盖层气泡——气泡已进流、不再需要藏，回调已删。
        private func setTurning(_ value: Bool) {
            guard turning != value else { return }
            turning = value
            turnStartedAt = value ? Date() : nil
        }

        private var boundaryTurning = false
        /// boundaryRequest 已派发未清零标记（update 连跑防双触发）。
        var boundaryDispatchPending = false
        private var pendingBoundary: Int?
        private var queuedTarget: Int?
        /// 涟漪过渡的圆心（1.9.101）：点按翻页用点按位置，滑动/跨章用页中心。
        /// ripple 分支消费后清掉；其余模式不用。
        private var turnOrigin: CGPoint?
        /// 翻页进行中到达的重建请求：先暂存，等翻页结束再执行。
        /// 翻页中途重建会打断进行中的卷页动画、丢掉完成回调，turning
        /// 永远不复位，之后点按只进排队、画面定住，页码却照常走。
        private var pendingRebuild: (pages: [CurlPage], current: Int, chapterKey: String)?

        /// 翻页结束后的统一收尾：复位 turning，执行暂存的重建。
        private func finishTurn() {
            setTurning(false)
            drainPendingRebuild()
        }

        /// 暂存重建排空（1.9.94）：把 rebuild 暂存的重建执行掉。
        /// 只清标志不清暂存就是遗弃——分页器永远停在旧章页面，标题/页码/
        /// 气泡却已按新章更新（1.9.93 录屏 f_040/f_100/f_131 的错位与冻住
        /// 就是这么来的）。仍在翻页中时 rebuild 会重新暂存，不丢。
        private func drainPendingRebuild() {
            guard let pending = pendingRebuild else { return }
            pendingRebuild = nil
            rebuild(pages: pending.pages, current: pending.current, chapterKey: pending.chapterKey)
        }

        /// turning 卡死自愈：翻页开始超过 3 秒仍未结束，强制复位并
        /// 按外层绑定的页码重新同步画面，避免画面定住、页码照走。
        /// 阈值取 3 秒而不是 1 秒：慢慢卷页、半道停住也可能超过 1 秒，
        /// 不能把正常的手势拖拽当成卡死拽回去；真卡死是永久的，3 秒
        /// 照样能愈合。
        /// 1.9.94：走 finishTurn 而不只 setTurning(false)——自愈时一并
        /// 执行暂存的重建，否则重建被遗弃、画面钉在旧章不动。
        func recoverStuckTurn() {
            guard turning,
                  let started = turnStartedAt,
                  Date().timeIntervalSince(started) > 3 else { return }
            finishTurn()
            let local = parent.currentIndex < 0
                ? max(0, currentChapterPageCount - 1)
                : min(max(0, parent.currentIndex), max(0, currentChapterPageCount - 1))
            sync(to: flowOffset + local, animated: false)
        }
        var chapterKey = ""
        var isWaitingForBoundary: Bool { pendingBoundary != nil }
        var lastSize: CGSize = .zero
        var lastCancelRequest = 0
        /// 当前已渲染布局的标识与页首序列：同一章内 layout 对象换了（段评/卡片回填改了
        /// 正文）或页首序列变了，即使页数不变也要重建，否则已访问过的页继续画旧布局。
        var layoutIdentity: ObjectIdentifier?
        var layoutPageStarts: [Int] = []
        var contentRevision = ""
        /// 1.9.98：行内气泡揭示的已跟进状态——上次应用到的段号集合与布局标识。
        /// 布局换了整批直接置满；同布局只跟进新增段，逐只淡入。
        var lastRevealedBubbles: Set<Int> = []
        var lastBubbleLayout: ObjectIdentifier?

        var pageCount: Int { flowList.count }

        /// 复合下标 → 章内页码（当前章口径）；落点在邻章时返回邻章章内页码。
        private func localIndex(ofComposite composite: Int) -> Int {
            flowList.indices.contains(composite) ? flowList[composite].localIndex : 0
        }

        /// 落点结算统一入口：当前章页走 onPageChanged，邻章页走
        /// onFlowPageChanged（外层晋升），Binding 写章内页码。
        private func reportLanding(composite: Int, isUserGesture: Bool = false) {
            guard flowList.indices.contains(composite) else { return }
            let entry = flowList[composite]
            if entry.isPlaceholder {
                // 占位页原地等待：不晋升、不改页码绑定，外层补备 bundle，
                // 备齐后 rebuild 把占位替换成真实页并在此落点结算。
                parent.onFlowPlaceholder?(entry.chapter)
                return
            }
            parent.currentIndex = entry.localIndex
            if parent.chapterIndex >= 0, entry.chapter != parent.chapterIndex,
               let onFlow = parent.onFlowPageChanged {
                onFlow(entry.chapter, entry.localIndex, entry.page.charOffset, entry.page.paragraph,
                       flowList.filter { $0.chapter == entry.chapter }.count,
                       isUserGesture)
            } else {
                parent.onPageChanged(entry.localIndex, entry.page.start, isUserGesture)
            }
            preheatAdjacentPages(around: composite)
        }

        /// 下一页/上一页预热（孤岛口径，问题4）：落点结算后
        /// 空闲时预建相邻页控制器并预载视图，翻页时直接
        /// 复用（pageControllers ±3 窗口内），不现建页；
        /// 邻章首页/末页同在页流里一并预热，翻章不现加载。
        /// 只预建不改落点/页码，页流已换则放弃。
        private func preheatAdjacentPages(around composite: Int) {
            let flowCount = flowList.count
            let key = chapterKey
            let identity = layoutIdentity
            DispatchQueue.main.async { [weak self] in
                guard let self, self.current == composite,
                      self.flowList.count == flowCount,
                      self.chapterKey == key,
                      self.layoutIdentity == identity,
                      !self.turning else { return }
                for target in [composite + 1, composite - 1]
                where self.flowList.indices.contains(target)
                    && !self.flowList[target].isPlaceholder {
                    let vc = self.pageController(for: target)
                    vc.loadViewIfNeeded()
                    if let bounds = self.controller?.view.bounds,
                       bounds.width > 1, bounds.height > 1 {
                        vc.view.frame = bounds
                        vc.view.layoutIfNeeded()
                    }
                }
            }
        }

        init(_ parent: CurlPagerView) {
            self.parent = parent
        }

        func rebuild(pages: [CurlPage], current: Int, chapterKey: String) {
            // 翻页进行中不重建：setViewControllers 会打断进行中的动画，
            // 完成回调丢了 turning 就卡死。先暂存，等翻页结束再执行。
            if turning || boundaryTurning {
                pendingRebuild = (pages: pages, current: current, chapterKey: chapterKey)
                return
            }
            let incomingKey = chapterKey
            // 用户正停在邻章占位页时记住章号与方向：真实包到达后
            // rebuild 落到该章首/末页原地替换，不把人拽回旧章。
            // 1.9.171：占位判定查复合下标 self.current，不是章内页码参数。
            let landedPlaceholder: (chapter: Int, forward: Bool)? =
                flowList.indices.contains(self.current) && flowList[self.current].isPlaceholder
                ? (flowList[self.current].chapter,
                   flowList[self.current].chapter > parent.chapterIndex)
                : nil
            let pending = pendingBoundary
            pendingBoundary = nil
            queuedTarget = nil
            boundaryTurning = false
            self.chapterKey = incomingKey
            self.layoutIdentity = ObjectIdentifier(parent.layout)
            self.layoutPageStarts = pages.map(\.start)
            self.contentRevision = parent.contentRevision
            self.flowRevision = parent.flowRevision
            self.currentChapterPageCount = pages.count
            // 三期 真页流组装：上一章页 + 当前章页 + 下一章页。
            // 邻章只认 chapterIndex±1 且页非空，材料过期/串章的包不入流；
            // 无邻章时 flowList = 当前章，与旧行为逐字一致。
            var entries: [FlowEntry] = []
            var offset = 0
            if parent.chapterIndex >= 0 {
                for neighbor in parent.flowNeighbors
                where neighbor.chapterIndex == parent.chapterIndex - 1 && !neighbor.pages.isEmpty {
                    entries += neighbor.pages.enumerated().map {
                        FlowEntry(chapter: neighbor.chapterIndex, layout: neighbor.layout,
                                  page: $0.element, localIndex: $0.offset,
                                  isPlaceholder: neighbor.isPlaceholder,
                                  title: neighbor.title)
                    }
                    offset = entries.count
                    for paragraph in neighbor.revealedBubbles {
                        neighbor.layout.setBubbleReveal(paragraph, progress: 1)
                    }
                }
            }
            entries += pages.enumerated().map {
                FlowEntry(chapter: parent.chapterIndex, layout: parent.layout,
                          page: $0.element, localIndex: $0.offset)
            }
            if parent.chapterIndex >= 0 {
                for neighbor in parent.flowNeighbors
                where neighbor.chapterIndex == parent.chapterIndex + 1 && !neighbor.pages.isEmpty {
                    entries += neighbor.pages.enumerated().map {
                        FlowEntry(chapter: neighbor.chapterIndex, layout: neighbor.layout,
                                  page: $0.element, localIndex: $0.offset,
                                  isPlaceholder: neighbor.isPlaceholder,
                                  title: neighbor.title)
                    }
                    for paragraph in neighbor.revealedBubbles {
                        neighbor.layout.setBubbleReveal(paragraph, progress: 1)
                    }
                }
            }
            flowList = entries
            flowOffset = offset
            // 页控制器不全清：pageController(for:) 按落点 ±3 淘汰窗口外。
            guard let controller, !pages.isEmpty else { return }

            if let landedPlaceholder,
               let target = entries.indices.first(where: {
                   entries[$0].chapter == landedPlaceholder.chapter
                       && !entries[$0].isPlaceholder
               }) {
                let landed = landedPlaceholder.forward
                    ? target
                    : entries.indices.last(where: {
                        entries[$0].chapter == landedPlaceholder.chapter
                            && !entries[$0].isPlaceholder
                      }) ?? target
                self.current = landed
                controller.setViewControllers(
                    [pageController(for: landed)], direction: .forward, animated: false)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.reportLanding(composite: landed)
                }
                applyRevealedBubbles(parent.revealedBubbles, animated: false)
                return
            }

            if let pending {
                // 跨章时不在旧页上做假动画：等下一章真实页面准备好，
                // 再用同一个系统分页控制器从旧页翻到真实的新页/上一章最后一页。
                let target = pending > 0 ? flowOffset : flowOffset + pages.count - 1
                setTurning(true)
                let targetVC = pageController(for: target)
                animateTurn(to: targetVC, direction: pending > 0 ? .forward : .reverse) { [weak self] finished in
                    guard let self else { return }
                    // 动画被打断就不要写状态：页码不能超前于画面，
                    // 否则出现“画面定在这一页、左下角页码却走了”。
                    guard finished,
                          self.controller?.viewControllers?.first === targetVC else {
                        self.queuedTarget = nil
                        self.finishTurn()
                        return
                    }
                    self.current = target
                    self.reportLanding(composite: target)
                    self.finishTurn()
                }
                // 1.9.98：新布局的气泡按已揭示状态直接置满（跨章翻页不重播淡入）。
                applyRevealedBubbles(parent.revealedBubbles, animated: false)
                return
            }

            // current < 0 表示“落到本章最后一页”（上一章回来时定位到末正文页）
            let local = current < 0 ? pages.count - 1 : min(max(0, current), pages.count - 1)
            let index = flowOffset + local
            self.current = index
            let vc = pageController(for: index)
            // 静默重心：眼前这页正是目标页（邻章到达/晋升换章）时
            // 不 setViewControllers，用户看的页面一个字不动。
            if controller.viewControllers?.first !== vc {
                controller.setViewControllers([vc], direction: .forward, animated: false)
            }
            if current < 0 {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.reportLanding(composite: index)
                }
            } else if local != current {
                // 1.9.94：页数收缩把显示页钳到了更早的页（10→9 页时第 10 页
                // 被钳到第 9 页），不走 onPageChanged 的话 SwiftUI 侧页码、
                // 标题、页首锚点都还钉在旧页上。异步补一次，与 current < 0
                // 分支同款写法。
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.reportLanding(composite: index)
                }
            }
            // 1.9.98：新布局的气泡按已揭示状态直接置满（外观/尺寸重排不重播淡入）。
            applyRevealedBubbles(parent.revealedBubbles, animated: false)
        }

        /// 1.9.98 行内气泡揭示：外层把已揭示段号集合传进来，这里只跟进
        /// 增量；布局换了（新开章/外观重排）整批直接置满，不重播淡入。
        /// 淡入只改附件透明度、不改 bounds，layoutManager 不重新排版。
        func applyRevealedBubbles(_ revealed: Set<Int>, animated: Bool) {
            let layout = parent.layout
            let layoutID = ObjectIdentifier(layout)
            if lastBubbleLayout != layoutID {
                lastBubbleLayout = layoutID
                lastRevealedBubbles = []
                for paragraph in revealed {
                    layout.setBubbleReveal(paragraph, progress: 1)
                }
                lastRevealedBubbles = revealed
                refreshVisiblePages()
                return
            }
            let newly = revealed.subtracting(lastRevealedBubbles)
            guard !newly.isEmpty else { return }
            lastRevealedBubbles = revealed
            if !animated {
                for paragraph in newly {
                    layout.setBubbleReveal(paragraph, progress: 1)
                }
                refreshVisiblePages()
                return
            }
            for paragraph in newly {
                animateBubbleReveal(paragraph, layout: layout, layoutID: layoutID)
            }
        }

        /// 单只气泡 0.25 秒淡入（5 步 × 50ms，与旧覆盖层 easeOut(0.25) 同口径；
        /// 外层已按约 0.15 秒间隔逐段揭示，这里只负责单只的淡入）。
        /// 每步改附件透明度并重绘可见页；布局换了或该段被取消揭示时停掉。
        private func animateBubbleReveal(_ paragraph: Int, layout: CurlChapterLayout, layoutID: ObjectIdentifier) {
            for step in 1...5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * 0.05) { [weak self] in
                    guard let self,
                          ObjectIdentifier(self.parent.layout) == layoutID,
                          self.lastRevealedBubbles.contains(paragraph) else { return }
                    layout.setBubbleReveal(paragraph, progress: CGFloat(step) / 5)
                    self.refreshVisiblePages()
                }
            }
        }

        /// 可见页重绘：附件透明度改了只影响绘制，调 setNeedsDisplay 即可，
        /// 不重建分页器、不重排。
        private func refreshVisiblePages() {
            guard let controller else { return }
            for vc in controller.viewControllers ?? [] {
                vc.view.setNeedsDisplay()
            }
        }

        /// 外层确认跨章加载失败（章节未切换）：取消挂起的边界翻页，
        /// 让分页器立即恢复响应，不要等超时。
        /// 1.9.94：取消时一并排空暂存的重建——等待期间到达的重建不能只
        /// 清标志就丢掉，否则分页器钉在旧章、标题/气泡却已是新章。
        func cancelBoundary() {
            pendingBoundary = nil
            boundaryTurning = false
            drainPendingRebuild()
        }

        /// 跨章节翻页：先让外层加载相邻章节，等真实页面准备好后由 `rebuild` 用系统分页动画翻过去。
        /// 旧实现先翻当前页快照、再加载章节，会在快照和真实页之间闪一下。
        func performBoundaryTurn(forward: Bool) {
            guard forward ? parent.canGoNext : parent.canGoPrevious else { return }
            // 页流里已有邻章页（含占位页）时跨章由页流翻页/晋升
            // 处理，边界加载再跑一遍会双触发抢落点，直接忽略。
            if parent.chapterIndex >= 0 {
                let targetChapter = parent.chapterIndex + (forward ? 1 : -1)
                if parent.flowNeighbors.contains(where: {
                    $0.chapterIndex == targetChapter
                }) { return }
            }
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
                // 1.9.94：超时只清标志会遗弃等待期间暂存的重建——分页器
                // 永远画旧章，标题/页码/气泡却已是新章（1.9.93 录屏 f_100/
                // f_131）。清标志后立即排空暂存重建。
                self.drainPendingRebuild()
            }
        }

        func compositeIndex(local: Int) -> Int { flowOffset + local }

        func sync(to index: Int, animated: Bool) {
            // 停在占位页等待时不被常规 sync 拽回旧章末页；真实包
            // 到达由 rebuild 原地替换并结算。
            if flowList.indices.contains(current), flowList[current].isPlaceholder,
               index != current {
                return
            }
            // 注意：这里不要清 queuedTarget——翻页动画还没结束时用户的点按
            // 已经排队在这里，updateUIViewController 的每次状态更新都会调 sync，
            // 一清就把排队中的翻页丢了。只在真正消费时清（startGo 完成回调 /
            // didFinishAnimating），或在 go(to:) 被新的点按意图取代时清。
            guard !turning, !pageList.isEmpty, index != current else { return }
            guard let controller else { setTurning(false); return }
            let target = min(max(0, index), pageList.count - 1)
            let direction: UIPageViewController.NavigationDirection = target > current ? .forward : .reverse
            setTurning(true)
            let targetVC = pageController(for: target)
            controller.setViewControllers([targetVC], direction: direction, animated: animated) { [weak self] finished in
                guard let self else { return }
                guard finished,
                      self.controller?.viewControllers?.first === targetVC else {
                    self.queuedTarget = nil
                    self.finishTurn()
                    return
                }
                let changed = self.current != target
                self.current = target
                if changed {
                    self.reportLanding(composite: target)
                }
                self.finishTurn()
            }
        }

        private func controllerKey(for entry: FlowEntry) -> String {
            entry.isPlaceholder
                ? "ph#\(entry.chapter)"
                : "\(entry.chapter)#\(entry.localIndex)#\(ObjectIdentifier(entry.layout))"
        }

        /// 只保留当前复合下标 ±3 的页控制器，窗口外淘汰（内存上限）。
        private func prunePageControllers(around composite: Int) {
            let keep = Set(flowList.indices
                .filter { abs($0 - composite) <= 3 }
                .map { controllerKey(for: flowList[$0]) })
            pageControllers = pageControllers.filter { keep.contains($0.key) }
        }

        private func makeTapHandler() -> (CGPoint) -> Void {
            { [weak self] point in
                guard let self else { return }
                self.turnOrigin = point
                let width = self.controller?.view.bounds.width ?? 1
                let logical = self.queuedTarget ?? self.current
                let action = point.x < width * 0.3 ? self.parent.tapLeftAction
                    : (point.x > width * 0.7 ? self.parent.tapRightAction
                       : self.parent.tapCenterAction)
                switch action {
                case "prev":
                    if logical > 0 { self.go(to: logical - 1) }
                    else { self.performBoundaryTurn(forward: false) }
                case "next":
                    if logical + 1 < self.pageList.count { self.go(to: logical + 1) }
                    else { self.performBoundaryTurn(forward: true) }
                case "menu":
                    self.parent.onCenterTap()
                default:
                    break
                }
            }
        }

        private func pageController(for index: Int) -> UIViewController {
            let entry = flowList[index]
            let key = controllerKey(for: entry)
            if entry.isPlaceholder {
                if let existing = pageControllers[key] as? CurlPlaceholderPageController {
                    existing.onTap = makeTapHandler()
                    return existing
                }
                let vc = CurlPlaceholderPageController(
                    title: entry.title, layout: entry.layout)
                vc.onTap = makeTapHandler()
                pageControllers[key] = vc
                prunePageControllers(around: index)
                return vc
            }
            if let existing = pageControllers[key] as? CurlTextPageController {
                // 复用时刷新回调角色：同一章在当前/邻章之间切换，
                // 气泡/卡片点按必须走当前角色的入口。
                existing.flowChapter = entry.chapter
                existing.flowLocalIndex = entry.localIndex
                wireCallbacks(existing, chapter: entry.chapter)
                existing.onTap = makeTapHandler()
                return existing
            }
            let vc = CurlTextPageController(layout: entry.layout, page: entry.page)
            vc.flowChapter = entry.chapter
            vc.flowLocalIndex = entry.localIndex
            wireCallbacks(vc, chapter: entry.chapter)
            vc.onTap = makeTapHandler()
            pageControllers[key] = vc
            prunePageControllers(around: index)
            return vc
        }

        private func wireCallbacks(_ vc: CurlTextPageController, chapter: Int) {
            if parent.chapterIndex >= 0, chapter != parent.chapterIndex {
                vc.onDpTap = { [weak self] count, paragraph in
                    if let onFlow = self?.parent.onFlowDpTap {
                        onFlow(chapter, count, paragraph)
                    } else {
                        self?.parent.onDpTap(count, paragraph)
                    }
                }
                vc.onCardTap = { [weak self] paragraph in
                    if let onFlow = self?.parent.onFlowCardTap {
                        onFlow(chapter, paragraph)
                    } else {
                        self?.parent.onCardTap(paragraph)
                    }
                }
                vc.onTop3Tap = { [weak self] in
                    if let onFlow = self?.parent.onFlowTop3Tap {
                        onFlow(chapter)
                    } else {
                        self?.parent.onTop3Tap()
                    }
                }
            } else {
                vc.onDpTap = parent.onDpTap
                vc.onCardTap = parent.onCardTap
                vc.onTop3Tap = parent.onTop3Tap
            }
        }

        private func index(of viewController: UIViewController) -> Int? {
            if let foundKey = pageControllers.first(where: { $0.value === viewController })?.key,
               let found = flowList.indices.first(where: {
                   controllerKey(for: flowList[$0]) == foundKey
               }) {
                return found
            }
            // 页控制器不在缓存里时按页面身份（章号+章内下标）定位
            // （1.9.180）：旧按页首偏移 firstIndex 兜底会把本章说
            // 切片页塌回第一片，往回翻整段跳过中间页，已删。
            if let textVC = viewController as? CurlTextPageController,
               textVC.flowLocalIndex >= 0 {
                return flowList.firstIndex(where: {
                    $0.chapter == textVC.flowChapter
                        && $0.localIndex == textVC.flowLocalIndex
                        && !$0.isPlaceholder
                })
            }
            return nil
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

        /// 按当前翻页方式执行一次页面切换（1.9.97）：curl/slide 用系统
        /// 动画；fade 先瞬切、再把旧页快照淡出（0.25 秒）；none 瞬切。
        /// 1.9.101：cover/fold/vertical/ripple 走快照编排（customTurn）——
        /// 旧页快照盖住当前画面、瞬切到新页，再在快照层上做过渡动画，
        /// 动画结束撤掉快照，底下就是一模一样的新页，不闪。
        /// completion 与 setViewControllers 同口径（是否完成）。
        private func animateTurn(
            to targetVC: UIViewController,
            direction: UIPageViewController.NavigationDirection,
            completion: @escaping (Bool) -> Void
        ) {
            guard let controller else { completion(false); return }
            switch parent.turnMode {
            case "fade":
                let snapshot = controller.view.snapshotView(afterScreenUpdates: false)
                controller.setViewControllers([targetVC], direction: direction, animated: false)
                guard let snapshot else { completion(true); return }
                snapshot.frame = controller.view.bounds
                snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                controller.view.addSubview(snapshot)
                UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut], animations: {
                    snapshot.alpha = 0
                }, completion: { _ in
                    snapshot.removeFromSuperview()
                    completion(true)
                })
            case "cover", "fold", "vertical", "ripple":
                customTurn(to: targetVC, direction: direction, completion: completion)
            default:
                controller.setViewControllers(
                    [targetVC], direction: direction,
                    animated: parent.turnMode != "none", completion: completion
                )
            }
        }

        /// 自定义过渡的快照编排（1.9.101）：先把旧页快照盖在画面上、瞬切
        /// 到新页（底下已是新页，快照盖着看不见），再按模式在快照层上做
        /// 动画，结束撤掉快照。旧页快照拿不到时直接完成——新页已就位。
        /// cover：新页从右侧（前进）/左侧（后退）盖进来，旧页静止；
        /// vertical：新页从下方（前进）/上方（后退）盖进来；
        /// fold：旧页绕近侧边沿 3D 折过去并淡出，新页随折叠露出；
        /// ripple：新页从点按处（滑动/跨章用页中心）圆形涟漪展开。
        private func customTurn(
            to targetVC: UIViewController,
            direction: UIPageViewController.NavigationDirection,
            completion: @escaping (Bool) -> Void
        ) {
            guard let controller else { completion(false); return }
            let bounds = controller.view.bounds
            let mode = parent.turnMode
            let forward = direction == .forward
            // 尺寸异常时不做动画，直接瞬切，避免快照错位。
            guard bounds.width > 1, bounds.height > 1 else {
                controller.setViewControllers([targetVC], direction: direction, animated: false) { _ in completion(true) }
                return
            }
            guard let oldSnapshot = controller.view.snapshotView(afterScreenUpdates: false) else {
                controller.setViewControllers([targetVC], direction: direction, animated: false) { _ in completion(true) }
                return
            }
            controller.setViewControllers([targetVC], direction: direction, animated: false)
            oldSnapshot.frame = bounds
            oldSnapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            controller.view.addSubview(oldSnapshot)

            switch mode {
            case "cover", "vertical":
                // 新页快照从屏外滑到 0 盖进来，旧页静止在底下被盖住。
                guard let newSnapshot = controller.view.snapshotView(afterScreenUpdates: true) else {
                    oldSnapshot.removeFromSuperview()
                    completion(true)
                    return
                }
                newSnapshot.frame = bounds
                newSnapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                if mode == "cover" {
                    newSnapshot.frame.origin.x = forward ? bounds.width : -bounds.width
                } else {
                    newSnapshot.frame.origin.y = forward ? bounds.height : -bounds.height
                }
                controller.view.addSubview(newSnapshot)
                UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut], animations: {
                    newSnapshot.frame.origin = .zero
                }, completion: { _ in
                    newSnapshot.removeFromSuperview()
                    oldSnapshot.removeFromSuperview()
                    completion(true)
                })
            case "fold":
                // 旧页绕近侧边沿折过去：绕左沿（前进）/右沿（后退）做 3D
                // 旋转 + 淡出，底下新页随折叠露出。模型值先置到终态，
                // 动画被打断时图层也停在终态，不会弹回旧页。
                let layer = oldSnapshot.layer
                layer.anchorPoint = CGPoint(x: forward ? 0 : 1, y: 0.5)
                layer.position = CGPoint(x: forward ? 0 : bounds.width, y: bounds.height / 2)
                var from = CATransform3DIdentity
                from.m34 = -1 / 800
                var to = CATransform3DIdentity
                to.m34 = -1 / 800
                to = CATransform3DRotate(to, forward ? -1.31 : 1.31, 0, 1, 0)
                layer.transform = to
                layer.opacity = 0
                let foldAnimation = CABasicAnimation(keyPath: "transform")
                foldAnimation.fromValue = from
                foldAnimation.toValue = to
                foldAnimation.duration = 0.35
                foldAnimation.timingFunction = CAMediaTimingFunction(name: .easeIn)
                let fadeAnimation = CABasicAnimation(keyPath: "opacity")
                fadeAnimation.fromValue = 1
                fadeAnimation.toValue = 0
                fadeAnimation.duration = 0.35
                fadeAnimation.timingFunction = CAMediaTimingFunction(name: .easeIn)
                CATransaction.begin()
                CATransaction.setCompletionBlock {
                    oldSnapshot.removeFromSuperview()
                    completion(true)
                }
                layer.add(foldAnimation, forKey: "fold")
                layer.add(fadeAnimation, forKey: "foldFade")
                CATransaction.commit()
            case "ripple":
                // 新页快照盖圆形遮罩，圆半径从 1 扩到盖住全屏，旧页在圆外被盖住。
                guard let newSnapshot = controller.view.snapshotView(afterScreenUpdates: true) else {
                    oldSnapshot.removeFromSuperview()
                    completion(true)
                    return
                }
                newSnapshot.frame = bounds
                newSnapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                let origin = turnOrigin ?? CGPoint(x: bounds.midX, y: bounds.midY)
                turnOrigin = nil
                let maxRadius = max(
                    hypot(origin.x, origin.y),
                    hypot(bounds.width - origin.x, origin.y),
                    hypot(origin.x, bounds.height - origin.y),
                    hypot(bounds.width - origin.x, bounds.height - origin.y)
                )
                let mask = CAShapeLayer()
                mask.path = UIBezierPath(
                    arcCenter: origin, radius: maxRadius,
                    startAngle: 0, endAngle: .pi * 2, clockwise: true
                ).cgPath
                newSnapshot.layer.mask = mask
                controller.view.addSubview(newSnapshot)
                let rippleAnimation = CABasicAnimation(keyPath: "path")
                rippleAnimation.fromValue = UIBezierPath(
                    arcCenter: origin, radius: 1,
                    startAngle: 0, endAngle: .pi * 2, clockwise: true
                ).cgPath
                rippleAnimation.toValue = mask.path
                rippleAnimation.duration = 0.45
                rippleAnimation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                CATransaction.begin()
                CATransaction.setCompletionBlock {
                    newSnapshot.removeFromSuperview()
                    oldSnapshot.removeFromSuperview()
                    completion(true)
                }
                mask.add(rippleAnimation, forKey: "ripple")
                CATransaction.commit()
            default:
                oldSnapshot.removeFromSuperview()
                completion(true)
            }
        }

        /// fade/none 模式的离散滑动：系统手势已禁用，左滑下一页、右滑
        /// 上一页，走到边界时走跨章翻页（与点按分区同口径）。
        /// 1.9.101：cover/fold/ripple 同样走左右滑；vertical 走上下滑。
        @objc func handleSwipeLeft() { swipeTurn(forward: true) }
        @objc func handleSwipeRight() { swipeTurn(forward: false) }

        /// vertical 模式的离散滑动：上滑下一页、下滑上一页。
        @objc func handleSwipeUp() { swipeTurn(forward: true) }
        @objc func handleSwipeDown() { swipeTurn(forward: false) }

        private func swipeTurn(forward: Bool) {
            // 涟漪圆心：滑动没有点按位置，用页中心。
            if let view = controller?.view {
                turnOrigin = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            }
            let logical = queuedTarget ?? current
            if forward {
                if logical + 1 < pageList.count { go(to: logical + 1) }
                else { performBoundaryTurn(forward: true) }
            } else {
                if logical > 0 { go(to: logical - 1) }
                else { performBoundaryTurn(forward: false) }
            }
        }

        private func startGo(to target: Int) {
            guard let controller, !pageList.isEmpty else { return }
            let direction: UIPageViewController.NavigationDirection = target > current ? .forward : .reverse
            setTurning(true)
            let targetVC = pageController(for: target)
            animateTurn(to: targetVC, direction: direction) { [weak self] finished in
                guard let self else { return }
                // 动画被打断不写状态，页码不超前于画面。
                guard finished,
                      self.controller?.viewControllers?.first === targetVC else {
                    self.queuedTarget = nil
                    self.finishTurn()
                    return
                }
                self.current = target
                self.reportLanding(composite: target, isUserGesture: true)
                let next = self.queuedTarget
                self.queuedTarget = nil
                self.finishTurn()
                if let next, next != self.current {
                    self.startGo(to: next)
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
            willTransitionTo pendingViewControllers: [UIViewController]
        ) {
            // 手势翻页开始也记 turning：重建撞上进行中的手势翻页同样会打断动画。
            setTurning(true)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed,
                  let vc = pageViewController.viewControllers?.first,
                  let index = index(of: vc) else {
                // 手势翻页被取消/没落点：只复位 turning、执行暂存重建，不写页码。
                if !completed { queuedTarget = nil; finishTurn() }
                return
            }
            current = index
            reportLanding(composite: index, isUserGesture: true)
            // 手势翻页完成：排队中的点按目标在这里消费（startGo 的完成回调只覆盖
            // 程序翻页，手势动画不走 startGo）；只消费一次，取完就清。
            let next = queuedTarget
            queuedTarget = nil
            finishTurn()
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
    /// 三点脉冲驱动：仅当本页含脉冲卡附件且在窗口层级内时
    /// 以 10fps 重绘本页（帧由附件按墙钟取），离窗即停，
    /// 普通页零开销。display link 强引用 target，靠
    /// didMoveToWindow(nil) 失效断开，不成环。
    private var pulseDisplayLink: CADisplayLink?
    private var pulseChecked = false
    private var hasPulseCard = false

    init(layout: CurlChapterLayout, page: CurlPage) {
        self.layout = layout
        self.page = page
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = UIColor(layout.palette?.base ?? layout.theme.background)
        contentMode = .redraw
        isMultipleTouchEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            pulseDisplayLink?.invalidate()
            pulseDisplayLink = nil
        } else {
            startPulseIfNeeded()
        }
    }

    private func startPulseIfNeeded() {
        guard pulseDisplayLink == nil else { return }
        if !pulseChecked {
            pulseChecked = true
            let charRange = layout.layoutManager.characterRange(
                forGlyphRange: page.glyphRange, actualGlyphRange: nil)
            if charRange.length > 0,
               NSMaxRange(charRange) <= layout.storage.length {
                layout.storage.enumerateAttribute(
                    .attachment, in: charRange, options: []
                ) { value, _, stop in
                    if value is PulseCardAttachment {
                        hasPulseCard = true
                        stop.pointee = true
                    }
                }
            }
        }
        guard hasPulseCard else { return }
        let link = CADisplayLink(
            target: self, selector: #selector(pulseTick))
        link.preferredFramesPerSecond = 10
        link.add(to: .main, forMode: .common)
        pulseDisplayLink = link
    }

    @objc private func pulseTick() {
        setNeedsDisplay()
    }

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
            UIColor(layout.palette?.base ?? layout.theme.background).setFill()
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

/// 邻章占位页：章名 + 转圈，点按分区与正文页一致（可翻回/开菜单）。
private final class CurlPlaceholderPageController: UIViewController {
    var onTap: ((CGPoint) -> Void)?
    private let chapterTitle: String
    private let layout: CurlChapterLayout

    init(title: String, layout: CurlChapterLayout) {
        self.chapterTitle = title
        self.layout = layout
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(layout.palette?.base ?? layout.theme.background)
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = UIColor(layout.palette?.text ?? layout.theme.text)
        spinner.startAnimating()
        let titleLabel = UILabel()
        titleLabel.text = chapterTitle
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textColor = UIColor(layout.palette?.text ?? layout.theme.text)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        let hintLabel = UILabel()
        hintLabel.text = "正在加载本章…"
        hintLabel.font = .preferredFont(forTextStyle: .callout)
        hintLabel.textColor = UIColor(layout.palette?.secondaryText ?? layout.theme.text)
        hintLabel.textAlignment = .center
        let stack = UIStackView(arrangedSubviews: [titleLabel, spinner, hintLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
        ])
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        onTap?(recognizer.location(in: view))
    }
}

private final class CurlTextPageController: UIViewController {
    let page: CurlPage
    /// 三期 真页流：本页所属章号（-1 = 未启用页流）。
    var flowChapter = -1
    /// 本页章内下标（页面身份，1.9.180）：本章说切片页共享段号、
    /// 页首偏移被压缩重复，翻页定位只认章号+下标，永不按偏移反查。
    var flowLocalIndex = -1
    private let layout: CurlChapterLayout
    private let pageView: CurlTextPageView
    var onTap: ((CGPoint) -> Void)?
    var onDpTap: ((Int, Int) -> Void)?
    var onCardTap: ((Int) -> Void)?
    /// 章末 Top-3 卡片整卡一个动作：点任意处进全章扁平列表。
    var onTop3Tap: (() -> Void)?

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
                    if link == "panghu-top3://" {
                        onTop3Tap?()
                        return
                    }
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

        onTap?(point)
    }
}
