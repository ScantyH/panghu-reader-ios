import SwiftUI

struct LocalSourceTestPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = OfflineSourceStore.shared

    var body: some View {
        NavigationStack {
            List {
                Section("选择要测试的本地书源") {
                    ForEach(store.executableSources) { source in
                        NavigationLink {
                            LocalSourceTestView(source: source)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.name).font(.subheadline)
                                Text(source.group.isEmpty ? "未分组" : source.group)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if store.executableSources.isEmpty {
                        Text("没有可测试的本地书源").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("测试书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
