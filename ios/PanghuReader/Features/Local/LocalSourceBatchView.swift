import SwiftUI

/// 本地书源批量管理：批量移动分组、批量删除。
struct LocalSourceBatchView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sources = OfflineSourceStore.shared
    @ObservedObject private var store = LocalSourcesStore.shared

    @State private var selected = Set<String>()
    @State private var showMove = false
    @State private var moveGroup = ""
    @State private var showDelete = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("已选 \(selected.count) / \(sources.sources.count)")
                        Spacer()
                        Button(selected.count == sources.sources.count ? "取消全选" : "全选") {
                            if selected.count == sources.sources.count {
                                selected.removeAll()
                            } else {
                                selected = Set(sources.sources.map(\.bookSourceUrl))
                            }
                        }
                        .font(.caption)
                    }
                }

                Section("书源") {
                    ForEach(sources.sources) { source in
                        Button {
                            if selected.contains(source.bookSourceUrl) {
                                selected.remove(source.bookSourceUrl)
                            } else {
                                selected.insert(source.bookSourceUrl)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selected.contains(source.bookSourceUrl) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(source.bookSourceUrl) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(source.name).font(.subheadline).lineLimit(1)
                                    Text(source.group.isEmpty ? "未分组" : source.group)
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
            .navigationTitle("批量管理本地书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button("移动到分组") { showMove = true }
                            .disabled(selected.isEmpty)
                        Button("启用所选") { setEnabled(true) }
                            .disabled(selected.isEmpty)
                        Button("停用所选") { setEnabled(false) }
                            .disabled(selected.isEmpty)
                        Button("删除书源", role: .destructive) { showDelete = true }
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
                            TextField("留空为未分组", text: $moveGroup)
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
            .confirmationDialog("删除已选的 \(selected.count) 个本地书源？", isPresented: $showDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) { deleteSelected() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会从本地书源 JSON 文件中移除这些条目，其他书源不受影响。")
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

    private func setEnabled(_ enabled: Bool) {
        for source in sources.sources where selected.contains(source.bookSourceUrl) {
            sources.setEnabled(source, enabled: enabled)
        }
        message = enabled ? "已启用 \(selected.count) 个书源" : "已停用 \(selected.count) 个书源"
        selected.removeAll()
    }

    private func moveSelected() {
        let group = moveGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        var moved = 0
        for url in selected {
            if (try? store.moveSource(url: url, to: group)) != nil { moved += 1 }
        }
        sources.reload()
        selected.removeAll()
        showMove = false
        message = "已移动 \(moved) 个书源"
    }

    private func deleteSelected() {
        var deleted = 0
        for url in selected {
            if (try? store.deleteSource(url: url)) != nil { deleted += 1 }
        }
        sources.reload()
        selected.removeAll()
        message = "已删除 \(deleted) 个书源"
    }
}
