import SwiftUI

/// 孤岛 `CommentRow`（E1 字段：comment / style / css / avatarSize；Style：fontSize / weight /
/// showsAvatar / showsBadge）。CSS 类名结构照 `CSS_GUIDE.md`：
/// `.avatar .user .badge .author .text .time .location .likes .reply-count .reply-to .quote`。
struct CayCommentRowStyle {
    var fontSize: Double = 15
    var weight: String = "regular"
    var showsAvatar: Bool = true
    var showsBadge: Bool = true
    var avatarSize: Double = 34
}

struct CayCommentRowView: View {
    let comment: CayComment
    let style: CayCommentRowStyle
    let theme: CayTheme
    let emoji: CayEmojiSpec?
    /// 楼中楼：传入才显示回复区（孤岛「完整评论页声明了 comments.replies 且 replyCount > 0 才创建」）。
    var replyContent: (() -> AnyView)? = nil
    var onTapUser: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                if style.showsAvatar {
                    CayAvatarView(url: comment.avatar, size: style.avatarSize, theme: theme)
                }
                VStack(alignment: .leading, spacing: 4) {
                    header
                    if !comment.content.isEmpty {
                        Text(CayEmojiText.convert(comment.content, spec: emoji))
                            .font(.system(size: style.fontSize, weight: CayCommentWeightCompat.swiftUIFont(style.weight)))
                            .foregroundStyle(theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !comment.images.isEmpty {
                        CayCommentImagesView(urls: comment.images, theme: theme)
                    }
                    if !comment.audio.isEmpty {
                        Label("语音 \(comment.audioDuration)s", systemImage: "waveform")
                            .font(.system(size: style.fontSize - 1))
                            .foregroundStyle(theme.accent)
                    }
                    footer
                }
            }
            if let replyContent {
                replyContent()
                    .padding(.leading, style.showsAvatar ? style.avatarSize + 10 : 0)
            }
        }
        .padding(.vertical, 8)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(comment.user)
                .font(.system(size: style.fontSize - 1, weight: .medium))
                .foregroundStyle(theme.secondary)
            if comment.isAuthor {
                Text("作者")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(theme.accent.opacity(0.15), in: Capsule())
                    .foregroundStyle(theme.accent)
            }
            if style.showsBadge, !comment.badge.isEmpty {
                Text(comment.badge)
                    .font(.system(size: 10))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(theme.card, in: Capsule())
                    .foregroundStyle(theme.secondary)
            }
            if !comment.replyTo.isEmpty {
                Text("回复 \(comment.replyTo)")
                    .font(.system(size: style.fontSize - 1))
                    .foregroundStyle(theme.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if !comment.timeText.isEmpty || comment.time > 0 {
                Text(comment.timeText.isEmpty ? Self.timeText(comment.time) : comment.timeText)
                    .font(.system(size: style.fontSize - 2))
                    .foregroundStyle(theme.secondary)
            }
            if !comment.location.isEmpty {
                Text(comment.location)
                    .font(.system(size: style.fontSize - 2))
                    .foregroundStyle(theme.secondary)
            }
            Spacer(minLength: 0)
            if comment.likes > 0 {
                Label("\(comment.likes)", systemImage: "hand.thumbsup")
                    .font(.system(size: style.fontSize - 2))
                    .foregroundStyle(theme.secondary)
            }
            if comment.replyCount > 0 {
                Label("\(comment.replyCount)", systemImage: "bubble.right")
                    .font(.system(size: style.fontSize - 2))
                    .foregroundStyle(theme.secondary)
            }
        }
    }

    static func timeText(_ seconds: Int) -> String {
        guard seconds > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            ? "MM-dd HH:mm" : "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

struct CayAvatarView: View {
    let url: String
    let size: Double
    let theme: CayTheme

    var body: some View {
        Group {
            if let link = URL(string: url), !url.isEmpty {
                AsyncImage(url: link) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var placeholder: some View {
        Circle().fill(theme.card)
            .overlay(Image(systemName: "person.fill").font(.system(size: size * 0.45))
                .foregroundStyle(theme.secondary))
    }
}

struct CayCommentImagesView: View {
    let urls: [String]
    let theme: CayTheme

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(urls.prefix(3).enumerated()), id: \.offset) { _, url in
                if let link = URL(string: url) {
                    AsyncImage(url: link) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            Rectangle().fill(theme.card)
                        }
                    }
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}

/// 孤岛 `CommentQuote`：面板顶部被评论的原文。
struct CayCommentQuoteView: View {
    let quote: String
    let theme: CayTheme

    var body: some View {
        Text(quote)
            .font(.system(size: 14))
            .foregroundStyle(theme.secondary)
            .lineLimit(3)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.card, in: RoundedRectangle(cornerRadius: 10))
    }
}
