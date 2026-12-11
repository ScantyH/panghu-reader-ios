import SwiftUI
import UIKit

/// 滚动模式正文：UILabel 支持 NSParagraphStyle 的两端对齐，
/// SwiftUI Text 目前没有 justified，所以用 UILabel 承载正文。
struct JustifiedParagraphView: UIViewRepresentable {
    let text: String
    let fontName: String
    let fontSize: CGFloat
    let lineHeight: CGFloat
    let letterSpacing: CGFloat
    let alignment: NSTextAlignment
    let color: UIColor
    /// 四期 CSS 逐段样式 + 五期载荷（content/伪元素/::match，空 = 现有行为）。
    var cssStyle: ReaderCSSStyle = ReaderCSSStyle()

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    /// 段落布局缓存（PF-36）：UILabel 的 NSAttributedString 构建与
    /// sizeThatFits 量测只在输入变化时重算；同一行反复 update/size 时复用。
    /// Coordinator 随行实例存活，行复用/章节切换时输入比较会自然失效重建。
    final class Coordinator {
        private struct Inputs: Equatable {
            let text: String
            let fontName: String
            let fontSize: CGFloat
            let lineHeight: CGFloat
            let letterSpacing: CGFloat
            let alignment: NSTextAlignment
            let color: UIColor
            let cssStyle: ReaderCSSStyle
        }
        private var lastInputs: Inputs?
        private var lastAttributed: NSAttributedString?
        private var lastWidth: CGFloat = 0
        private var lastSize: CGSize = .zero

        /// 当前输入对应的富文本；输入没变返回缓存的同一份，并告知调用方未变。
        func attributedText(for view: JustifiedParagraphView) -> (NSAttributedString, Bool) {
            let inputs = Inputs(
                text: view.text, fontName: view.fontName, fontSize: view.fontSize,
                lineHeight: view.lineHeight, letterSpacing: view.letterSpacing,
                alignment: view.alignment, color: view.color,
                cssStyle: view.cssStyle
            )
            if inputs == lastInputs, let cached = lastAttributed { return (cached, false) }
            let built = view.attributedText
            lastInputs = inputs
            lastAttributed = built
            lastWidth = 0 // 样式变了，旧宽度下的量测失效
            lastSize = .zero
            return (built, true)
        }

        func size(for view: JustifiedParagraphView, width: CGFloat, uiView: UILabel) -> CGSize {
            let (text, changed) = attributedText(for: view)
            // 量测前先保证 label 上是当前文本，否则量的是旧文本的高度。
            if changed { uiView.attributedText = text }
            if !changed, width == lastWidth, lastSize != .zero { return lastSize }
            uiView.preferredMaxLayoutWidth = width
            let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            let result = CGSize(width: width, height: ceil(measured.height))
            lastWidth = width
            lastSize = result
            return result
        }
    }

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.backgroundColor = .clear
        label.isOpaque = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        // PF-36：输入没变不重建富文本、不重复赋值，避免每次 SwiftUI 认为
        // 该行需要更新时都走一次 NSAttributedString 构建。
        let (text, changed) = context.coordinator.attributedText(for: self)
        if changed { label.attributedText = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return context.coordinator.size(for: self, width: width, uiView: uiView)
    }

    private var attributedText: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = max(0, fontSize * (lineHeight - 1))
        paragraph.firstLineHeadIndent = 0
        paragraph.headIndent = 0
        paragraph.tailIndent = 0

