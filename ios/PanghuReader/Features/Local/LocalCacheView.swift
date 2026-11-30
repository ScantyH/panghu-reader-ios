import SwiftUI

/// 本地模式章节缓存：离线书源抓过的章节会落 ReaderCache，可在这里查看和清理。
struct LocalCacheView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @State private var counts: [String: Int] = [:]
    @State private var totalBytes: Int64 = 0

    private var grouped: [(String, [(key: String, count: Int, title: String)])] {
        var buckets: [String: [(String, Int, String)]] = [:]
        for (key, count) in counts where count > 0 {
            let book = library.books.first { $0.id == key }
            let group = book?.groupName ?? "未分组"
            buckets[group, default: []].append((key, count, book?.title ?? key))
        }
        return buckets.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value.sorted { $0.2.localizedStandardCompare($1.2) == .orderedAscending }) }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("缓存章节", value: "\(counts.values.reduce(0, +)) 章")
                LabeledContent("缓存大小", value: format(totalBytes))
                LabeledContent("缓存书", value: "\(counts.count) 本")
            } footer: {
                Text("只统计离线书源抓取后落盘的正文缓存；本地导入的 TXT/EPUB 等是用户数据，不在这里清空。")
            }

            ForEach(grouped, id: \.0) { group, items in
                Section("\(group)（\(items.count) 本）") {
                    ForEach(items, id: \.key) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.subheadline).lineLimit(1)
                            Text("\(item.count) 章")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                ReaderCache.clear(bookUrl: item.key)
                                reload()
                            } label: {
                                Label("清除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("章节缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { reload() }
        .refreshable { reload() }
    }

    private func reload() {
        counts = ReaderCache.chapterCounts()
        totalBytes = ReaderCache.readerBytes()
    }

    private func cacheLabel(for bookUrl: String) -> String {
        guard let count = counts[bookUrl], count > 0 else { return bookUrl }
        for index in 0..<count {
            if let title = ReaderCache.loadChapter(bookUrl: bookUrl, index: index)?.title,
               !title.isEmpty {
                return title
            }
        }
        return bookUrl
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
