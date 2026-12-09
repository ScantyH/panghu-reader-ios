import SwiftUI
import UniformTypeIdentifiers

/// 视频列表：每部的观看进度、集数；点一部进播放页。
struct VideoListView: View {
    @ObservedObject private var store = VideoStore.shared
    @ObservedObject private var player = VideoPlayer.shared
    @Environment(\.appPalette) private var palette
    @State private var showImporter = false
    @State private var importing = false
    @State private var importMessage: String?

    var body: some View {
        List {
            if store.series.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "film")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("还没有视频").font(.headline)
                    Text("导入手机里的视频文件（MP4 / MOV / MKV 等），按文件分成集，就能接着看。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("导入视频文件") { showImporter = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 56)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(store.series) { item in
                    NavigationLink {
                        VideoPlayerView(seriesID: item.id)
                    } label: {
                        VideoRow(item: item, isPlaying: player.currentSeries?.id == item.id && player.isPlaying)
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet {
                        let item = store.series[index]
                        if player.currentSeries?.id == item.id { player.stop() }
                        store.deleteSeries(id: item.id)
                    }
                }
                .listRowBackground(palette.cardFill)
            }
            if let importMessage {
                Text(importMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .appThemedList(palette: palette)
        .navigationTitle("视频")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showImporter = true
                } label: {
                    Label("导入", systemImage: "plus")
                }
                .disabled(importing)
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            // 不用 UTType.movie：它不一定含 mkv/flv/wmv；按扩展名列最全。
            allowedContentTypes: VideoStore.videoExtensions.compactMap { UTType(filenameExtension: $0) },
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                importing = true
                Task {
                    let item = await store.importVideoFiles(urls)
                    importing = false
                    importMessage = item.map { "已导入《\($0.title)》，共 \($0.episodes.count) 集" }
                        ?? "没有可导入的视频文件"
                }
            case .failure(let error):
                importMessage = "导入失败：\(error.localizedDescription)"
            }
        }
    }
}

private struct VideoRow: View {
    let item: VideoSeries
    let isPlaying: Bool
    @Environment(\.appPalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.cardFill)
                    .frame(width: 48, height: 48)
                if let url = URL(string: item.coverURL), !item.coverURL.isEmpty {
                    CoverImage(url: url, name: item.title)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Image(systemName: "film")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.headline)
                        .lineLimit(1)
                    if isPlaying {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Text("\(item.author.isEmpty ? "未知作者" : item.author) · 共 \(item.episodes.count) 集")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    ReadingProgressBar(value: item.progressFraction)
                    Text(item.progressText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
