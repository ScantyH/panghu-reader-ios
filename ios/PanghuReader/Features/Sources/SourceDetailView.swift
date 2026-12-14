import SwiftUI

struct SourceDetailView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    let source: BookSourceRow

    @State private var enabled: Bool
    /// 未完成的开关请求：新拨动先取消旧请求，慢回包不再覆盖最新状态。
    @State private var toggleTask: Task<Void, Never>?
    @State private var confirmingDelete = false
    @State private var testing = false
    @State private var testSummary: String?
    @State private var showKeyEditor = false
    @State private var keyDraft = ""
    @State private var message: String?
    @State private var name: String
    @State private var comment = ""
    /// 书源自带的扩展内容（发现地址 / 登录地址 / 随源规则 / 扩展字段），只展示。
    @State private var extensionItems: [SourcePack.ExtensionItem] = []
    /// PF-32：详情页拉到的规则 JSON 只取一次、缓存在这里：loadInfo 只为
    /// 读名字/备注，saveInfo 复用同一份，不再保存时重拉一次。
    /// 注意：名字初值已来自列表页传进的 BookSourceRow；备注不在
    /// getBookSourceList 返回字段里，仍需这一次拉取。彻底去掉这次
    /// 拉取需后端在列表里带 bookSourceComment 或加轻量接口（见汇报）。
    @State private var cachedRaw: [String: Any]?

    init(source: BookSourceRow) {
        self.source = source
        _enabled = State(initialValue: source.enabled)
        _name = State(initialValue: source.bookSourceName)
    }

    var body: some View {
        List {
            Section("基本信息") {
                TextField("书源名称", text: $name)
                LabeledContent("分组", value: source.displayGroup)
                LabeledContent("类型", value: source.type == "webview" ? "WebView" : "规则")
                LabeledContent("状态", value: source.invalid ? "失效" : "正常")
                Toggle("启用", isOn: $enabled)
                    .onChange(of: enabled) { value in
                        Task { await toggle(value) }
                    }
            }

            Section {
                ForEach(source.capabilities) { capability in
                    SourceCapabilityRow(capability: capability)
                }
            } header: {
                Text("支持能力")
            } footer: {
                Text("后端未下发的能力字段标未验证，不冒充支持；阅读时以正文实际标记为准。")
            }

            Section("备注") {
                TextEditor(text: $comment)
                    .frame(minHeight: 70)
                    .textInputAutocapitalization(.never)
            }

            if !extensionItems.isEmpty {
                Section {
                    ForEach(extensionItems) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.caption2).foregroundStyle(.secondary)
                            Text(item.value).font(.caption).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("扩展")
                } footer: {
                    Text("书源自带内容，随源导入导出；只展示，不改书源解析规则。")
                }
            }

            Section("书源地址") {
                Text(source.bookSourceUrl)
                    .font(.caption)
                    .textSelection(.enabled)
            }

            Section("书源密钥") {
                Text(source.hasKey ? "已设置密钥" : "未设置密钥（起点这类自建源取正文需要密钥）")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("设置 / 修改密钥") {
                    keyDraft = ""
                    showKeyEditor = true
                }
            }

            Section("工具") {
                NavigationLink {
                    SourceEditorView(source: source)
                } label: {
                    Label("编辑 JSON", systemImage: "curlybraces")
                }
                NavigationLink {
                    SourceDebugView(source: source)
                } label: {
                    Label("分阶段调试", systemImage: "ladybug")
                }
                NavigationLink {
                    SourceExploreView(source: source)
                } label: {
                    Label("分类探索", systemImage: "square.grid.2x2")
                }
                NavigationLink {
                    SourceVariablesView(source: source)
                } label: {
                    Label("书源变量", systemImage: "curlybraces.square")
                }
                NavigationLink {
                    SourceLinesView(source: source)
                } label: {
                    Label("书源线路", systemImage: "point.3.connected.trianglepath.dotted")
                }

                Button {
                    Task { await runTest() }
                } label: {
                    Label(testing ? "检测中…" : "检测可用性", systemImage: "checkmark.seal")
                }
                .disabled(testing)
                if let testSummary {
                    Text(testSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("删除书源", role: .destructive) { confirmingDelete = true }
            }
        }
        .navigationTitle(name.isEmpty ? source.bookSourceName : name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { Task { await saveInfo() } }
            }
        }
        .task { await loadInfo() }
        .sheet(isPresented: $showKeyEditor) {
            NavigationStack {
                Form {
                    SecureField("书源密钥", text: $keyDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("留空保存会清除密钥。密钥保存在服务端，只在书源运行时使用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .navigationTitle("书源密钥")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showKeyEditor = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            Task { await saveKey() }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .confirmationDialog("删除后无法恢复，确定删除这个书源？", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await delete() }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func loadInfo() async {
        guard let client = session.client else { return }
        if let raw = cachedRaw {
            applyRawInfo(raw)
            await loadExtensionItems(raw: raw)
            return
        }
        guard let raw = try? await client.bookSourceRaw(url: source.bookSourceUrl) as? [String: Any] else { return }
        cachedRaw = raw
        applyRawInfo(raw)
        await loadExtensionItems(raw: raw)
    }

    /// 扩展板块：书源原始 JSON 里的扩展内容 + 随源附带的规则（只留现在规则列表里还存在的名）。
    private func loadExtensionItems(raw: [String: Any]) async {
        guard let client = session.client else { return }
        let current = (try? await client.replaceRules()) ?? []
        let currentNames = Set(current.map(\.name))
        let attached = SourcePack.attachedRuleNames(forSourceURL: source.bookSourceUrl)
            .filter { currentNames.contains($0) }
        extensionItems = SourcePack.extensionItems(from: raw, attachedRuleNames: attached)
    }

    private func applyRawInfo(_ raw: [String: Any]) {
        if let n = raw["bookSourceName"] as? String, !n.isEmpty { name = n }
        if let c = raw["bookSourceComment"] as? String { comment = c }
    }

    private func saveInfo() async {
        guard let client = session.client else { return }
        var raw = cachedRaw
        if raw == nil {
            raw = try? await client.bookSourceRaw(url: source.bookSourceUrl) as? [String: Any]
            cachedRaw = raw
        }
        guard var raw = raw else {
            message = "读取书源失败"
            return
        }
        raw["bookSourceName"] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        raw["bookSourceComment"] = comment
        do {
            try await client.saveBookSourceRaw(json: raw)
            message = "已保存"
        } catch {
            message = error.localizedDescription
        }
    }

    private func toggle(_ value: Bool) async {
        guard let client = session.client else { return }
        // 快速连点：取消前一次未完成的请求；失败时把开关拨回原值，
        // 成功则以本次发送的值为准（详情页无重载开关状态的接口）。
        toggleTask?.cancel()
        let previous = !value
        let url = source.bookSourceUrl
        let task = Task {
            do {
                try await client.setSourceEnabled(url: url, enabled: value)
            } catch {
                guard !Task.isCancelled else { return }
                enabled = previous
                message = error.localizedDescription
            }
        }
        toggleTask = task
        await task.value
    }

    private func saveKey() async {
        guard let client = session.client else { return }
        do {
            _ = try await client.setSourceKey(url: source.bookSourceUrl, key: keyDraft)
            showKeyEditor = false
            message = keyDraft.isEmpty ? "已清除密钥" : "密钥已保存"
        } catch {
            message = error.localizedDescription
        }
    }

    private func runTest() async {
        guard let client = session.client else { return }
        testing = true
        testSummary = nil
        do {
            let result = try await client.testSource(url: source.bookSourceUrl, keyword: "大奉", markInvalid: false)
            let total = result["total"] as? Int ?? 0
            let valid = result["valid"] as? Int ?? 0
            if let items = result["results"] as? [[String: Any]], let first = items.first {
                if let error = first["searchError"] as? String, !error.isEmpty {
                    testSummary = "检测完成：\(valid)/\(total) 可用 · \(error)"
                } else {
                    testSummary = "检测完成：\(valid)/\(total) 可用"
                }
            } else {
                testSummary = "检测完成：\(valid)/\(total) 可用"
            }
        } catch {
            testSummary = error.localizedDescription
        }
        testing = false
    }

    private func delete() async {
        guard let client = session.client else { return }
        do {
            try await client.deleteSource(url: source.bookSourceUrl)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}

struct SourceEditorView: View {
    @EnvironmentObject private var session: Session
    let source: BookSourceRow

    @State private var text = ""
    @State private var loading = true
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        Group {
            if loading {
                ProgressView()
            } else {
                TextEditor(text: $text)
                    .font(.system(size: 12, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
            }
        }
        .navigationTitle("编辑 JSON")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(saving ? "保存中…" : "保存") {
                    Task { await save() }
                }
                .disabled(loading || saving || text.isEmpty)
            }
        }
        .task { await load() }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        do {
            let raw = try await client.bookSourceRaw(url: source.bookSourceUrl)
            var object = raw as? [String: Any] ?? [:]
            // hasKey / keyHint 是服务端返回的展示字段，不要写回去
            object.removeValue(forKey: "hasKey")
            object.removeValue(forKey: "keyHint")
            if let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ), let string = String(data: data, encoding: .utf8) {
                text = string
            } else {
                message = "服务端返回的书源无法序列化"
            }
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }

    private func save() async {
        guard let client = session.client else { return }
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            message = "JSON 格式不对，请检查括号和引号"
            return
        }
        saving = true
        do {
            try await client.saveBookSourceRaw(json: object)
            message = "已保存"
        } catch {
            message = error.localizedDescription
        }
        saving = false
    }
}

struct SourceDebugView: View {
    @EnvironmentObject private var session: Session
    let source: BookSourceRow

    private let stages = ["search", "info", "toc", "content"]

    @State private var stage = "search"
    @State private var keyword = ""
    @State private var targetURL = ""
    @State private var running = false
    @State private var result: [String: Any] = [:]
    @State private var hasResult = false

    var body: some View {
        List {
            Section("参数") {
                Picker("阶段", selection: $stage) {
                    ForEach(stages, id: \.self) { item in
                        Text(label(item)).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                if stage == "search" {
                    TextField("关键词", text: $keyword)
                } else {
                    TextField("书籍 / 章节地址", text: $targetURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Button {
                    Task { await run() }
                } label: {
                    Label(running ? "执行中…" : "执行", systemImage: "play.fill")
                }
                .disabled(running || (stage == "search" ? keyword.isEmpty : targetURL.isEmpty))
            }

            if hasResult {
                Section("结果") {
                    row("状态", (result["ok"] as? Bool == true) ? "成功" : "失败")
                    row("耗时", "\(result["elapsedMs"] as? Int ?? 0) ms")
                    let request = result["request"] as? String ?? ""
                    if !request.isEmpty {
                        row("请求", request)
                    }
                    let error = result["error"] as? String ?? ""
                    if !error.isEmpty {
                        row("错误", error)
                    }
                }

                if let logs = result["logs"] as? [String], !logs.isEmpty {
                    Section("日志") {
                        ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        }
                    }
                }

                Section("解析结果") {
                    Text(pretty(result["parsed"]))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }

                Section("原始响应") {
                    Text(String((result["raw"] as? String ?? "").prefix(4000)))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("调试 · \(source.bookSourceName)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption).textSelection(.enabled)
        }
    }

    private func label(_ stage: String) -> String {
        switch stage {
        case "search": return "搜索"
        case "info": return "详情"
        case "toc": return "目录"
        default: return "正文"
        }
    }

    private func pretty(_ value: Any?) -> String {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                withJSONObject: value,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let string = String(data: data, encoding: .utf8) else {
            return String(describing: value ?? "（无）")
        }
        return string
    }

    private func run() async {
        guard let client = session.client else { return }
        running = true
        result = [:]
        hasResult = false
        do {
            result = try await client.debugSource(
                url: source.bookSourceUrl,
                stage: stage,
                keyword: keyword,
                target: targetURL
            )
        } catch {
            result = ["ok": false, "error": error.localizedDescription]
        }
        hasResult = true
        running = false
    }
}
