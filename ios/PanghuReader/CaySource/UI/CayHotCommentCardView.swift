import SwiftUI

/// 孤岛 `HotCommentCard`（E1 字段：comment / theme / style / lines / template / fontSize / css /
/// showsAvatar / onTap / preparedStyles）与 `HotCommentStyle`（glass/card/line/custom/hidden）。
/// 位置：正文段落下方；`ParagraphDiscussion` 口径下每段最多一条热评。
struct CayHotCommentCardView: View {
    let hot: CayHotComment
    let style: CayHotStyle
    let lines: Int
    let fontSize: Double
    let showsAvatar: Bool
    let theme: CayTheme
    let emoji: CayEmojiSpec?
    var onTap: (() -> Void)?

    var body: some View {
        if style == .hidden || hot.comment.content.isEmpty && hot.comment.images.isEmpty {
            EmptyView()
        } else {
            content
        }
    }

    private var content: some View {
        Button {
            onTap?()
        } label: {
            HStack(alignment: .top, spacing: 8) {
                if showsAvatar {
                    CayAvatarView(url: hot.comment.avatar, size: 26, theme: theme)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("热评")
                            .font(.system(size: fontSize - 2, weight: .semibold))
                            .foregroundStyle(theme.accent)
                        Text(hot.comment.user)
                            .font(.system(size: fontSize - 2, weight: .medium))
                            .foregroundStyle(theme.secondary)
                        Spacer(minLength: 0)
                        if hot.comment.likes > 0 {
                            Label("\(hot.comment.likes)", systemImage: "hand.thumbsup")
                                .font(.system(size: fontSize - 3))
                                .foregroundStyle(theme.secondary)
                        }
                    }
                    Text(CayEmojiText.convert(hot.comment.content, spec: emoji))
                        .font(.system(size: fontSize))
                        .foregroundStyle(theme.text)
                        .lineLimit(lines > 0 ? lines : nil)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background)
            .overlay(alignment: .leading) { leadingLine }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var background: some View {
        switch style {
        case .glass:
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.ultraThinMaterial)
        case .card:
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(theme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(theme.secondary.opacity(0.12), lineWidth: 0.8)
                )
        case .line, .custom:
            Color.clear
        case .hidden:
            Color.clear
        }
    }

    @ViewBuilder
    private var leadingLine: some View {
        if style == .line {
            RoundedRectangle(cornerRadius: 2).fill(theme.accent.opacity(0.5))
                .frame(width: 3)
                .padding(.vertical, 4)
        }
    }
}
