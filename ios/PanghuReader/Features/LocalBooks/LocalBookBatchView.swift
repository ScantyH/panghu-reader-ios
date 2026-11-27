import SwiftUI

struct LocalBookBatchView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LocalLibrary.shared

    @State private var selected = Set<String>()
    @State private var showMove = false
    @State private var targetGroup = ""
    @State private var showDelete = false
    @State private var message: String?

    private var books: [LocalBook] { library.books }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("已选 \(selected.count) / \(books.count)")
                        Spacer()
                        Button(selected.count == books.count ? "取消全选" : "全选") {
                            if selected.count == books.count { selected.removeAll() }
                            else { selected = Set(books.map(\.id)) }
                        }
                        .font(.caption)
                    }
                }
                Section("本地书") {
                    ForEach(books) { book in
                        Button {
                            if selected.contains(book.id) { selected.remove(book.id) }
                            else { selected.insert(book.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selected.contains(book.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(book.id) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(book.title).font(.subheadline).lineLimit(1)
                                    Text("\(book.groupName) · \(book.chapters.count) 章")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("批量管理本地书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button("移动到分组") { showMove = true }
                            .disabled(selected.isEmpty)
                        Button("删除", role: .destructive) { showDelete = true }
                            .disabled(selected.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showMove) {
                NavigationStack {
                    Form {
                        Section("目标分组") {
                            TextField("留空为未分组", text: $targetGroup)
                        }
                        if !library.groups.isEmpty {
                            Section("已有分组") {
                                ForEach(library.groups, id: \.self) { group in
                                    Button(group) { targetGroup = group }
                                }
                            }
                        }
                    }
                    .navigationTitle("移动分组")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showMove = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("移动") { moveSelected() }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .confirmationDialog("删除已选的 \(selected.count) 本本地书？", isPresented: $showDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) { deleteSelected() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会删除本地文件、章节和封面，操作不可恢复。")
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

    private func moveSelected() {
        let group = targetGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets = books.filter { selected.contains($0.id) }
        for book in targets {
            library.setGroup(group.isEmpty ? nil : group, for: book)
        }
        selected.removeAll()
        showMove = false
        message = "已移动 \(targets.count) 本"
    }

    private func deleteSelected() {
        let targets = books.filter { selected.contains($0.id) }
        for book in targets {
            library.delete(book)
        }
        selected.removeAll()
        message = "已删除 \(targets.count) 本"
    }
}
