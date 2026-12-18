import SwiftUI
import UIKit

/// 起点风格正文段落：UITextView 渲染，段评角标作为**内联附件**贴在段落最后一个字后面（可换行），
/// 点击角标打开该段段评，点正文其它位置呼出/收起阅读菜单。
struct CayParagraphTextView: UIViewRepresentable {
    let text: String
    let commentCount: Int
    let fontSize: CGFloat
    let lineSpacingFactor: CGFloat
    let kerning: CGFloat
    let textColor: UIColor
    let accentColor: UIColor
    let backgroundColor: UIColor
    let onBubbleTap: () -> Void
    let onBodyTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onBubbleTap: onBubbleTap, onBodyTap: onBodyTap)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.lineBreakMode = .byWordWrapping
        view.dataDetectorTypes = []
        view.adjustsFontForContentSizeCategory = false
        view.setContentHuggingPriority(.required, for: .vertical)
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.onBubbleTap = onBubbleTap
        context.coordinator.onBodyTap = onBodyTap
        context.coordinator.bubbleRange = nil
        uiView.attributedText = makeAttributed(context: context)
        uiView.tintColor = accentColor
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    private func makeAttributed(context: Context) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = max(0, fontSize * (lineSpacingFactor - 1))
        paragraph.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize),
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
            .kern: kerning,
        ]
        let result = NSMutableAttributedString(string: text, attributes: attrs)
        if commentCount > 0 {
            let image = Self.bubbleImage(count: commentCount, fontSize: fontSize,
                                         accent: accentColor, fill: backgroundColor)
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = CGRect(x: 2,
                                       y: -(image.size.height - fontSize * 0.82),
                                       width: image.size.width,
                                       height: image.size.height)
            let bubble = NSMutableAttributedString(attachment: attachment)
            let range = NSRange(location: bubble.length - 1, length: 1)
            bubble.addAttribute(.link, value: "caybubble://t", range: range)
            context.coordinator.bubbleRange = NSRange(location: result.length, length: bubble.length)
            result.append(bubble)
        }
        return result
    }

    static func bubbleImage(count: Int, fontSize: CGFloat, accent: UIColor, fill: UIColor) -> UIImage {
        let label = "\(count)"
        let numberFont = UIFont.systemFont(ofSize: max(9, fontSize * 0.56), weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: accent]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let w = max(26, ceil(textSize.width) + 12)
        let h = max(24, ceil(textSize.height) + 15)
        let tail: CGFloat = 4
        let size = CGSize(width: w + tail, height: h + 2)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let rect = CGRect(x: tail, y: 0, width: w, height: h)
            let body = UIBezierPath(roundedRect: rect, cornerRadius: 5.5)
            let tailPath = UIBezierPath()
            tailPath.move(to: CGPoint(x: rect.minX + 3, y: rect.maxY - 6))
            tailPath.addLine(to: CGPoint(x: rect.minX - tail, y: rect.maxY + 1))
            tailPath.addLine(to: CGPoint(x: rect.minX + 9, y: rect.maxY))
            tailPath.close()
            fill.setFill()
            body.fill()
            tailPath.fill()
            accent.setStroke()
            body.lineWidth = 1.1
            body.stroke()
            tailPath.lineWidth = 1.1
            tailPath.stroke()
            let textX = rect.midX - textSize.width / 2
            (label as NSString).draw(at: CGPoint(x: textX, y: rect.minY + 2.5), withAttributes: attrs)
            let barHeights: [CGFloat] = [2.8, 4.6, 3.6]
            let barW: CGFloat = 1.5
            let gap: CGFloat = 1.3
            let totalW = CGFloat(barHeights.count) * barW + CGFloat(barHeights.count - 1) * gap
            let baseY = rect.maxY - 3.5
            accent.setFill()
            for (index, bh) in barHeights.enumerated() {
                let x = rect.midX - totalW / 2 + CGFloat(index) * (barW + gap)
                UIBezierPath(roundedRect: CGRect(x: x, y: baseY - bh, width: barW, height: bh),
                             cornerRadius: 0.8).fill()
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var onBubbleTap: () -> Void
        var onBodyTap: () -> Void
        var bubbleRange: NSRange?

        init(onBubbleTap: @escaping () -> Void, onBodyTap: @escaping () -> Void) {
            self.onBubbleTap = onBubbleTap
            self.onBodyTap = onBodyTap
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let textView = gesture.view as? UITextView else { return }
            let location = gesture.location(in: textView)
            let container = textView.textContainer
            let layoutManager = textView.layoutManager
            let index = layoutManager.characterIndex(
                for: location,
                in: container,
                fractionOfDistanceBetweenInsertionPoints: nil
            )
            if let range = bubbleRange, index >= range.location, index < range.location + range.length {
                onBubbleTap()
                return
            }
            // 点在文字空白/边距也视为正文点击（呼出菜单）
            onBodyTap()
        }
    }
}
