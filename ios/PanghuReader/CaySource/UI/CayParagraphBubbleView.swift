import SwiftUI

/// 起点风格段评角标：描边小气泡 + 数量 + 三根小柱（标题旁用）。
struct CayParagraphBubbleView: View {
    let count: Int
    let theme: CayTheme
    var onTap: () -> Void

    var accent: Color {
        theme.isDark
            ? Color(red: 1.0, green: 0.48, blue: 0.42)
            : Color(red: 0.949, green: 0.365, blue: 0.271)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 1) {
                Text("\(count)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                HStack(alignment: .bottom, spacing: 1.4) {
                    bar(3); bar(5); bar(4)
                }
            }
            .foregroundStyle(accent)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(theme.background.opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(accent, lineWidth: 1.1)
            )
            .overlay(alignment: .bottomLeading) {
                BubbleTail()
                    .fill(theme.background.opacity(0.7))
                    .frame(width: 7, height: 6)
                    .offset(x: 1, y: 4)
                    .overlay(
                        BubbleTail()
                            .stroke(accent, lineWidth: 1.1)
                            .frame(width: 7, height: 6)
                            .offset(x: 1, y: 4)
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func bar(_ h: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 0.8)
            .fill(accent)
            .frame(width: 1.6, height: h)
    }
}

struct BubbleTail: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.maxY - 1))
        p.closeSubpath()
        return p
    }
}
