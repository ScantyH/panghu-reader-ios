import SwiftUI

/// 书源导入预检：先列出 JSON 里的书源，已存在的标记出来，可选择要导入/覆盖的项。
struct SourceImportPreview: View {
    @Environment(\.dismiss) private var dismiss
    let items: [Any]
    let existingURLs: Set<String>
    let sourceLabel: String
    let onImport: ([Any]) -> Void

    @State private var selected: Set<String> = []

    private struct Row: Identifiable {
        let id: String
        let name: String
        let group: String
        let raw: [String: Any]
        let exists: Bool
    }

    private var rows: [Row] {
        items.compactMap { item in
            guard let dict = item as? [String: Any] else { return nil }
            let url = string(dict["bookSourceUrl"])
            let name = string(dict["bookSourceName"])
            guard !url.isEmpty else { return nil }
            return Row(
                id: url,
                name: name.isEmpty ? "未命名书源" : name,
                group: string(dict["bookSourceGroup"]),
                raw: dict,
                exists: existingURLs.contains(url)
            )
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text(sourceLabel).font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Button(selected.count == rows.count ? "取消全选" : "全选") {
                            if selected.count == rows.count {
                                selected.removeAll()
                            } else {
                                selected = Set(rows.map(\.id))
                            }
                        }
                        .font(.footnote)
                    }
                    Text("共 \(rows.count) 个书源，已选 \(selected.count)，其中已存在 \(rows.filter(\.exists).count) 个。地址相同的书源会覆盖原书源。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("书源") {
                    ForEach(rows) { row in
                        Button {
                            if selected.contains(row.id) { selected.remove(row.id) }
                            else { selected.insert(row.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selected.contains(row.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(row.id) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(row.name).font(.subheadline).lineLimit(1)
                                        if row.exists {
                                            Text("已存在")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text(row.id).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    if !row.group.isEmpty {
                                        Text(row.group).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("导入预检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入 \(selected.count)") {
                        let chosen = rows.filter { selected.contains($0.id) }.map(\.raw)
                        onImport(chosen)
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
            .onAppear {
                if selected.isEmpty {
                    selected = Set(rows.map(\.id))
                }
            }
        }
    }

    private func string(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }
}
