import SwiftUI

struct LocalSourceGroupManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sourceStore = OfflineSourceStore.shared
    @ObservedObject private var store = LocalSourcesStore.shared

    @State private var renameTarget: String?
    @State private var renameText = ""
    @State private var deleteTarget: String?
    @State private var message: String?

    private var groups: [String] {
        Array(Set(sourceStore.sources.map(\.group).filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(groups, id: \.self) { group in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(group).font(.subheadline)
                                Text("\(sourceStore.sources.filter { $0.group == group }.count) 个书源")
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
                    if groups.isEmpty {
                        Text("还没有自定义分组").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("重命名/删除会改写本地书源 JSON 的 bookSourceGroup。")
                }
            }
            .navigationTitle("管理分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                NavigationStack {
                    Form {
                        TextField("分组名称", text: $renameText)
                    }
                    .navigationTitle("重命名分组")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { renameTarget = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") { rename() }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .confirmationDialog("删除分组「\(deleteTarget ?? "")」？", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ), titleVisibility: .visible) {
                Button("删除分组，书源移到未分组", role: .destructive) { deleteGroup() }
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

    private func rename() {
        guard let old = renameTarget else { return }
        let new = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { return }
        move(old: old, to: new)
        renameTarget = nil
    }

    private func deleteGroup() {
        guard let group = deleteTarget else { return }
        move(old: group, to: "")
        deleteTarget = nil
    }

    private func move(old: String, to new: String) {
        var count = 0
        for source in sourceStore.sources where source.group == old {
            if (try? store.moveSource(url: source.bookSourceUrl, to: new)) != nil { count += 1 }
        }
        sourceStore.reload()
        message = new.isEmpty ? "已删除分组，移动 \(count) 个书源" : "已重命名，移动 \(count) 个书源"
    }
}
