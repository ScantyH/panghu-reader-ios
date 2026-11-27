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

    private var importTypes: [UTType] {
        var types: [UTType] = [.plainText, .pdf]
        for ext in ["epub", "docx", "mobi", "azw3", "azw"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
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

            Section("本地书") {
                if localBooks.isEmpty {
                    Text("还没有导入本地书").foregroundStyle(.secondary)
                }
                ForEach(localBooks) { book in
                    NavigationLink {
                        BookDetailView(book: book)
                    } label: {
                        HStack(spacing: 12) {
                            CoverImage(url: session.client?.coverURL(for: book), name: book.name)
                                .frame(width: 38, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(book.name).font(.subheadline)
                                Text("\(groupNames[book.group] ?? "未分组") · 共 \(book.totalChapterNum) 章")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task { await remove(book) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }

            Section("分组") {
                ForEach(groups) { group in
                    HStack {
                        Text(group.groupName)
                        Spacer()
                        Text("\(books.filter { $0.group == group.groupId }.count) 本")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task { await deleteGroup(group) }
                        } label: {
                            Label("删除分组", systemImage: "trash")
                        }
                    }
                }
                HStack {
                    TextField("新分组名称", text: $newGroupName)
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
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: importTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    await importBook(url)
                }
            case .failure(let error):
                message = error.localizedDescription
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

    private func remove(_ book: Book) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteBooks([book])
            books.removeAll { $0.bookUrl == book.bookUrl }
        } catch {
            message = error.localizedDescription
        }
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
        } catch {
            message = error.localizedDescription
        }
    }
}
