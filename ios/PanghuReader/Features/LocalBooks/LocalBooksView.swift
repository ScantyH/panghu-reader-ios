import SwiftUI
import UniformTypeIdentifiers

struct LocalBooksView: View {
    @EnvironmentObject private var session: Session
    @State private var books: [Book] = []
    @State private var groups: [BookGroup] = []
    @State private var loading = true
    @State private var importing = false
    @State private var showFilePicker = false
    @State private var newGroupName = ""
    @State private var message: String?
    @State private var showBatch = false

    private var localBooks: [Book] {
        books.filter { $0.origin.hasPrefix("local://") }
    }

    private var groupNames: [Int: String] {
        Dictionary(uniqueKeysWithValues: groups.map { ($0.groupId, $0.groupName) })
    }

    private var ungroupedBooks: [Book] {
        let known = Set(groups.map(\.groupId))
        return localBooks.filter { !known.contains($0.group) }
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
        .navigationTitle("本地书与分组")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showBatch = true
                } label: {
                    Image(systemName: "checklist")
                }
            }
        }
        .sheet(isPresented: $showBatch) {
            LocalBookBatchView()
        }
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
        guard let client = session.client else { return }
        loading = true
        do {
            async let shelf = client.bookshelf()
            async let groupList = client.groups()
            books = try await shelf
            groups = try await groupList
            groups = groups.filter { $0.groupId != 0 }
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }

    private func importBook(_ url: URL) async {
        guard let client = session.client else { return }
        importing = true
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
        guard let client = session.client else { return }
        let name = newGroupName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        do {
            try await client.saveBookGroup(groupId: nil, name: name)
            newGroupName = ""
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func deleteGroup(_ group: BookGroup) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteBookGroup(groupId: group.groupId)
            groups.removeAll { $0.groupId == group.groupId }
            await load()
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct LocalBookGroupDetailView: View {
    let title: String
    let books: [Book]
    @EnvironmentObject private var session: Session

    var body: some View {
        List {
            if books.isEmpty {
                Text("这个分组还没有本地书").foregroundStyle(.secondary)
            }
            ForEach(books) { book in
                NavigationLink {
                    BookDetailView(book: book)
                } label: {
                    HStack(spacing: 12) {
                        CoverImage(url: session.client?.coverURL(for: book), name: book.name)
                            .frame(width: 38, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.name).font(.subheadline)
                            Text("共 \(book.totalChapterNum) 章")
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
}
