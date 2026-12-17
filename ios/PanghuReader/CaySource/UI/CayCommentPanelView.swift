import SwiftUI

/// 孤岛 `CommentPanel`（E1 字段：swipeToClose / startsExpanded / onClose / content /
/// shown / expanded / panelDragY / dragX / closing）。
/// 面板尺寸由 `CommentPanelSize`（half / full）决定；`swipeToClose` 开启时下滑可关闭。
struct CayCommentPanelView<Content: View>: View {
    let title: String
    let panelSize: CayCommentPanelSize
    let swipeToClose: Bool
    let theme: CayTheme
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var dragY: CGFloat = 0
    @State private var dragX: CGFloat = 0
    @State private var closing = false

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(theme.secondary.opacity(0.35))
                .frame(width: 36, height: 5)
                .padding(.top, 8)
                .padding(.bottom, 6)
            HStack {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.text)
                Spacer()
                Button("关闭", action: close)
                    .font(.system(size: 15))
                    .foregroundStyle(theme.accent)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            Divider().opacity(0.3)
            ScrollView {
                content()
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
            }
        }
        .background(theme.background.ignoresSafeArea())
        .offset(x: dragX, y: max(0, dragY))
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    guard swipeToClose else { return }
                    dragY = value.translation.height
                    dragX = 0
                }
                .onEnded { value in
                    guard swipeToClose else { return }
                    if value.translation.height > 110 {
                        close()
                    } else {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            dragY = 0
                        }
                    }
                }
        )
        .presentationDetents(panelSize == .full ? [.large] : [.medium, .large])
        .presentationDragIndicator(.hidden)
        .presentationCornerRadius(20)
    }

    private func close() {
        guard !closing else { return }
        closing = true
        onClose()
    }
}
