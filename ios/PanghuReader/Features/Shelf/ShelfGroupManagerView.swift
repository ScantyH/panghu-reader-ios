import SwiftUI

struct ShelfGroupManagerView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss

    let groups: [BookGroup]
    let count: (BookGroup) -> Int
    let onChanged: () async -> Void

    @State private var showAdd = false
    @State private var addName = ""
    @State private var renameTarget: BookGroup?
    @State private var renameText = ""
    @State private var deleteTarget: BookGroup?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(groups.filter { $0.groupId != 0 }) { group in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(group.groupName).font(.subheadline)
                                Text("\(count(group)) 本")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("重命名") {
                                renameTarget = group
                                renameText = group.groupName
                            }
                            .font(.caption)
                            Button("删除", role: .destructive) {
                                deleteTarget = group
                            }
                            .font(.caption)
                        }
                    }
                    if groups.filter({ $0.groupId != 0 }).isEmpty {
                        Text("还没有自定义分组").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("书架分组")
                } footer: {
                    Text("删除分组不会删除书籍，书会回到未分组。")
                }
            }
            .navigationTitle("分组管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        addName = ""
                        showAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("新建分组", isPresented: $showAdd) {
                TextField("分组名称", text: $addName)
                Button("创建") {
                    let name = addName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    Task { await save(nil, name) }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("重命名分组", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("分组名称", text: $renameText)
                Button("保存") {
                    guard let group = renameTarget else { return }
                    let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    Task { await save(group.groupId, name) }
                }
                Button("取消", role: .cancel) { renameTarget = nil }
            }
            .confirmationDialog("删除分组「\(deleteTarget?.groupName ?? "")」？", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ), titleVisibility: .visible) {
                Button("删除分组，书籍移到未分组", role: .destructive) {
                    guard let group = deleteTarget else { return }
                    Task { await delete(group) }
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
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

    private func save(_ groupId: Int?, _ name: String) async {
        guard let client = session.client else { return }
        do {
            try await client.saveBookGroup(groupId: groupId, name: name)
            await onChanged()
            renameTarget = nil
            addName = ""
            showAdd = false
        } catch {
            message = error.localizedDescription
        }
    }

    private func delete(_ group: BookGroup) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteBookGroup(groupId: group.groupId)
            await onChanged()
            deleteTarget = nil
        } catch {
            message = error.localizedDescription
        }
    }
}
