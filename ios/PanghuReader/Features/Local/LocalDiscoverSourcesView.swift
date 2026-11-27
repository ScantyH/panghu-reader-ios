import SwiftUI

/// 本地发现页的书源批次折叠面板。
struct LocalDiscoverSourcesView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = LocalSourcesStore.shared
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    @State private var expanded: Set<String> = []
    @State private var limits: [String: Int] = [:]

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.files) { file in
                    let sources = sourceStore.sources.filter { $0.fileID == file.id }
                    HStack(spacing: 10) {
                        Button {
                            if expanded.contains(file.id) {
                                expanded.remove(file.id)
                            } else {
                                expanded.insert(file.id)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: expanded.contains(file.id) ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 12)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text("\(sources.count) 个书源，\(sources.filter { sourceStore.isEnabled($0) }.count) 个已启用")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    if expanded.contains(file.id) {
                        let limit = limits[file.id] ?? 20
                        let shown = Array(sources.prefix(limit))
                        ForEach(shown) { source in
                            NavigationLink {
                                LocalSourceDetailView(source: source)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(source.name).font(.subheadline).lineLimit(1)
                                    Text(source.group.isEmpty ? "未分组" : source.group)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .onAppear {
                                if source.bookSourceUrl == shown.last?.bookSourceUrl,
                                   shown.count < sources.count {
                                    limits[file.id] = limit + 20
                                }
                            }
                        }
                        if shown.count < sources.count {
                            Button("加载更多（\(shown.count)/\(sources.count)）") {
                                limits[file.id] = limit + 20
                            }
                            .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
