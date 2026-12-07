import SwiftUI

/// 本地模式的书架分组页：先看分组与数量，点进去才显示该组书籍。
struct LocalBookGroupsView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @State private var newGroupName = ""
    @State private var importing = false
    @State private var message: String?

    private var groups: [String] { library.groups }

    private var ungrouped: [LocalBook] {
        library.books.filter { ($0.group ?? "").isEmpty }
    }

    var body: some View {
        List {
            Section {
                Button {
                    importing = true
                } label: {
                    Label("导入本地书", systemImage: "doc.badge.plus")
                }
            } footer: {
                Text("支持 TXT / EPUB / DOCX / PDF / MOBI / AZW3；导入后自动按章节识别。")
            }

            Section {
                ForEach(groups, id: \.self) { group in
                    NavigationLink {
                        LocalGroupBookList(title: group, books: library.books.filter { $0.group == group })
                    } label: {
                        HStack {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(group)
                            Spacer()
                            Text("\(library.books.filter { $0.group == group }.count) 本")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !ungrouped.isEmpty {
                    NavigationLink {
                        LocalGroupBookList(title: "未分组", books: ungrouped)
                    } label: {
                        HStack {
                            Image(systemName: "tray").foregroundStyle(.secondary)
                            Text("未分组")
                            Spacer()
                            Text("\(ungrouped.count) 本")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("分组（\(library.books.count) 本）")
            } footer: {
                Text("先显示分组，书籍多时不会一次性全部加载。")
            }

            Section("新建分组") {
                HStack {
                    TextField("分组名称", text: $newGroupName)
                    Button("新建") {
                        library.addGroup(newGroupName)
                        newGroupName = ""
                    }
                    .disabled(newGroupName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .navigationTitle("本地书与分组")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $importing) {
            MultiDocumentPicker { urls in
                importing = false
                Task { @MainActor in
                    var ok = 0
                    var failed: [String] = []
                    for url in urls {
                        do {
                            _ = try await library.importFile(url: url)
                            ok += 1
                        } catch {
                            failed.append(url.lastPathComponent)
                        }
                    }
                    message = failed.isEmpty ? "已导入 \(ok) 本" : "已导入 \(ok) 本，失败 \(failed.count) 个"
                }
            } onCancel: {
                importing = false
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
}

private struct LocalGroupBookList: View {
    let title: String
    let books: [LocalBook]

    var body: some View {
        List {
            if books.isEmpty {
                Text("这个分组还没有书").foregroundStyle(.secondary)
            }
            ForEach(books) { book in
                NavigationLink {
                    LocalBookDetailView(book: book)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(book.title).font(.subheadline)
                        Text("\(book.chapters.count) 章")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
