import SwiftUI

/// 下载管理：有声书 + 视频的下载任务放一起看——
/// 下载中（进度、取消）、下载失败（原因、重试）、已下载（按书/剧分，点进去管单集）。
/// 下载完的和没下完的在不同分区，状态一眼分清。
struct DownloadCenterView: View {
    @ObservedObject private var audioStore = AudiobookStore.shared
    @ObservedObject private var videoStore = VideoStore.shared
    @Environment(\.appPalette) private var palette

    private struct TaskRow: Identifiable {
        var id: UUID { episodeID }
        let episodeID: UUID
        let kind: MediaDownloadKey.Kind
        let ownerTitle: String
        let episodeTitle: String
    }

    private var activeTasks: [TaskRow] {
        var tasks: [TaskRow] = []
        for book in audioStore.books {
            for episode in book.episodes where audioStore.downloadProgress[episode.id] != nil {
                tasks.append(TaskRow(episodeID: episode.id, kind: .audiobook,
                                    ownerTitle: book.title, episodeTitle: episode.title))
            }
        }
        for item in videoStore.series {
            for episode in item.episodes where videoStore.downloadProgress[episode.id] != nil {
                tasks.append(TaskRow(episodeID: episode.id, kind: .video,
                                    ownerTitle: item.title, episodeTitle: episode.title))
            }
        }
        return tasks
    }

    private var failedTasks: [TaskRow] {
        var tasks: [TaskRow] = []
        for book in audioStore.books {
            for episode in book.episodes where audioStore.downloadFailed[episode.id] != nil {
                tasks.append(TaskRow(episodeID: episode.id, kind: .audiobook,
                                    ownerTitle: book.title, episodeTitle: episode.title))
            }
        }
        for item in videoStore.series {
            for episode in item.episodes where videoStore.downloadFailed[episode.id] != nil {
                tasks.append(TaskRow(episodeID: episode.id, kind: .video,
                                    ownerTitle: item.title, episodeTitle: episode.title))
            }
        }
        return tasks
    }

    private func progress(for task: TaskRow) -> Double {
        task.kind == .audiobook
            ? (audioStore.downloadProgress[task.episodeID] ?? 0)
            : (videoStore.downloadProgress[task.episodeID] ?? 0)
    }

    private func note(for task: TaskRow) -> String? {
        task.kind == .audiobook
            ? audioStore.downloadNotes[task.episodeID]
            : videoStore.downloadNotes[task.episodeID]
    }

    private func reason(for task: TaskRow) -> String {
        task.kind == .audiobook
            ? (audioStore.downloadFailed[task.episodeID] ?? "下载失败")
            : (videoStore.downloadFailed[task.episodeID] ?? "下载失败")
    }

    private func cancel(_ task: TaskRow) {
        if task.kind == .audiobook {
            audioStore.cancelDownload(episodeID: task.episodeID)
        } else {
            videoStore.cancelDownload(episodeID: task.episodeID)
        }
    }

    private func retry(_ task: TaskRow) {
        if task.kind == .audiobook {
            audioStore.retryDownload(episodeID: task.episodeID)
        } else {
            videoStore.retryDownload(episodeID: task.episodeID)
        }
    }

    private var downloadedBooks: [Audiobook] {
        audioStore.books.filter { $0.episodes.contains { $0.isDownloaded } }
    }

    private var downloadedSeries: [VideoSeries] {
        videoStore.series.filter { $0.episodes.contains { $0.isDownloaded } }
    }

    var body: some View {
        List {
            if !activeTasks.isEmpty {
                Section("下载中 · \(activeTasks.count) 个") {
                    ForEach(activeTasks) { task in
                        HStack(spacing: 10) {
                            Image(systemName: task.kind == .audiobook ? "headphones" : "film")
                                .foregroundStyle(.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(task.ownerTitle)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text(task.episodeTitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    ProgressView(value: progress(for: task))
                                        .progressViewStyle(.linear)
                                    Text("\(Int(progress(for: task) * 100))%")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                if let note = note(for: task) {
                                    Text(note)
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            Button {
                                cancel(task)
                            } label: {
                                Image(systemName: "xmark.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if !failedTasks.isEmpty {
                Section("下载失败") {
                    ForEach(failedTasks) { task in
                        HStack(spacing: 10) {
                            Image(systemName: task.kind == .audiobook ? "headphones" : "film")
                                .foregroundStyle(.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(task.ownerTitle)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text("\(task.episodeTitle) · \(reason(for: task))")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("重试") { retry(task) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if !downloadedBooks.isEmpty {
                Section("已下载 · 有声书") {
                    ForEach(downloadedBooks) { book in
                        NavigationLink {
                            AudiobookPlayerView(bookID: book.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(book.title)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Text("已下载 \(book.episodes.filter { $0.isDownloaded }.count)/\(book.episodes.count) 集 · \(ByteCountFormatter.string(fromByteCount: audioStore.downloadedBytes(bookID: book.id), countStyle: .file))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    }
                }
            }

            if !downloadedSeries.isEmpty {
                Section("已下载 · 视频") {
                    ForEach(downloadedSeries) { item in
                        NavigationLink {
                            VideoPlayerView(seriesID: item.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Text("已下载 \(item.episodes.filter { $0.isDownloaded }.count)/\(item.episodes.count) 集 · \(ByteCountFormatter.string(fromByteCount: videoStore.downloadedBytes(seriesID: item.id), countStyle: .file))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    }
                }
            }

            if activeTasks.isEmpty && failedTasks.isEmpty
                && downloadedBooks.isEmpty && downloadedSeries.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("没有下载任务").font(.headline)
                    Text("在有声书或视频的播放页点“缓存整本”或单集下载，任务就会出现在这里；切后台、锁屏后也会继续下。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 56)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                Text("后台下载：切后台、锁屏后继续下载；下载完成时自动收尾。杀 App 再打开，未完成的任务会恢复或标为失败可重试。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .appThemedList(palette: palette)
        .navigationTitle("下载管理")
        .navigationBarTitleDisplayMode(.inline)
    }
}
