import SwiftUI

struct CacheView: View {
    @EnvironmentObject private var session: Session
    @State private var books: [CacheBook] = []
    @State private var loading = true
    @State private var busy: String?
    @State private var message: String?

    var body: some View {
        Group {
            if loading && books.isEmpty {
                ProgressView()
            } else if books.isEmpty {
                EmptyStateView(icon: "internaldrive", title: "书架还是空的", message: "先加入书籍，再来缓存章节。")
            } else {
                List {
                    ForEach(books) { book in
                        row(book)
                    }
                }
                .listStyle(.insetGrouped)
                .overlay {
                    if let busy {
                        VStack(spacing: 8) {
                            ProgressView()
                            Text(busy).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(18)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }
        }
        .navigationTitle("缓存管理")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func row(_ book: CacheBook) -> some View {
        HStack(spacing: 12) {
            CoverImage(url: coverURL(book), name: book.name)
                .frame(width: 42, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(book.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Text("已缓存 \(book.cachedChapterCount) / \(book.totalChapterNum) 章")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("缓存 20 章") { Task { await cache(book, count: 20) } }
                Button("缓存 50 章") { Task { await cache(book, count: 50) } }
                Divider()
                Button("清除缓存", role: .destructive) { Task { await clear(book) } }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.vertical, 2)
    }

    private func coverURL(_ book: CacheBook) -> URL? {
        guard let client = session.client else { return nil }
        if !book.customCoverUrl.isEmpty {
            if book.customCoverUrl.hasPrefix("http") { return URL(string: book.customCoverUrl) }
            return URL(string: book.customCoverUrl, relativeTo: client.baseURL)?.absoluteURL
        }
        guard !book.coverUrl.isEmpty else { return nil }
        return client.coverProxyURL(path: book.coverUrl)
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        books = (try? await client.cachedBooks()) ?? []
        loading = false
    }

    private func cache(_ book: CacheBook, count: Int) async {
        guard let client = session.client else { return }
        busy = "缓存《\(book.name)》前 \(count) 章…"
        do {
            try await client.cacheBook(bookUrl: book.bookUrl, count: count)
            await load()
            message = "《\(book.name)》缓存完成"
        } catch {
            message = error.localizedDescription
        }
        busy = nil
    }

    private func clear(_ book: CacheBook) async {
        guard let client = session.client else { return }
        do {
            try await client.clearBookCache(bookUrl: book.bookUrl)
            await load()
            message = "已清除《\(book.name)》的缓存"
        } catch {
            message = error.localizedDescription
        }
    }
}
