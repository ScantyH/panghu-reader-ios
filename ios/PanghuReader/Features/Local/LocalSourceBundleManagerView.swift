import SwiftUI

/// 本地模式的批次管理：重命名、合并、删除单个批次或全部批次。
/// 与后端“书源批次管理”对齐。
struct LocalSourceBundleManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = LocalSourcesStore.shared
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    @State private var renaming: LocalSourceFile?
    @State private var renameText = ""
    @State private var deleting: LocalSourceFile?
    @State private var showDeleteAll = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.files.isEmpty {
                        Text("还没有批次").foregroundStyle(.secondary)
                    }
                    ForEach(store.files) { file in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(file.name).font(.subheadline).lineLimit(1)
                                Text("\(file.count) 条书源").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Menu {
                                Button {
                                    renaming = file
                                    renameText = file.name
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                Menu("合并到批次") {
                                    let others = store.files.filter { $0.id != file.id }
                                    if others.isEmpty {
                                        Text("没有可合并的批次")
                                    }
                                    ForEach(others) { other in
                                        Button(other.name) {
                                            store.merge([file], into: other)
                                            finish("已把「\(file.name)」合并进「\(other.name)」")
                                        }
                                    }
                                }
                                Button(role: .destructive) {
                                    deleting = file
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                        }
                    }
                } header: {
                    Text("批次")
                } footer: {
                    Text("批次 = 一次导入的书源文件；合并后按 bookSourceUrl 去重。")
                }

                Section {
                    Button(role: .destructive) {
                        showDeleteAll = true
                    } label: {
                        Label("删除全部批次", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("批次管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("重命名批次", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("批次名称", text: $renameText)
                Button("保存") {
                    if let file = renaming {
                        store.renameFile(id: file.id, to: renameText.trimmingCharacters(in: .whitespacesAndNewlines))
                        finish("已重命名")
                    }
                    renaming = nil
                }
                Button("取消", role: .cancel) { renaming = nil }
            }
            .confirmationDialog("删除批次？", isPresented: Binding(
                get: { deleting != nil },
                set: { if !$0 { deleting = nil } }
            ), titleVisibility: .visible) {
                Button("删除批次，书源一起移除", role: .destructive) {
                    if let file = deleting {
                        removeFiles([file])
                    }
                    deleting = nil
                }
                Button("取消", role: .cancel) { deleting = nil }
            }
            .confirmationDialog("删除全部批次？", isPresented: $showDeleteAll, titleVisibility: .visible) {
                Button("全部删除", role: .destructive) {
                    removeFiles(store.files)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会删除本机全部书源文件和书架里的对应网络书，操作不可恢复。")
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

    private func removeFiles(_ files: [LocalSourceFile]) {
        let ids = sourceStore.sources.filter { source in
            files.contains { $0.id == source.fileID }
        }.map(\.id)
        for file in files { store.delete(file) }
        for id in ids { LocalSourceShelf.shared.removeBooks(ofSource: id) }
        sourceStore.reload()
        message = "已删除 \(files.count) 个批次"
    }

    private func finish(_ text: String) {
        sourceStore.reload()
        message = text
    }
}
