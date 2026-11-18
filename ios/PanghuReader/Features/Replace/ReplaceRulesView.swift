import SwiftUI

struct ReplaceRulesView: View {
    @EnvironmentObject private var session: Session
    @State private var rules: [ReplaceRule] = []
    @State private var loading = true
    @State private var showAdd = false
    @State private var message: String?

    @State private var name = ""
    @State private var pattern = ""
    @State private var replacement = ""
    @State private var isRegex = true

    var body: some View {
        Group {
            if loading && rules.isEmpty {
                ProgressView()
            } else if rules.isEmpty {
                EmptyStateView(icon: "wand.and.stars", title: "还没有替换规则",
                               message: "规则在返回正文时生效，可用于去掉广告、水印与错字。")
            } else {
                List {
                    Section {
                        ForEach(rules) { rule in
                            row(rule)
                                .swipeActions {
                                    Button(role: .destructive) {
                                        Task { await remove(rule) }
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    } footer: {
                        Text("默认按正则替换；关闭「正则」后按纯文本替换。")
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("替换规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $showAdd) { addSheet }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func row(_ rule: ReplaceRule) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(rule.name).font(.subheadline.weight(.medium))
                Text(rule.isRegex ? "正则" : "纯文本")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Text("/\(rule.pattern)/ → \(rule.replacement.isEmpty ? "（空）" : rule.replacement)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section("规则") {
                    TextField("名称（唯一）", text: $name)
                    TextField("匹配内容", text: $pattern)
                    TextField("替换为（可空）", text: $replacement)
                    Toggle("正则表达式", isOn: $isRegex)
                }
            }
            .navigationTitle("新增替换规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAdd = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await add() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || pattern.isEmpty)
                }
            }
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        rules = (try? await client.replaceRules()) ?? []
        loading = false
    }

    private func add() async {
        guard let client = session.client else { return }
        do {
            try await client.saveReplaceRule(
                name: name.trimmingCharacters(in: .whitespaces),
                pattern: pattern,
                replacement: replacement,
                isRegex: isRegex
            )
            showAdd = false
            name = ""
            pattern = ""
            replacement = ""
            isRegex = true
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func remove(_ rule: ReplaceRule) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteReplaceRule(name: rule.name)
            rules.removeAll { $0.name == rule.name }
        } catch {
            message = error.localizedDescription
        }
    }
}
