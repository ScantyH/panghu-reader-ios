import SwiftUI

struct LocalSourceOrderView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var fileStore = LocalSourcesStore.shared
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    @State private var orders: [String: [OfflineSource]] = [:]

    var body: some View {
        NavigationStack {
            List {
                ForEach(fileStore.files) { file in
                    let sources = orders[file.id] ?? sourceStore.sources.filter { $0.fileID == file.id }
                    Section(file.name) {
                        ForEach(sources) { source in
                            HStack {
                                Image(systemName: "line.3.horizontal")
                                    .foregroundStyle(.tertiary)
                                Text(source.name).font(.subheadline).lineLimit(1)
                            }
                        }
                        .onMove { from, to in
                            var list = sources
                            list.move(fromOffsets: from, toOffset: to)
                            orders[file.id] = list
                        }
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("书源排序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var merged: [String] = []
                        for file in fileStore.files {
                            merged.append(contentsOf: (orders[file.id] ?? sourceStore.sources.filter { $0.fileID == file.id }).map(\.id))
                        }
                        sourceStore.saveOrder(merged)
                        sourceStore.reload()
                        dismiss()
                    }
                }
            }
            .onAppear {
                for file in fileStore.files {
                    orders[file.id] = sourceStore.orderedSources(in: sourceStore.sources.filter { $0.fileID == file.id })
                }
            }
        }
    }
}
