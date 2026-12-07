import SwiftUI
import UniformTypeIdentifiers

/// 本地书（导入）与分组：两种模式共用。
/// - 后端模式：文件上传到服务器，分组走 `reader3/saveBookGroup`。
/// - 本地模式：文件进 `LocalLibrary`，分组只存在本机。
struct LocalBooksView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject private var library = LocalLibrary.shared
    @State private var books: [Book] = []
    @State private var groups: [BookGroup] = []
    @State private var loading = true
    @State private var importing = false
    @State private var showFilePicker = false
    @State private var newGroupName = ""
    @State private var message: String?

    private var localBooks: [Book] {
        // 这一页只负责“导入的本地文件”，书源网络书在书架 / 书籍与分组里。
        books.filter { $0.origin.hasPrefix("local://") }
    }

    private var ungroupedBooks: [Book] {
        let known = Set(groups.map(\.groupId))
        return localBooks.filter { !known.contains($0.group) || $0.group == 0 }
    }

    var body: some View {
        List {
            Section {
                Button {
                    showFilePicker = true
                } label: {
                    Label(importing ? "正在导入…" : "选择文件导入", systemImage: "doc.badge.plus")
                }
                .disabled(importing)
            } footer: {
                Text("支持 TXT / EPUB / DOCX / MOBI / AZW3 / PDF，导入后自动分章。")
            }

            Section {
                if !ungroupedBooks.isEmpty {
                    NavigationLink {
                        LocalBookGroupDetailView(title: "未分组", books: ungroupedBooks)
                    } label: {
                        HStack {
                            Image(systemName: "tray")
                                .foregroundStyle(.secondary)
                            Text("未分组")
                            Spacer()
                            Text("\(ungroupedBooks.count) 本")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(groups) { group in
                    NavigationLink {
                        LocalBookGroupDetailView(
                            title: group.groupName,
                            books: localBooks.filter { $0.group == group.groupId }
                        )
                    } label: {
                        HStack {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text(group.groupName)
                            Spacer()
                            Text("\(localBooks.filter { $0.group == group.groupId }.count) 本")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task { await deleteGroup(group) }
                        } label: {
                            Label("删除分组", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("分组（\(localBooks.count) 本）")
            } footer: {
                Text("点分组查看该组书籍；书籍多时不会再一次性显示全部。")
            }

            Section("新建分组") {
                HStack {
                    TextField("分组名称", text: $newGroupName)
                    Button("新建") {
                        Task { await addGroup() }
                    }
                    .disabled(newGroupName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .navigationTitle("本地书")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $showFilePicker) {
            MultiDocumentPicker { urls in
                showFilePicker = false
                Task {
                    for url in urls {
                        await importBook(url)
                    }
                    await load()
                }
            } onCancel: {
                showFilePicker = false
            }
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
        if session.localMode {
            let snapshot = ShelfBridge.snapshot()
            books = snapshot.books
            groups = snapshot.groups
            loading = false
            return
        }
        guard let client = session.client else {
            loading = false
            return
        }
        loading = true
        do {
            async let shelf = client.bookshelf()
            async let groupList = client.groups()
            books = try await shelf
            let fetched = try await groupList
            groups = ShelfBridge.orderedGroups(
                fetched.filter { $0.groupId != 0 },
                scope: ShelfBridge.orderScope(session: session),
                local: false
            )
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }

    private func importBook(_ url: URL) async {
        importing = true
        if session.localMode {
            do {
                let book = try await library.importFile(url: url)
                message = "《\(book.title)》导入成功，共 \(book.chapters.count) 章"
            } catch {
                message = error.localizedDescription
            }
            importing = false
            return
        }
        guard let client = session.client else {
            importing = false
            return
        }
        do {
            let book = try await client.uploadBook(fileURL: url)
            message = "《\(book.name)》导入成功，共 \(book.totalChapterNum) 章"
            await load()
        } catch {
            message = error.localizedDescription
        }
        importing = false
    }

    private func addGroup() async {
        let name = newGroupName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if session.localMode {
            library.addGroup(name)
            newGroupName = ""
            await load()
            return
        }
        guard let client = session.client else { return }
        do {
            try await client.saveBookGroup(groupId: nil, name: name)
            newGroupName = ""
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func deleteGroup(_ group: BookGroup) async {
        if session.localMode {
            library.deleteGroup(group.groupName)
            LocalSourceShelf.shared.clearGroup(group.groupName)
            await load()
            return
        }
        guard let client = session.client else { return }
        do {
            try await client.deleteBookGroup(groupId: group.groupId)
            let failed = await client.moveBooksToUngrouped(books.filter { $0.group == group.groupId })
            groups.removeAll { $0.groupId == group.groupId }
            await load()
            if failed > 0 {
                message = "分组已删，但 \(failed) 本书没能移回未分组，请稍后重试"
            }
        } catch {
            message = error.localizedDescription
        }
    }
}

struct LocalBookGroupDetailView: View {
    let title: String
    let books: [Book]
    @EnvironmentObject private var session: Session

    var body: some View {
        List {
            if books.isEmpty {
                Text("这个分组还没有书").foregroundStyle(.secondary)
            }
            ForEach(books) { book in
                NavigationLink {
                    destination(for: book)
                } label: {
                    HStack(spacing: 12) {
                        CoverImage(url: coverURL(for: book), name: book.name)
                            .frame(width: 38, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.name).font(.subheadline)
                            Text(book.totalChapterNum > 0 ? "共 \(book.totalChapterNum) 章" : "章节数待同步")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func destination(for book: Book) -> some View {
        if session.localMode, let local = ShelfBridge.localBook(for: book.bookUrl) {
            LocalBookDetailView(book: local)
        } else if session.localMode, let source = ShelfBridge.sourceBook(for: book.bookUrl) {
            LocalSourceBookDetailView(book: source)
        } else {
            BookDetailView(book: book)
        }
    }

    private func coverURL(for book: Book) -> URL? {
        if session.localMode { return ShelfBridge.coverURL(for: book.bookUrl) }
        return session.client?.coverURL(for: book)
    }
}