        var size = fontSize
        let viewport = UIScreen.main.bounds.size
        if let v = cssStyle.length("font-size", baseFontSize: Double(fontSize), viewport: viewport) {
            size = CGFloat(min(48, max(8, v)))
        }
        var font = fontName.isEmpty
            ? UIFont.systemFont(ofSize: size)
            : (UIFont(name: fontName, size: size) ?? UIFont.systemFont(ofSize: size))
        if let family = cssStyle["font-family"] {
            for candidate in family.split(separator: ",") {
                let name = candidate.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                let mapped = name.lowercased() == "serif" ? "Songti SC"
                    : (name.lowercased() == "monospace" ? "Menlo" : name)
                if let custom = UIFont(name: mapped, size: size) {
                    font = custom
                    break
                }
            }
        }
        if let weight = cssStyle["font-weight"]?.lowercased(),
           ["bold", "700", "semibold", "600", "heavy", "800", "900"].contains(weight),
           let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        if cssStyle["font-style"]?.lowercased() == "italic",
           let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        var textColor = cssStyle.color("color") ?? color
        if let opacity = cssStyle.number("opacity") {
            textColor = textColor.withAlphaComponent(CGFloat(min(1, max(0, opacity))))
        }
        if cssStyle.isInvisible { textColor = .clear }
        if let align = cssStyle["text-align"]?.lowercased() {
            paragraph.alignment = align == "center" ? .center
                : (align == "right" ? .right : (align == "justify" ? .justified : .left))
        }
        if let lh = cssStyle["line-height"] {
            if let multiple = Double(lh) {
                paragraph.lineSpacing = max(0, size * CGFloat(multiple - 1))
            } else if let v = cssStyle.length("line-height", baseFontSize: Double(size), viewport: viewport) {
                paragraph.lineSpacing = max(0, CGFloat(v) - font.lineHeight)
            }
        }
        if let v = cssStyle.length("margin-bottom", baseFontSize: Double(size), viewport: viewport) {
            paragraph.paragraphSpacing = max(0, CGFloat(v))
        }
        if let v = cssStyle.length("margin-left", baseFontSize: Double(size), viewport: viewport) {
            paragraph.headIndent = max(0, CGFloat(v))
            paragraph.firstLineHeadIndent += max(0, CGFloat(v))
        }
        if let v = cssStyle.length("margin-right", baseFontSize: Double(size), viewport: viewport) {
            paragraph.tailIndent = -max(0, CGFloat(v))
        }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
            .kern: cssStyle.length("letter-spacing", baseFontSize: Double(size), viewport: viewport)
                .map { NSNumber(value: $0) } ?? NSNumber(value: Double(letterSpacing)),
        ]
        if let bg = cssStyle.color("text-background") ?? cssStyle.color("-cay-text-background")
            ?? cssStyle.color("mark") {
            attrs[.backgroundColor] = bg
        }
        if let decoration = cssStyle["text-decoration"]?.lowercased()
            ?? cssStyle["text-decoration-line"]?.lowercased() {
            if decoration.contains("underline") {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if decoration.contains("line-through") {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
        }
        var displayText = text
        if let transform = cssStyle["text-transform"]?.lowercased() {
            switch transform {
            case "uppercase": displayText = displayText.uppercased()
            case "lowercase": displayText = displayText.lowercased()
            case "capitalize": displayText = displayText.capitalized
            default: break
            }
        }
        // 五期：content 替换整段、::before/::after 文字与图片进排版、
        // ::match 片段高亮（载荷挂在样式 values 里，见 ReaderCSS）。
        // 空样式时三者皆空，行为与旧版逐字一致。
        let output = NSMutableAttributedString()
        let before = cssStyle.beforeStyle
        if !before.contentParts.isEmpty && !before.isHidden {
            output.append(ReaderCSSAttributed.attributedContent(
                parts: before.contentParts, style: before,
                baseAttributes: attrs, baseFont: font))
        }
        if !cssStyle.contentParts.isEmpty {
            output.append(ReaderCSSAttributed.attributedContent(
                parts: cssStyle.contentParts, style: cssStyle,
                baseAttributes: attrs, baseFont: font))
        } else {
            let start = output.length
            output.append(NSAttributedString(string: displayText,
                                             attributes: attrs))
            ReaderCSSAttributed.applyMatch(
                cssStyle.matchRules, to: output,
                range: NSRange(location: start,
                               length: output.length - start),
                baseFont: font)
        }
        let after = cssStyle.afterStyle
        if !after.contentParts.isEmpty && !after.isHidden {
            output.append(ReaderCSSAttributed.attributedContent(
                parts: after.contentParts, style: after,
                baseAttributes: attrs, baseFont: font))
        }
        return output
    }
}
