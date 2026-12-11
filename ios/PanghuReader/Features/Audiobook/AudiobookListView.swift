import SwiftUI
import UniformTypeIdentifiers

/// 有声书书架：每本的听书进度、集数、已下载集数；点一本进播放页。
struct AudiobookListView: View {
    @ObservedObject private var store = AudiobookStore.shared
    @ObservedObject private var player = AudiobookPlayer.shared
    @Environment(\.appPalette) private var palette
    @State private var showImporter = false
    @State private var importing = false
    @State private var importMessage: String?

    var body: some View {
        List {
            if store.books.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "headphones")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("还没有有声书").font(.headline)
                    Text("导入手机里的音频文件（MP3 / M4A / FLAC 等），按文件分成集，就能接着听。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("导入音频文件") { showImporter = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 56)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(store.books) { book in
                    NavigationLink {
                        AudiobookPlayerView(bookID: book.id)
                    } label: {
                        // 六期 bookRow 区域（有声书行）：无自定义文档时
                        // fallback 原生行不变。
                        LayoutAreaHost(
                            area: .bookRow,
                            slots: [
                                LayoutSlot("card") {
                                    AudiobookRow(book: book, isPlaying: player.currentBook?.id == book.id && player.isPlaying)
                                },
                                LayoutSlot("title") {
                                    Text(book.title).font(.headline).lineLimit(1)
                                },
                                LayoutSlot("author") {
                                    Text(book.author.isEmpty ? "未知作者" : book.author)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                },
                                LayoutSlot("progress") {
                                    ReadingProgressBar(value: book.progressFraction)
                                },
                            ],
                            context: audioRowContext(book)
                        ) {
                            AudiobookRow(book: book, isPlaying: player.currentBook?.id == book.id && player.isPlaying)
                        }
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet {
                        let book = store.books[index]
                        if player.currentBook?.id == book.id { player.stop() }
                        store.deleteBook(id: book.id)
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
        .navigationTitle("有声书")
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
            allowedContentTypes: [UTType.audio],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                importing = true
                Task {
                    let book = await store.importAudioFiles(urls)
                    importing = false
                    importMessage = book.map { "已导入《\($0.title)》，共 \($0.episodes.count) 集" }
                        ?? "没有可导入的音频文件"
                }
            case .failure(let error):
                importMessage = "导入失败：\(error.localizedDescription)"
            }
        }
    }
    private func audioRowContext(_ book: Audiobook) -> LayoutContext {
        var context = LayoutContext(area: .bookRow)
        context.book = [
            "name": .string(book.title),
            "author": .string(book.author),
            "coverUrl": .string(book.coverURL),
            "episodeCount": .number(Double(book.episodes.count)),
        ]
        return context
    }
}

private struct AudiobookRow: View {
    let book: Audiobook
    let isPlaying: Bool
    @Environment(\.appPalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.cardFill)
                    .frame(width: 48, height: 48)
                if let url = URL(string: book.coverURL), !book.coverURL.isEmpty {
                    CoverImage(url: url, name: book.title)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Image(systemName: "headphones")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(book.title)
                        .font(.headline)
                        .lineLimit(1)
                    if isPlaying {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(Color.primary)
                    }
                }
                Text("\(book.author.isEmpty ? "未知作者" : book.author) · 共 \(book.episodes.count) 集 · 已下载 \(book.episodes.filter { $0.isDownloaded }.count) 集")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // 六期 列表行标记：加密/字幕/音色/评论配置。
                bookMarkers(book)
                HStack(spacing: 6) {
                    ReadingProgressBar(value: book.progressFraction)
                    Text(book.progressText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func bookMarkers(_ book: Audiobook) -> some View {
        let hasEncrypted = book.episodes.contains { $0.needsAudioDecrypt }
        let hasSubtitles = book.episodes.contains { $0.hasSubtitleSource }
        let hasVoices = !(book.audioVoices ?? []).isEmpty
            || book.episodes.contains { !($0.audioVoices ?? []).isEmpty }
        let hasComments = !(book.commentBookUrl ?? "").isEmpty
            || book.episodes.contains { $0.commentContext != nil }
        if hasEncrypted || hasSubtitles || hasVoices || hasComments {
            HStack(spacing: 8) {
                if hasEncrypted {
                    Label("加密", systemImage: "lock.fill")
                }
                if hasSubtitles {
                    Label("字幕", systemImage: "captions.bubble")
                }
                if hasVoices {
                    Label(book.selectedVoiceName.map { "音色：\($0)" } ?? "音色",
                          systemImage: "person.wave.2")
                }
                if hasComments {
                    Label("评论", systemImage: "text.bubble")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}
