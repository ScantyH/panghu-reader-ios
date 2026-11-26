import SwiftUI

struct LocalReplaceRule: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var pattern: String
    var replacement: String
    var isRegex: Bool
}

@MainActor
final class LocalReplaceRulesStore: ObservableObject {
    static let shared = LocalReplaceRulesStore()

    @Published private(set) var rules: [LocalReplaceRule] = []
    private let key = "local.replaceRules"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([LocalReplaceRule].self, from: data) {
            rules = list
        }
    }

    func add(_ rule: LocalReplaceRule) {
        rules.append(rule)
        save()
    }

    func update(_ rule: LocalReplaceRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index] = rule
        save()
    }

    func remove(_ rule: LocalReplaceRule) {
        rules.removeAll { $0.id == rule.id }
        save()
    }

    func replaceAll(_ list: [LocalReplaceRule]) {
        rules = list
        save()
    }

    func apply(_ text: String) -> String {
        guard !rules.isEmpty else { return text }
        var result = text
        for rule in rules where !rule.pattern.isEmpty {
            if rule.isRegex, let regex = try? NSRegularExpression(pattern: rule.pattern) {
                let range = NSRange(location: 0, length: (result as NSString).length)
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: range,
                    withTemplate: rule.replacement
                )
            } else {
                result = result.replacingOccurrences(of: rule.pattern, with: rule.replacement)
            }
        }
        return result
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

struct LocalReplaceRulesView: View {
    @ObservedObject private var store = LocalReplaceRulesStore.shared
    @State private var editing: LocalReplaceRule?
    @State private var showEditor = false

    var body: some View {
        List {
            if store.rules.isEmpty {
                Text("还没有替换规则").foregroundStyle(.secondary)
            }
            ForEach(store.rules) { rule in
                Button {
                    editing = rule
                    showEditor = true
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rule.name.isEmpty ? rule.pattern : rule.name).font(.subheadline)
                        Text("\(rule.pattern) → \(rule.replacement)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Text(rule.isRegex ? "正则" : "纯文本")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button(role: .destructive) {
                        store.remove(rule)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("替换规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    editing = nil
                    showEditor = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showEditor) {
            NavigationStack {
                LocalReplaceRuleEditor(rule: editing) { rule in
                    if editing == nil {
                        store.add(rule)
                    } else {
                        store.update(rule)
                    }
                    showEditor = false
                }
            }
        }
    }
}

private struct LocalReplaceRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    let rule: LocalReplaceRule?
    let onSave: (LocalReplaceRule) -> Void

    @State private var name: String
    @State private var pattern: String
    @State private var replacement: String
    @State private var isRegex: Bool

    init(rule: LocalReplaceRule?, onSave: @escaping (LocalReplaceRule) -> Void) {
        self.rule = rule
        self.onSave = onSave
        _name = State(initialValue: rule?.name ?? "")
        _pattern = State(initialValue: rule?.pattern ?? "")
        _replacement = State(initialValue: rule?.replacement ?? "")
        _isRegex = State(initialValue: rule?.isRegex ?? true)
    }

    var body: some View {
        Form {
            TextField("名称（可选）", text: $name)
            TextField("查找内容", text: $pattern)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("替换为", text: $replacement)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Toggle("正则表达式", isOn: $isRegex)
            Text("正则可使用 $1、$2 引用分组；纯文本会直接替换。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .navigationTitle(rule == nil ? "新增替换规则" : "编辑替换规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    onSave(LocalReplaceRule(
                        id: rule?.id ?? UUID().uuidString,
                        name: name,
                        pattern: pattern,
                        replacement: replacement,
                        isRegex: isRegex
                    ))
                    dismiss()
                }
                .disabled(pattern.isEmpty)
            }
        }
    }
}
