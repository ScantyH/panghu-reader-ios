import SwiftUI

struct SourceGroupManagerView: View {
    @Environment(\.dismiss) private var dismiss
    let groups: [String]
    let count: (String) -> Int
    let onRename: (String, String) async -> Void
    let onDelete: (String) async -> Void

    @State private var renameTarget: String?
    @State private var renameText = ""
    @State private var deleteTarget: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            List {
                if groups.isEmpty {
                    Text("还没有自定义分组").foregroundStyle(.secondary)
                }
                ForEach(groups, id: \.self) { group in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group).font(.subheadline)
                            Text("\(count(group)) 个书源")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("重命名") {
                            renameTarget = group
                            renameText = group
                        }
                        .font(.caption)
                        Button("删除", role: .destructive) {
                            deleteTarget = group
                        }
                        .font(.caption)
                    }
                }
            }
            .navigationTitle("分组管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("重命名分组", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("分组名称", text: $renameText)
                Button("保存") {
                    guard let old = renameTarget else { return }
                    let new = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !new.isEmpty, new != old else {
                        renameTarget = nil
                        return
                    }
                    busy = true
                    Task {
                        await onRename(old, new)
                        busy = false
                        renameTarget = nil
                    }
                }
                Button("取消", role: .cancel) { renameTarget = nil }
            }
            .confirmationDialog("删除分组「\(deleteTarget ?? "")」？", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ), titleVisibility: .visible) {
                Button("删除分组，书源移到未分组", role: .destructive) {
                    guard let group = deleteTarget else { return }
                    busy = true
                    Task {
                        await onDelete(group)
                        busy = false
                        deleteTarget = nil
                    }
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("只删除分组名称，不会删除书源。")
            }
            .overlay {
                if busy {
                    ProgressView().padding(18)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }
}
