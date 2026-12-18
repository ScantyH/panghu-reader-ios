import SwiftUI

/// 评论行（起点读书风格）：头像 + 昵称/称号 + 正文 + 图片/语音 + 底部 时间·地点 / 回复数 / 点赞。
/// 保留原有字段：comment / style / theme / emoji / replyContent / onTapUser。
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
    /// 楼中楼：传入才显示回复区。
    var replyContent: (() -> AnyView)? = nil
    var onTapUser: (() -> Void)? = nil

    private var avatarSize: Double { max(style.avatarSize, 34) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                if style.showsAvatar {
                    CayAvatarView(url: comment.avatar, size: avatarSize, theme: theme)
                }
                VStack(alignment: .leading, spacing: 6) {
                    nameRow
                    if !comment.content.isEmpty {
                        Text(CayEmojiText.convert(comment.content, spec: emoji))
                            .font(.system(size: style.fontSize, weight: CayCommentWeightCompat.swiftUIFont(style.weight)))
                            .foregroundStyle(theme.text)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !comment.images.isEmpty {
                        CayCommentImagesView(urls: comment.images, theme: theme)
                    }
                    if !comment.audio.isEmpty {
                        Label("语音 \(comment.audioDuration)″", systemImage: "waveform")
                            .font(.system(size: style.fontSize - 1))
                            .foregroundStyle(theme.accent)
                    }
                    footer
                }
            }
            if let replyContent {
                replyContent()
                    .padding(.leading, style.showsAvatar ? avatarSize + 10 : 0)
            }
        }
        .padding(.vertical, 11)
    }

    private var nameRow: some View {
        HStack(spacing: 5) {
            Button {
                onTapUser?()
            } label: {
                Text(comment.user)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(onTapUser == nil)
            if comment.isAuthor {
                Text("作者")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .foregroundStyle(theme.accent)
            }
            if style.showsBadge, !comment.badge.isEmpty {
                Text(comment.badge)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .foregroundStyle(theme.accent.opacity(0.9))
            }
            if !comment.replyTo.isEmpty {
                Text("回复 \(comment.replyTo)")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondary.opacity(0.85))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                if !comment.timeText.isEmpty || comment.time > 0 {
                    Text(comment.timeText.isEmpty ? Self.timeText(comment.time) : comment.timeText)
                }
                if !comment.location.isEmpty {
                    Text(comment.location)
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(theme.secondary.opacity(0.85))
            .lineLimit(1)
            Spacer(minLength: 0)
            if comment.replyCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "bubble.left")
                    Text("\(comment.replyCount)")
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondary)
            }
            HStack(spacing: 3) {
                Image(systemName: comment.likes > 0 ? "hand.thumbsup" : "hand.thumbsup")
                Text("\(comment.likes)")
            }
            .font(.system(size: 12))
            .foregroundStyle(theme.secondary)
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

/// 起点风格的段评引用条：浅灰圆角块 + 左侧竖条，展示被评论的原文。
struct CayCommentQuoteView: View {
    let quote: String
    let theme: CayTheme

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(theme.secondary.opacity(0.35))
                .frame(width: 3)
            Text(quote)
                .font(.system(size: 13))
                .foregroundStyle(theme.secondary)
                .lineLimit(3)
                .lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(theme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
