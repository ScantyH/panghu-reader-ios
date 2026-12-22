import SwiftUI
import UniformTypeIdentifiers

/// 本地书仓：导入本机书籍、查看分类并进入阅读。
///
/// 后端登录模式与本地模式共用这一份本机数据，导入、分组、删除都不上传
/// 服务器，也不依赖后端书仓接口。网络书源的搜索/书架是另一条链路，不会
/// 混进这个只管理本地导入文件的页面。
struct LocalBooksView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @State private var books: [Book] = []
    @State private var groups: [BookGroup] = []
    @State private var importing = false
    @State private var showFilePicker = false
    @State private var newGroupName = ""
    @State private var message: String?

    private var localBooks: [Book] {
        // 这一页只负责“导入的本地文件”，书源网络书在书架 / 书籍与分组里。
        books.filter { $0.bookUrl.hasPrefix(ShelfBridge.prefix) && $0.origin.hasPrefix("local://") }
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
                Text("支持 TXT / EPUB / DOCX / MOBI / AZW3 / PDF。文件解析后只保存在这台设备，导入完成即可在任意阅读模式打开。")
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
        .navigationTitle("本地书仓")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onChange(of: library.books) { _, _ in
            Task { await load() }
        }
        .onChange(of: library.groups) { _, _ in
            Task { await load() }
        }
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
        let snapshot = ShelfBridge.snapshot()
        books = snapshot.books
        groups = snapshot.groups
    }

    private func importBook(_ url: URL) async {
        importing = true
        do {
            let book = try await library.importFile(url: url)
            message = "《\(book.title)》已导入本地书仓，共 \(book.chapters.count) 章"
            await load()
        } catch {
            message = error.localizedDescription
        }
        importing = false
    }

    private func addGroup() async {
        let name = newGroupName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        library.addGroup(name)
        newGroupName = ""
        await load()
    }

    private func deleteGroup(_ group: BookGroup) async {
        library.deleteGroup(group.groupName)
        // 分类也服务于本地模式书架里的网络书，删除后一并回到未分组。
        LocalSourceShelf.shared.clearGroup(group.groupName)
        await load()
    }
}

struct LocalBookGroupDetailView: View {
    let title: String
    let books: [Book]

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
        if let local = ShelfBridge.localBook(for: book.bookUrl) {
            LocalBookDetailView(book: local)
        } else {
            BookDetailView(book: book)
        }
    }

    private func coverURL(for book: Book) -> URL? {
        return ShelfBridge.coverURL(for: book.bookUrl)
    }
}
