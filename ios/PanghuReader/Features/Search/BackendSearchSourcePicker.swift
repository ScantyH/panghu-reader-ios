import SwiftUI

struct BackendSearchSourcePicker: View {
    let sources: [BookSourceRow]
    @Binding var selectedRaw: String
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<String>
    @State private var query = ""

    init(sources: [BookSourceRow], selectedRaw: Binding<String>) {
        self.sources = sources
        _selectedRaw = selectedRaw
        let saved = Set(selectedRaw.wrappedValue.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
        _selected = State(initialValue: saved)
    }

    private var visible: [BookSourceRow] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let enabled = sources.filter(\.enabled)
        guard !key.isEmpty else {
            return enabled.sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }
        }
        return enabled.filter {
            $0.bookSourceName.localizedCaseInsensitiveContains(key)
                || $0.bookSourceGroup.localizedCaseInsensitiveContains(key)
                || $0.bookSourceUrl.localizedCaseInsensitiveContains(key)
        }
        .sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }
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
                        selected = Set(visible.map(\.bookSourceUrl))
                    } label: {
                        HStack {
                            Text("全选（\(visible.count)）")
                            Spacer()
                            if selected.count == visible.count { Image(systemName: "checkmark").foregroundStyle(.tint) }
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
                                    .foregroundStyle(selected.contains(source.bookSourceUrl) ? Color.primary : Color.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(source.bookSourceName).font(.subheadline).lineLimit(1)
                                        Text(source.bookSourceUrl.hasPrefix("cay://") || source.type == "cay" ? "Cay 孤岛" : (source.type == "webview" ? "WebView" : "规则"))
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(source.bookSourceGroup.isEmpty ? source.bookSourceUrl : source.bookSourceGroup)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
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
