import SwiftUI

/// 孤岛 `AuthorNoteSheet` / `AuthorNoteContent` / `AuthorNoteAvatar`。
/// CSS 类名：`.note`、`.note-label`（“作者的话”）、`.note-author`、`.note-text`、`.note-avatar`。
/// `AuthorNoteStyle`：glass / card / plain / hidden。
struct CayAuthorNoteView: View {
    let note: CayAuthorNote
    let style: CayChapterStyle
    let theme: CayTheme
    let emoji: CayEmojiSpec?
    var fontSize: Double = 14

    var body: some View {
        if style == .hidden || (note.text.isEmpty && note.images.isEmpty) {
            EmptyView()
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("作者的话")
                    .font(.system(size: fontSize - 2, weight: .semibold))
                    .foregroundStyle(theme.accent)
                if !note.user.isEmpty {
                    Text(note.user)
                        .font(.system(size: fontSize - 2))
                        .foregroundStyle(theme.secondary)
                }
                Spacer(minLength: 0)
                if note.time > 0 || !note.timeText.isEmpty {
                    Text(note.timeText.isEmpty ? Self.timeText(note.time) : note.timeText)
                        .font(.system(size: fontSize - 3))
                        .foregroundStyle(theme.secondary)
                }
            }
            HStack(alignment: .top, spacing: 8) {
                if !note.avatar.isEmpty {
                    CayAvatarView(url: note.avatar, size: 28, theme: theme)
                }
                VStack(alignment: .leading, spacing: 6) {
                    if !note.text.isEmpty {
                        Text(CayEmojiText.convert(note.text, spec: emoji))
                            .font(.system(size: fontSize))
                            .foregroundStyle(theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !note.images.isEmpty {
                        CayCommentImagesView(urls: note.images, theme: theme)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
    }

    @ViewBuilder
    private var background: some View {
        switch style {
        case .glass: RoundedRectangle(cornerRadius: 12).fill(.ultraThinMaterial)
        case .card, .plain: RoundedRectangle(cornerRadius: 12).fill(theme.card)
        case .hidden: Color.clear
        }
    }

    static func timeText(_ seconds: Int) -> String {
        guard seconds > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
