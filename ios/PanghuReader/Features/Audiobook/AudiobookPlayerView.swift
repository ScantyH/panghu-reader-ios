import SwiftUI

/// 有声书播放页：封面、进度条、播放控制、倍速、定时、分集列表。
struct AudiobookPlayerView: View {
    let bookID: UUID

    @ObservedObject private var store = AudiobookStore.shared
    @ObservedObject private var player = AudiobookPlayer.shared
    @Environment(\.appPalette) private var palette
    @State private var sliderValue: Double?

    private var book: Audiobook? { store.book(id: bookID) }

    var body: some View {
        Group {
            if let book {
                playerContent(book: book)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "headphones.slash")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("这本有声书已被删除").font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("有声书")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func playerContent(book: Audiobook) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                // 封面 + 书名
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.cardFill)
                            .frame(width: 180, height: 180)
                        if let url = URL(string: book.coverURL), !book.coverURL.isEmpty {
                            CoverImage(url: url, name: book.title)
                                .frame(width: 180, height: 180)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        } else {
                            Image(systemName: "headphones")
                                .font(.system(size: 64, weight: .light))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(book.title)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                    Text(book.author.isEmpty ? "未知作者" : book.author)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let episode = player.currentBook?.id == book.id ? player.currentEpisode : book.currentEpisode {
                        Text("正在听：第 \(player.currentBook?.id == book.id ? player.currentEpisodeIndex + 1 : book.currentEpisodeIndex + 1) 集 · \(episode.title)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 8)

                // 进度
                VStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { sliderValue ?? player.currentTime },
                            set: { sliderValue = $0 }
                        ),
                        in: 0...max(player.duration, 1),
                        onEditingChanged: { editing in
                            if !editing, let value = sliderValue {
                                player.seek(to: value)
                                sliderValue = nil
                            }
                        }
                    )
                    HStack {
                        Text(AudiobookTimeFormatter.string(from: sliderValue ?? player.currentTime))
                        Spacer()
                        Text(AudiobookTimeFormatter.string(from: player.duration))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                // 播放控制
                HStack(spacing: 28) {
                    Button { player.previousEpisode() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.skip(seconds: -15) } label: {
                        Image(systemName: "gobackward.15")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 28))
                            .frame(width: 68, height: 68)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.skip(seconds: 15) } label: {
                        Image(systemName: "goforward.15")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.nextEpisode() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                }

                // 倍速 / 定时 / 整本下载
                HStack(spacing: 12) {
                    Menu {
                        ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                            Button("\(speed, specifier: "%.2g") 倍速") { player.rate = speed }
                        }
                    } label: {
                        Label("\(player.rate, specifier: "%.2g") 倍速", systemImage: "speedometer")
                    }
                    .buttonStyle(.bordered)
                    Menu {
                        Button("关") { player.setSleepTimer(minutes: 0) }
                        Button("15 分钟") { player.setSleepTimer(minutes: 15) }
                        Button("30 分钟") { player.setSleepTimer(minutes: 30) }
                        Button("60 分钟") { player.setSleepTimer(minutes: 60) }
                    } label: {
                        Label(player.sleepRemaining > 0
                              ? "定时 \(Int(player.sleepRemaining / 60)) 分"
                              : "定时",
                              systemImage: "moon")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button {
                        store.downloadAll(book: book)
                    } label: {
                        Label("缓存整本", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!book.episodes.contains { $0.remoteURL != nil && $0.localFileName == nil })
                }
                .font(.subheadline)

                if let error = player.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                // 分集列表
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("分集 · 共 \(book.episodes.count) 集")
                            .font(.headline)
                        Spacer()
                        Text("已下载 \(book.episodes.filter { $0.isDownloaded }.count) 集")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 8)
                    ForEach(Array(book.episodes.enumerated()), id: \.element.id) { index, episode in
                        AudiobookEpisodeRow(
                            book: book,
                            episode: episode,
                            index: index,
                            isCurrent: player.currentBook?.id == book.id && player.currentEpisodeIndex == index,
                            isPlaying: player.currentBook?.id == book.id && player.currentEpisodeIndex == index && player.isPlaying,
                            downloadProgress: store.downloadProgress[episode.id],
                            downloadError: store.downloadFailed[episode.id],
                            onTap: {
                                if player.currentBook?.id == book.id && player.currentEpisodeIndex == index {
                                    player.toggle()
                                } else {
                                    player.play(book: book, episodeIndex: index, position: 0)
                                }
                            },
                            onDownload: { store.download(episode: episode, in: book) },
                            onDeleteDownload: { store.deleteDownloadedFile(bookID: book.id, episodeID: episode.id) }
                        )
                        if index < book.episodes.count - 1 {
                            Divider()
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(palette.base)
    }
}

private struct AudiobookEpisodeRow: View {
    let book: Audiobook
    let episode: AudiobookEpisode
    let index: Int
    let isCurrent: Bool
    let isPlaying: Bool
    let downloadProgress: Double?
    /// 下载失败原因（有值 = 下载失败，显示重试按钮）。
    let downloadError: String?
    let onTap: () -> Void
    let onDownload: () -> Void
    let onDeleteDownload: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                if episode.played {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if isCurrent {
                    Image(systemName: isPlaying ? "waveform" : "play.circle.fill")
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text("\(index + 1)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(episode.title)
                        .font(.subheadline)
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    Text(episode.duration > 0
                         ? AudiobookTimeFormatter.string(from: episode.duration)
                         : "时长未知")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                downloadControl
            }
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var downloadControl: some View {
        if let progress = downloadProgress {
            // 下载中：进度圈，点一下取消。
            Button {
                AudiobookStore.shared.cancelDownload(episodeID: episode.id)
            } label: {
                ProgressView(value: progress)
                    .progressViewStyle(.circular)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
        } else if downloadError != nil {
            // 下载失败：点一下重试（有续传数据就接着下，没有就从头下）。
            Button {
                AudiobookStore.shared.retryDownload(episodeID: episode.id)
            } label: {
                Image(systemName: "arrow.clockwise.circle")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        } else if episode.isDownloaded {
            Menu {
                Button("删除已下载音频", role: .destructive, action: onDeleteDownload)
            } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.green)
            }
            .buttonStyle(.plain)
        } else if episode.remoteURL != nil {
            Button(action: onDownload) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        // 本地导入的集一定有 localFileName；既没文件又没远程地址的集不显示下载按钮。
    }
}
