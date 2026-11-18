import SwiftUI
import UniformTypeIdentifiers

struct WarehouseView: View {
    @EnvironmentObject private var session: Session
    @State private var path = ""
    @State private var listing: WarehouseListing?
    @State private var loading = true
    @State private var message: String?
    @State private var showFilePicker = false
    @State private var showMkdir = false
    @State private var newName = ""

    private var title: String {
        guard let last = path.split(separator: "/").last else { return "书仓" }
        return String(last)
    }

    private var importTypes: [UTType] {
        var types: [UTType] = [.plainText, .pdf]
        for ext in ["epub", "docx", "mobi", "azw3", "azw"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }

    var body: some View {
        Group {
            if loading && listing == nil {
                ProgressView()
            } else if let listing {
                content(listing)
            } else {
                EmptyStateView(icon: "books.vertical", title: "书仓打不开", message: "下拉刷新或检查网络。")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        showFilePicker = true
                    } label: {
                        Label("上传文件到当前目录", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        newName = ""
                        showMkdir = true
                    } label: {
                        Label("新建分类", systemImage: "folder.badge.plus")
                    }
                    Button {
                        Task { await load() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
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
                    await upload(url)
                }
            case .failure(let error):
                message = error.localizedDescription
            }
        }
        .sheet(isPresented: $showMkdir) {
            NavigationStack {
                Form {
                    TextField("分类名称", text: $newName)
                }
                .navigationTitle("新建分类")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showMkdir = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建") { Task { await mkdir() } }
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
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

    private func content(_ listing: WarehouseListing) -> some View {
        List {
            if !path.isEmpty {
                Button {
                    path = ""
                    Task { await load() }
                } label: {
                    Label("返回根目录", systemImage: "chevron.up")
                }
            }

            Section("分类") {
                if listing.categories.isEmpty {
                    Text("还没有分类").foregroundStyle(.secondary)
                }
                ForEach(listing.categories) { category in
                    Button {
                        path = category.path
                        Task { await load() }
                    } label: {
                        HStack {
                            Label(category.name, systemImage: "folder")
                            Spacer()
                            Text("\(category.bookCount) 本")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task { await delete(category.path) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }

            Section("文件") {
                if listing.files.isEmpty {
                    Text("这个目录里还没有书").foregroundStyle(.secondary)
                }
                ForEach(listing.files) { file in
                    HStack {
                        Label(file.name, systemImage: "doc.text")
                            .lineLimit(1)
                        Spacer()
                        Button("导入") {
                            Task { await importFile(file) }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task { await delete(file.path) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        do {
            listing = try await client.warehouse(path: path)
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }

    private func upload(_ url: URL) async {
        guard let client = session.client else { return }
        do {
            let name = try await client.warehouseUpload(path: path, fileURL: url)
            message = "已上传 \(name)"
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func importFile(_ file: WarehouseFile) async {
        guard let client = session.client else { return }
        do {
            let book = try await client.warehouseImport(path: file.path)
            message = "已导入《\(book.name)》，共 \(book.totalChapterNum) 章"
        } catch {
            message = error.localizedDescription
        }
    }

    private func mkdir() async {
        guard let client = session.client else { return }
        let name = newName.trimmingCharacters(in: .whitespaces)
        do {
            try await client.warehouseMkdir(path: path, name: name)
            showMkdir = false
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func delete(_ target: String) async {
        guard let client = session.client else { return }
        do {
            try await client.warehouseDelete(path: target)
            await load()
        } catch {
            message = error.localizedDescription
        }
    }
}
