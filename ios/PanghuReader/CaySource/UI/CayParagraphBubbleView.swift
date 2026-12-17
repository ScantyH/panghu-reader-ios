import SwiftUI

/// 孤岛 `ParagraphBubble`（E1 字段：count / image）与全局 `bubble` 样式。
/// 正文里每段右下角的小气泡；显示 `{{count}}评`，点击打开该段评论面板。
struct CayParagraphBubbleView: View {
    let count: Int
    let theme: CayTheme
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text("\(count)评")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.bubble)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(theme.card.opacity(0.8), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
