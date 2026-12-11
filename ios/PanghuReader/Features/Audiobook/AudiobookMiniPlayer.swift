import SwiftUI

/// 悬浮窗（迷你播放器）：退出播放页后贴在 Tab 栏上方继续播，点一下回播放页。
struct AudiobookMiniPlayer: View {
    var onTap: () -> Void

    @ObservedObject private var player = AudiobookPlayer.shared
    @Environment(\.appPalette) private var palette

    private var miniSubtitle: String {
        if let progress = player.decryptProgress {
            return progress.displayText
        }
        if let error = player.decryptError {
            return error
        }
        if let cue = player.currentSubtitleText, !cue.isEmpty {
            return cue
        }
        return player.currentEpisode?.title ?? ""
    }

    var body: some View {
        if let book = player.currentBook {
            Button(action: onTap) {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.cardFill)
                                .frame(width: 36, height: 36)
                            Image(systemName: "headphones")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(book.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            // 六期 副标题优先：解密阶段 > 解密失败 >
                            // 当前字幕句 > 集标题。
                            Text(miniSubtitle)
                                .font(.caption)
                                .foregroundStyle(player.decryptError != nil
                                                 && player.decryptProgress == nil
                                                 ? Color.red : Color.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button {
                            player.toggle()
                        } label: {
                            Image(systemName: player.decryptProgress != nil
                                  ? "xmark.circle.fill"
                                  : (player.isPlaying ? "pause.fill" : "play.fill"))
                                .font(.title3)
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    ReadingProgressBar(value: book.progressFraction)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                }
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 12)
            }
            .buttonStyle(.plain)
        }
    }
}

/// 书架“继续听”卡片：最近在听的有声书 + 听书进度，点一下回播放页。
struct ContinueListeningCard: View {
    let book: Audiobook
    var onTap: () -> Void
    @Environment(\.appPalette) private var palette

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 52, height: 52)
                    Image(systemName: "headphones")
                        .font(.title2)
                        .foregroundStyle(Color.primary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("继续听")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.primary)
                        Text(book.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    Text(book.progressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    ReadingProgressBar(value: book.progressFraction)
                }
                Spacer()
                Image(systemName: "play.fill")
                    .foregroundStyle(Color.primary)
            }
            .padding(12)
            .background(palette.cardFill,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
