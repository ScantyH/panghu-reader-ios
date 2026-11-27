import SwiftUI

struct LocalSourceTestView: View {
    let source: OfflineSource
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = OfflineSourceStore.shared
    @State private var keyword = "斗罗大陆"
    @State private var searching = false
    @State private var results: [OfflineSearchBook] = []
    @State private var errors: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section("测试关键词") {
                    HStack {
                        TextField("书名/作者", text: $keyword)
                        if searching {
                            Button("停止") {
                                store.cancelSearch()
                                searching = false
                            }
                        } else {
                            Button("搜索") { run() }
                                .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
                Section("结果 \(results.count) 条") {
                    ForEach(results) { book in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.name).font(.subheadline)
                            Text(book.author).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(errors, id: \.self) { error in
                        Text(error).font(.caption2).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("测试 · \(source.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { store.cancelSearch(); dismiss() }
                }
            }
            .onDisappear { store.cancelSearch() }
        }
    }

    private func run() {
        results = []
        errors = []
        searching = true
        store.searchStreaming(
            keyword,
            sourceID: source.bookSourceUrl,
            concurrency: 1,
            onBooks: { books in
                guard searching else { return }
                results.append(contentsOf: books)
            },
            onError: { error in
                guard searching else { return }
                errors.append(error)
            },
            onEnd: { searching = false }
        )
    }
}
