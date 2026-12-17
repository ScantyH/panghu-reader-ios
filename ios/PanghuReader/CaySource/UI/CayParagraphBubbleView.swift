import SwiftUI

/// 孤岛 `ParagraphBubble`（E1 字段：count / image）与全局 `bubble` 样式。
/// 正文里每段右下角的小气泡；显示 `{{count}}评`，点击打开该段评论面板。
struct CayParagraphBubbleView: View {
    let count: Int
    let theme: CayTheme
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold))
                Text("评")
                    .font(.system(size: 10, weight: .medium))
                    .opacity(0.85)
            }
            .foregroundStyle(theme.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(theme.accent.opacity(0.10), in: Capsule())
            .overlay(
                Capsule().stroke(theme.accent.opacity(0.22), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }
}
