import SwiftUI

/// 本地模式章节缓存：离线书源抓过的章节会落 ReaderCache，可在这里查看和清理。
struct LocalCacheView: View {
    @State private var counts: [String: Int] = [:]
    @State private var totalBytes: Int64 = 0
    @State private var confirmingClearAll = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                LabeledContent("缓存章节", value: "\(counts.values.reduce(0, +)) 章")
                LabeledContent("缓存大小", value: format(totalBytes))
                LabeledContent("缓存书", value: "\(counts.count) 本")
            } footer: {
                Text("只统计离线书源抓取后落盘的正文缓存；本地导入的 TXT/EPUB 等是用户数据，不在这里清空。")
            }

            Section("已缓存的书") {
                if counts.isEmpty {
                    Text("还没有缓存章节").foregroundStyle(.secondary)
                }
                ForEach(counts.keys.sorted(), id: \.self) { key in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(cacheLabel(for: key))
                            .font(.subheadline)
                            .lineLimit(1)
                        Text("\(counts[key] ?? 0) 章")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            ReaderCache.clear(bookUrl: key)
                            reload()
                        } label: {
                            Label("清除", systemImage: "trash")
                        }
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    confirmingClearAll = true
                } label: {
                    Label("清除所有阅读缓存", systemImage: "trash")
                }
                .disabled(counts.isEmpty)
            }
        }
        .navigationTitle("章节缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { reload() }
        .refreshable { reload() }
        .confirmationDialog("清除所有阅读缓存？", isPresented: $confirmingClearAll, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                ReaderCache.clear()
                reload()
                message = "已清除阅读缓存"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只清除离线书源正文缓存，本地导入的书不会删除。")
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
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
