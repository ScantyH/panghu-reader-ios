import SwiftUI

struct LocalSearchSourcePicker: View {
    let sources: [OfflineSource]
    @Binding var selectedRaw: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = OfflineSourceStore.shared

    @State private var selected: Set<String>
    @State private var query = ""

    init(sources: [OfflineSource], selectedRaw: Binding<String>) {
        self.sources = sources
        _selectedRaw = selectedRaw
        let saved = Set(selectedRaw.wrappedValue.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
        _selected = State(initialValue: saved)
    }

    private var visible: [OfflineSource] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return sources }
        return sources.filter {
            $0.name.localizedCaseInsensitiveContains(key)
                || $0.group.localizedCaseInsensitiveContains(key)
                || $0.bookSourceUrl.localizedCaseInsensitiveContains(key)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        selected.removeAll()
                    } label: {
                        HStack {
                            Text("全部书源")
                            Spacer()
                            if selected.isEmpty { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    Button {
                        selected = Set(sources.map(\.bookSourceUrl))
                    } label: {
                        HStack {
                            Text("全选（\(sources.count)）")
                            Spacer()
                            if selected.count == sources.count { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                }
                Section("选择书源（可多选）") {
                    ForEach(visible) { source in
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
                                    HStack(spacing: 5) {
                                        Text(source.name).font(.subheadline).lineLimit(1)
                                        if !store.isEnabled(source) {
                                            Text("已停用")
                                                .font(.system(size: 9))
                                                .foregroundStyle(.red)
                                        }
                                    }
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
            .navigationTitle("搜索书源")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索书源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        selectedRaw = selected.sorted().joined(separator: "\n")
                        dismiss()
                    }
                }
            }
        }
    }
}
