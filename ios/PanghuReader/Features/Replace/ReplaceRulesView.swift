import SwiftUI
import UniformTypeIdentifiers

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
    @State private var showImport = false
    @State private var exportFile: ReplaceExportFile?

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
                Menu {
                    Button {
                        showAdd = true
                    } label: {
                        Label("新增规则", systemImage: "plus")
                    }
                    Button {
                        showImport = true
                    } label: {
                        Label("导入 JSON", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        exportRules()
                    } label: {
                        Label("导出 JSON", systemImage: "square.and.arrow.up")
                    }
                    .disabled(rules.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await importRules(url) }
            }
        }
        .sheet(item: $exportFile) { file in
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("规则文件已生成").font(.headline)
                ShareLink(item: file.url) {
                    Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(28)
            .presentationDetents([.medium])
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

    private func importRules(_ url: URL) async {
        guard let client = session.client else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let object = try JSONSerialization.jsonObject(with: data)
            let list: [Any]
            if let array = object as? [Any] { list = array }
            else if let dict = object as? [String: Any], let array = dict["rules"] as? [Any] { list = array }
            else { throw LocalLibraryError.message("JSON 里没有规则数组") }
            let normalized = try JSONSerialization.data(withJSONObject: list)
            let imported = try JSONDecoder().decode([ReplaceRule].self, from: normalized)
            guard !imported.isEmpty else { throw LocalLibraryError.message("没有可导入的规则") }
            try await client.saveReplaceRules(imported)
            await load()
            message = "已导入 \(imported.count) 条替换规则"
        } catch {
            message = error.localizedDescription
        }
    }

    private func exportRules() {
        let list: [[String: Any]] = rules.map { [
            "name": $0.name,
            "pattern": $0.pattern,
            "replacement": $0.replacement,
            "isRegex": $0.isRegex,
        ] }
        do {
            let data = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys])
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("replace-rules.json")
            try data.write(to: url, options: .atomic)
            exportFile = ReplaceExportFile(url: url)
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


private struct ReplaceExportFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
