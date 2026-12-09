import SwiftUI

/// 悬浮窗（迷你播放器）：退出播放页后贴在 Tab 栏上方继续播，点一下回播放页。
struct VideoMiniPlayer: View {
    var onTap: () -> Void

    @ObservedObject private var player = VideoPlayer.shared
    @Environment(\.appPalette) private var palette

    var body: some View {
        if let series = player.currentSeries {
            Button(action: onTap) {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.cardFill)
                                .frame(width: 36, height: 36)
                            Image(systemName: "film")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(series.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(player.currentEpisode?.title ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button {
                            player.toggle()
                        } label: {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title3)
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        Button {
                            player.stop()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    ReadingProgressBar(value: series.progressFraction)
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

/// 书架“继续看”卡片：最近在看的视频 + 观看进度，点一下回播放页。
struct ContinueWatchingCard: View {
    let series: VideoSeries
    var onTap: () -> Void
    @Environment(\.appPalette) private var palette

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.12))
                        .frame(width: 52, height: 52)
                    Image(systemName: "film")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("继续看")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(series.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    Text(series.progressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    ReadingProgressBar(value: series.progressFraction)
                }
                Spacer()
                Image(systemName: "play.fill")
                    .foregroundStyle(Color.accentColor)
            }
            .padding(12)
            .background(palette.cardFill,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
