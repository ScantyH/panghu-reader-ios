import SwiftUI

struct LocalBundlePicker: View {
    let files: [LocalSourceFile]
    let sources: [OfflineSource]
    @Binding var selectedRaw: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = OfflineSourceStore.shared

    @State private var selected: Set<String>

    init(files: [LocalSourceFile], sources: [OfflineSource], selectedRaw: Binding<String>) {
        self.files = files
        self.sources = sources
        _selectedRaw = selectedRaw
        let saved = Set(selectedRaw.wrappedValue.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
        _selected = State(initialValue: saved)
    }

    private var groups: [(LocalSourceFile, [OfflineSource])] {
        // 只展示“书源管理里已打开开关”的批次和书源。
        files.compactMap { file in
            let items = sources.filter {
                $0.fileID == file.id && $0.isExecutable && store.isEnabled($0)
            }
            return items.isEmpty ? nil : (file, items)
        }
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
                            if selected.count == groups.flatMap({ $0.1 }).count { Image(systemName: "checkmark") }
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
                    ForEach(groups, id: \.0.id) { file, items in
                        Button {
                            let urls = Set(items.map(\.bookSourceUrl))
                            if urls.isSubset(of: selected) { selected.subtract(urls) }
                            else { selected.formUnion(urls) }
                        } label: {
                            HStack {
                                Image(systemName: items.allSatisfy { selected.contains($0.bookSourceUrl) } ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.name).font(.subheadline).lineLimit(1)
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
