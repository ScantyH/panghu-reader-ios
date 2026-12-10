import SwiftUI

/// 书源导入预检：统计有效/失效、导入设置、逐条选择。
struct SourceImportPreview: View {
    @Environment(\.dismiss) private var dismiss
    let items: [Any]
    let existingURLs: Set<String>
    let sourceLabel: String
    /// 书源包里附带的替换规则（老格式没有，为空时不显示相关板块）。
    let attachedRules: [ReplaceRule] = []
    let onImport: ([Any], [ReplaceRule]) -> Void

    /// 显式 init：带默认值的 attachedRules 不进自动生成的成员初始化器，调用方传它会报多余参数。
    init(items: [Any], existingURLs: Set<String>, sourceLabel: String,
         attachedRules: [ReplaceRule] = [], onImport: @escaping ([Any], [ReplaceRule]) -> Void) {
        self.items = items
        self.existingURLs = existingURLs
        self.sourceLabel = sourceLabel
        self.attachedRules = attachedRules
        self.onImport = onImport
    }

    @State private var selected: Set<String> = []
    @State private var customGroup = false
    @State private var groupName = ""
    @State private var preserveName = true
    @State private var preserveGroup = true
    @State private var preserveEnabled = true
    @State private var showNotes = false
    @State private var importRules = true

    private struct Row: Identifiable {
        let id: String
        let name: String
        let group: String
        let url: String
        let note: String
        let raw: [String: Any]
        let exists: Bool
        let requiresKey: Bool
        let valid: Bool
        let warning: String?
    }

    private var rows: [Row] {
        items.enumerated().compactMap { index, item in
            guard let dict = item as? [String: Any] else { return nil }
            let url = string(dict["bookSourceUrl"])
            let name = string(dict["bookSourceName"])
            let html = string(dict["html"])
            let requiresKey = bool(dict["_keyRequired"])
                || html.contains("pyqdGetKey") || html.contains("qdEnsureKey")
                || html.contains("source/check") || html.contains("source/hotfix")
            let valid = !url.isEmpty && !name.isEmpty
            let searchUrl = string(dict["searchUrl"])
            let exploreUrl = string(dict["exploreUrl"])
            let warning: String?
            if !searchUrl.isEmpty, dict["ruleSearch"] == nil {
                warning = "有搜索地址但缺少搜索规则"
            } else if !exploreUrl.isEmpty, dict["ruleExplore"] == nil {
                warning = "有发现地址但缺少发现规则"
            } else if !url.isEmpty, URL(string: url)?.scheme == nil {
                warning = "地址缺少 http/https"
            } else {
                warning = nil
            }
            return Row(
                id: url.isEmpty ? "invalid-\(index)" : url,
                name: name.isEmpty ? "未命名书源" : name,
                group: string(dict["bookSourceGroup"]),
                url: url,
                note: string(dict["bookSourceComment"]),
                raw: dict,
                exists: existingURLs.contains(url),
                requiresKey: requiresKey,
                valid: valid,
                warning: warning
            )
        }
    }

    private var validRows: [Row] { rows.filter(\.valid) }
    private var invalidRows: [Row] { rows.filter { !$0.valid } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        statCard("有效", value: validRows.count, color: .green, icon: "checkmark.seal.fill")
                        statCard("失效", value: invalidRows.count, color: .red, icon: "xmark.octagon.fill")
                        statCard("总计", value: rows.count, color: .secondary, icon: "doc.text.fill")
                    }
                    Label("仅有效书源可被选择和导入", systemImage: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("导入设置") {
                    Toggle("自定义分组", isOn: $customGroup)
                    if customGroup {
                        TextField("分组名称", text: $groupName)
                    }
                    Toggle("保留原名称", isOn: $preserveName)
                    Toggle("保留原分组", isOn: $preserveGroup)
                    Toggle("保留原启用状态", isOn: $preserveEnabled)
                    Toggle("显示书源备注", isOn: $showNotes)
                }

                if !attachedRules.isEmpty {
                    Section {
                        Toggle("同时导入附带的替换规则", isOn: $importRules)
                        ForEach(attachedRules) { rule in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.name).font(.subheadline)
                                Text("/\(rule.pattern)/ → \(rule.replacement.isEmpty ? "（空）" : rule.replacement)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    } header: {
                        Text("附带的替换规则（\(attachedRules.count) 条）")
                    } footer: {
                        Text("只导入本机没有的规则，同名规则不覆盖已有规则。")
                    }
                }

                Section("有效书源（\(validRows.count)）") {
                    ForEach(validRows) { row in
                        Button {
                            if selected.contains(row.id) { selected.remove(row.id) }
                            else { selected.insert(row.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selected.contains(row.id) ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(selected.contains(row.id) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(row.name).font(.subheadline).lineLimit(1)
                                        Text(row.exists ? "已存在" : "新增")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(row.exists ? Color.orange : Color.green)
                                        if row.requiresKey {
                                            Text("需密钥")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.red)
                                        }
                                        if row.warning != nil {
                                            Text("规则警告")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text(row.url).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    if showNotes {
                                        Text(row.note.isEmpty ? (row.group.isEmpty ? "无备注" : row.group) : row.note)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(2)
                                    }
                                    if let warning = row.warning {
                                        Text(warning)
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !invalidRows.isEmpty {
                    Section("失效书源（\(invalidRows.count)）") {
                        ForEach(invalidRows) { row in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.name).font(.subheadline).foregroundStyle(.secondary)
                                Text(row.url.isEmpty ? "缺少 bookSourceUrl" : "缺少书源名称")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                }
            }
            .navigationTitle("书源导入预检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(selected.count == validRows.count ? "取消全选" : "全选") {
                        if selected.count == validRows.count {
                            selected.removeAll()
                        } else {
                            selected = Set(validRows.map(\.id))
                        }
                    }
                    .font(.caption)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入 \(selected.count)") { importSelected() }
                        .disabled(selected.isEmpty)
                }
            }
            .onAppear {
                if selected.isEmpty {
                    selected = Set(validRows.map(\.id))
                }
            }
        }
    }

    private func statCard(_ title: String, value: Int, color: Color, icon: String) -> some View {
        VStack(spacing: 6) {
            Label(title, systemImage: icon)
                .font(.caption2)
                .foregroundStyle(color)
            Text("\(value)").font(.title2.bold()).foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func importSelected() {
        let chosen = validRows.filter { selected.contains($0.id) }.map { row -> [String: Any] in
            var dict = row.raw
            if customGroup, !groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                dict["bookSourceGroup"] = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !preserveGroup {
                dict["bookSourceGroup"] = ""
            }
            if !preserveName, let host = URL(string: row.url)?.host {
                dict["bookSourceName"] = host
            }
            if !preserveEnabled {
                dict["enabled"] = true
            }
            return dict
        }
        onImport(chosen, importRules ? attachedRules : [])
        dismiss()
    }

    private func string(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private func bool(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }
}
