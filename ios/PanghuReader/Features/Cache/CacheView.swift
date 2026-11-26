import SwiftUI

/// 本机章节缓存管理。
/// 只管理这台设备上的离线正文，和服务器缓存、阅读进度完全独立：
/// 这里不读取、不清除任何后端缓存。
struct CacheView: View {
    @EnvironmentObject private var session: Session
    @State private var books: [Book] = []
    @State private var counts: [String: Int] = [:]
    @State private var loading = true
    @State private var busy: String?
    @State private var message: String?
    @State private var confirmingClearAll = false

    private var totalCached: Int { counts.values.reduce(0, +) }

    var body: some View {
        Group {
            if loading && books.isEmpty {
                ProgressView()
            } else if books.isEmpty {
                EmptyStateView(icon: "internaldrive", title: "书架还是空的", message: "先加入书籍，再在阅读界面的三点菜单里缓存后 20 章。")
            } else {
                List {
                    Section {
                        ForEach(books) { book in
                            row(book)
                        }
                    } header: {
                        Text("本机缓存 \(totalCached) 章")
                    } footer: {
                        Text("这里只统计本机离线正文；服务器缓存和阅读进度不在此列，也不会被清除。")
                    }

                    Section {
                        Button(role: .destructive) {
                            confirmingClearAll = true
                        } label: {
                            Label("清除所有本机缓存", systemImage: "trash")
                        }
                        .disabled(busy != nil || totalCached == 0)
                    } footer: {
                        Text("删除本机全部离线正文，不影响服务器数据和阅读进度。")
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
        .navigationTitle("章节缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("清除所有本机缓存？", isPresented: $confirmingClearAll, titleVisibility: .visible) {
            Button("清除全部", role: .destructive) {
                Task { await clearAll() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除本机离线正文，服务器缓存和阅读进度保持不变。")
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

    private func row(_ book: Book) -> some View {
        let cached = counts[book.bookUrl] ?? 0
        return HStack(spacing: 12) {
            CoverImage(url: session.client?.coverURL(for: book), name: book.name)
                .frame(width: 42, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(book.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Text("本机已缓存 \(cached) / \(book.totalChapterNum) 章")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("缓存后 20 章") { Task { await cache(book, count: 20) } }
                Button("缓存后 50 章") { Task { await cache(book, count: 50) } }
                Divider()
                Button("清除本书缓存", role: .destructive) { Task { await clear(book) } }
                    .disabled(cached == 0)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        books = (try? await client.bookshelf()) ?? []
        counts = ReaderCache.chapterCounts()
        loading = false
    }

    /// 只把章节下载到本机，不调用后端的缓存接口。
    private func cache(_ book: Book, count: Int) async {
        guard let client = session.client else { return }
        let total = max(book.totalChapterNum, 1)
        let start = min(max(0, book.durChapterIndex), total - 1)
        let end = min(total, start + count)
        guard end > start else { return }
        busy = "缓存《\(book.name)》后 \(end - start) 章…"
        var done = 0
        for index in start..<end {
            if ReaderCache.loadChapter(bookUrl: book.bookUrl, index: index) != nil {
                done += 1
                continue
            }
            do {
                let text = try await client.content(book: book, index: index)
                ReaderCache.saveChapter(bookUrl: book.bookUrl, index: index, title: "", text: text)
                done += 1
            } catch {
                busy = nil
                counts = ReaderCache.chapterCounts()
                message = "缓存中断：\(error.localizedDescription)（已完成 \(done) 章）"
                return
            }
        }
        counts = ReaderCache.chapterCounts()
        busy = nil
        message = "已缓存 \(done) 章到本机"
    }

    private func clear(_ book: Book) async {
        ReaderCache.clear(bookUrl: book.bookUrl)
        counts = ReaderCache.chapterCounts()
        message = "已清除《\(book.name)》的本机缓存"
    }

    private func clearAll() async {
        ReaderCache.clear()
        counts = [:]
        message = "已清除本机全部阅读缓存"
    }
}
