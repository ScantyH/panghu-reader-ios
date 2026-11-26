import SwiftUI

/// 服务端正文缓存：和本机章节缓存分开管理。
struct ServerCacheView: View {
    @EnvironmentObject private var session: Session
    @State private var books: [ServerCacheBook] = []
    @State private var loading = true
    @State private var error: String?
    @State private var busy = false
    @State private var message: String?

    private var total: Int { books.reduce(0) { $0 + $1.cachedChapterCount } }

    var body: some View {
        Group {
            if loading && books.isEmpty {
                ProgressView()
            } else if let error, books.isEmpty {
                ErrorState(message: error) { Task { await load() } }
            } else if books.isEmpty {
                EmptyStateView(icon: "externaldrive", title: "书架还是空的", message: "加入书籍并缓存章节后，这里会显示服务端缓存。")
            } else {
                List {
                    Section {
                        LabeledContent("已缓存章节", value: "\(total) 章")
                        LabeledContent("书籍", value: "\(books.count) 本")
                    } footer: {
                        Text("这是后端保存的正文缓存；本机缓存请在「章节缓存」里管理。")
                    }

                    Section("书籍") {
                        ForEach(books) { book in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(book.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text("已缓存 \(book.cachedChapterCount) / \(book.totalChapterNum) 章")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("清除", role: .destructive) {
                                    Task { await clear(book) }
                                }
                                .font(.caption)
                                .disabled(busy || book.cachedChapterCount == 0)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("服务端缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .overlay {
            if busy { ProgressView().padding(18).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14)) }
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

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        do {
            books = try await client.shelfCacheInfo()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func clear(_ book: ServerCacheBook) async {
        guard let client = session.client else { return }
        busy = true
        do {
            try await client.deleteBookCache(bookUrl: book.bookUrl)
            await load()
            message = "已清除《\(book.name)》的服务端缓存"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }
}
