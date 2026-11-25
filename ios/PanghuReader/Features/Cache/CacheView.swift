import SwiftUI

struct CacheView: View {
    @EnvironmentObject private var session: Session
    @State private var books: [CacheBook] = []
    @State private var loading = true
    @State private var busy: String?
    @State private var message: String?
    @State private var confirmingClearAll = false

    var body: some View {
        Group {
            if loading && books.isEmpty {
                ProgressView()
            } else if books.isEmpty {
                EmptyStateView(icon: "internaldrive", title: "书架还是空的", message: "先加入书籍，再来缓存章节。")
            } else {
                List {
                    Section {
                        ForEach(books) { book in
                            row(book)
                        }
                    } footer: {
                        Text("清除本书缓存会同时清掉服务器上的章节缓存和本机离线副本。")
                    }

                    Section {
                        Button(role: .destructive) {
                            confirmingClearAll = true
                        } label: {
                            Label("清除所有阅读缓存", systemImage: "trash")
                        }
                        .disabled(busy != nil)
                    } footer: {
                        Text("清空所有书籍在服务器上的章节缓存，并删除本机全部离线正文。")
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
        .confirmationDialog("清除所有阅读缓存？", isPresented: $confirmingClearAll, titleVisibility: .visible) {
            Button("清除全部", role: .destructive) {
                Task { await clearAll() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清除服务器上所有书籍的章节缓存，并删除本机全部离线正文。")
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
            ReaderCache.clear(bookUrl: book.bookUrl)
            await load()
            message = "已清除《\(book.name)》的缓存"
        } catch {
            message = error.localizedDescription
        }
    }

    private func clearAll() async {
        guard let client = session.client else {
            ReaderCache.clear()
            message = "已清除本机阅读缓存"
            return
        }
        busy = "正在清除所有阅读缓存…"
        var cleared = 0
        var failed = 0
        for book in books {
            do {
                try await client.clearBookCache(bookUrl: book.bookUrl)
                cleared += 1
            } catch {
                failed += 1
            }
        }
        ReaderCache.clear()
        await load()
        busy = nil
        message = failed == 0
            ? "已清除 \(cleared) 本书的阅读缓存"
            : "已清除 \(cleared) 本，\(failed) 本失败，可稍后重试"
    }
}
