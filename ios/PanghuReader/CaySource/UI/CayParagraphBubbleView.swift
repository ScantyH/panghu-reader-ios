import SwiftUI

/// 段评气泡（起点读书风格）：段落右下角的小胶囊，聊天气泡图标 + 数量。
/// 点开走 `openPanel(.paragraph(index:quote:))` 弹段评面板。
struct CayParagraphBubbleView: View {
    let count: Int
    let theme: CayTheme
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 3.5) {
                Image(systemName: "ellipsis.bubble.fill")
                    .font(.system(size: 10.5, weight: .medium))
                Text("\(count)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(theme.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(theme.card.opacity(0.88), in: Capsule())
            .overlay(Capsule().stroke(theme.secondary.opacity(0.14), lineWidth: 0.6))
            .frame(minWidth: 44, minHeight: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
