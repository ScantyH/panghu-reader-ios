import SwiftUI

/// 分组管理页里的“自动分组”区：规则列表 + 新建 + 按规则整理。
/// 后端模式（ShelfGroupManagerView）与本地模式（LocalBookGroupManagerView）共用。
struct ShelfGroupRuleSection: View {
    @ObservedObject private var store = ShelfGroupRuleStore.shared

    /// 现有分组名（目标分组只能选已有的）。
    let groups: [String]
    let scope: String
    /// 手动整理：返回（已归组本数，命中规则但手动挡住的本数）。
    let organize: () async -> (organized: Int, skipped: Int)

    @State private var showAdd = false
    @State private var message: String?
    @State private var organizing = false

    var body: some View {
        Section {
            if store.rules.isEmpty {
                Text("还没有自动分组规则").foregroundStyle(.secondary)
            }
            ForEach(store.rules) { rule in
                HStack {
                    Toggle("", isOn: Binding(
                        get: { rule.enabled },
                        set: { store.setEnabled($0, for: rule) }
                    ))
                    .labelsHidden()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(rule.kind.title).font(.subheadline)
                        Text("「\(rule.match)」→「\(rule.targetGroupName)」")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { store.delete(at: $0) }
            Button("新建规则") { showAdd = true }
            Button {
                Task {
                    organizing = true
                    let result = await organize()
                    organizing = false
                    if result.organized == 0 {
                        message = result.skipped > 0
                            ? "没有可归组的书，\(result.skipped) 本手动分组未动"
                            : "没有符合规则的书"
                    } else {
                        message = "已按规则归组 \(result.organized) 本"
                            + (result.skipped > 0 ? "，\(result.skipped) 本手动分组未动" : "")
                    }
                }
            } label: {
                if organizing {
                    ProgressView()
                } else {
                    Text("按规则整理现有书籍")
                }
            }
            .disabled(organizing || store.rules.allSatisfy { !$0.enabled })
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("自动分组")
        } footer: {
            Text("新书进书架时按第一条匹配的规则自动归组；手动移过分组的书不会被自动改组。目标分组只能选已有的分组。")
        }
        .sheet(isPresented: $showAdd) {
            ShelfGroupRuleAddView(groups: groups) { rule in
                store.add(rule)
            }
        }
        .onAppear { store.use(scope: scope) }
    }
}

private struct ShelfGroupRuleAddView: View {
    @Environment(\.dismiss) private var dismiss

    let groups: [String]
    let onSave: (ShelfGroupRule) -> Void

    @State private var kind: ShelfGroupRule.Kind = .source
    @State private var match = ""
    @State private var progress = ShelfGroupRuleStore.progressStates[0]
    @State private var target = ""

    private var canSave: Bool {
        guard !target.isEmpty, groups.contains(target) else { return false }
        if kind == .source {
            return !match.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("条件", selection: $kind) {
                    ForEach(ShelfGroupRule.Kind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                if kind == .source {
                    TextField("书源名包含…（如：起点）", text: $match)
                } else {
                    Picker("阅读状态", selection: $progress) {
                        ForEach(ShelfGroupRuleStore.progressStates, id: \.self) { state in
                            Text(state).tag(state)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Picker("归到分组", selection: $target) {
                    ForEach(groups, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                if groups.isEmpty {
                    Text("先新建一个分组，才能建规则。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("新建自动分组规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let rule = ShelfGroupRule(
                            kind: kind,
                            match: kind == .source
                                ? match.trimmingCharacters(in: .whitespacesAndNewlines)
                                : progress,
                            targetGroupName: target
                        )
                        onSave(rule)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
            .onAppear {
                if target.isEmpty { target = groups.first ?? "" }
            }
        }
    }
}
