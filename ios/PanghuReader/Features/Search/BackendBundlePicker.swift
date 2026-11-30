import SwiftUI

/// 发现页书源选择：按导入批次汇总，不展开单个书源。
struct BackendBundlePicker: View {
    let sources: [BookSourceRow]
    @Binding var selectedRaw: String
    @Environment(\.dismiss) private var dismiss

    @State private var selected: Set<String>

    init(sources: [BookSourceRow], selectedRaw: Binding<String>) {
        self.sources = sources
        _selectedRaw = selectedRaw
        let saved = Set(selectedRaw.wrappedValue.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
        _selected = State(initialValue: saved)
    }

    private var groups: [(String, [BookSourceRow])] {
        Dictionary(grouping: sources.filter(\.enabled), by: { $0.bundle.isEmpty ? "未归类" : $0.bundle })
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        selected = Set(groups.flatMap { $0.1.map(\.bookSourceUrl) })
                    } label: {
                        HStack {
                            Text("全选")
                            Spacer()
                            if selected.count == sources.filter(\.enabled).count {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Button {
                        selected.removeAll()
                    } label: {
                        HStack {
                            Text("全不选")
                            Spacer()
                            if selected.isEmpty { Image(systemName: "checkmark") }
                        }
                    }
                }
                Section("按批次选择") {
                    ForEach(groups, id: \.0) { name, items in
                        Button {
                            let urls = Set(items.map(\.bookSourceUrl))
                            if urls.isSubset(of: selected) {
                                selected.subtract(urls)
                            } else {
                                selected.formUnion(urls)
                            }
                        } label: {
                            HStack {
                                Image(systemName: items.allSatisfy { selected.contains($0.bookSourceUrl) } ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name).font(.subheadline).lineLimit(1)
                                    Text("\(items.count) 个书源")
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
            .navigationTitle("选择书源")
            .navigationBarTitleDisplayMode(.inline)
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
