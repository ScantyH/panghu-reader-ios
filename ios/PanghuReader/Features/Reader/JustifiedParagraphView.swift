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
                alignment: view.alignment, color: view.color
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

        let font = fontName.isEmpty
            ? UIFont.systemFont(ofSize: fontSize)
            : (UIFont(name: fontName, size: fontSize) ?? UIFont.systemFont(ofSize: fontSize))

        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
                .kern: letterSpacing
            ]
        )
    }
}
