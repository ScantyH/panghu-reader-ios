import SwiftUI
import UniformTypeIdentifiers

/// 路由类型：避免和外层同用 String 导致同一个 NavigationStack 里 destination 冲突。
struct CaySourceRoute: Hashable { let id: String }
struct CayBookRoute: Hashable { let id: String }

/// Cay 书源管理：导入 `.cay`、列表、进入搜索与阅读（孤岛 UI）。
@MainActor
struct CaySourcesView: View {
    @State private var sources: [CayBookSource] = CaySourceStore.shared.sources
    @State private var showingImport = false
    @State private var pasted = ""
    @State private var message = ""
    @State private var loginTarget: CayBookSource?
    @State private var diagnoseTarget: CayBookSource?

    var body: some View {
        List {
            Section("Cay 书源") {
                if sources.isEmpty {
                    Text("还没有导入 `.cay` 书源。下面的粘贴框或文件导入都可以。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(sources) { source in
                    HStack(spacing: 8) {
                        NavigationLink(value: CaySourceRoute(id: source.id)) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(source.name).font(.body)
                                    if !source.enabled {
                                        Text("停用").font(.caption2)
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(.quaternary, in: Capsule())
                                    }
                                }
                                Text("\(source.baseUrl)｜\(source.id)")
                                    .font(.caption).foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    if source.comments != nil { Text("有互动").font(.caption2).foregroundStyle(.secondary) }
                                    if let fields = source.login?.fields, !fields.isEmpty {
                                        let saved = CaySourceFiles.loginValues(for: source.id)
                                        let filled = fields.allSatisfy { !(saved[$0.key] ?? "").isEmpty }
                                        Text(filled ? "密钥已填" : "需要密钥")
                                            .font(.caption2)
                                            .foregroundStyle(filled ? .green : .orange)
                                    }
                                    if !source.group.isEmpty {
                                        Text(source.group).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                CaySourceStore.shared.remove(id: source.id)
                                reload()
                            }
                            Button(source.enabled ? "停用" : "启用") {
                                CaySourceStore.shared.setEnabled(!source.enabled, id: source.id)
                                reload()
                            }
                        }
                        VStack(spacing: 4) {
                            if source.login?.fields.isEmpty == false {
                                Button("填密钥") {
                                    loginTarget = source
                                }
                                .font(.footnote)
                                .buttonStyle(.borderless)
                            }
                            Button("自检") {
                                diagnoseTarget = source
                            }
                            .font(.footnote)
                            .buttonStyle(.borderless)
                            Button(source.enabled ? "停用" : "启用") {
                                CaySourceStore.shared.setEnabled(!source.enabled, id: source.id)
                                reload()
                            }
                            .font(.footnote)
                            .buttonStyle(.borderless)
                            .foregroundStyle(source.enabled ? Color.secondary : Color.accentColor)
                        }
                    }
                }
            }
            Section("导入") {
                TextField("粘贴 .cay JSON（单个对象、数组或 {\"sources\":[…]}）",
                          text: $pasted, axis: .vertical)
                    .lineLimit(3...10)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                HStack {
                    Button("粘贴导入") { importPasted() }
                    Button("选择文件") { showingImport = true }
                    Spacer()
                }
                if !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Cay 书源")
        .onAppear { reload() }
        // 用项目里的 MultiDocumentPicker（UIDocumentPickerViewController + [.item]）：
        // SwiftUI fileImporter 对 `.cay` 这类动态 UTI 会置灰不让选。
        .sheet(isPresented: $showingImport) {
            MultiDocumentPicker { urls in
                showingImport = false
                for url in urls { importFile(url) }
            } onCancel: {
                showingImport = false
            }
        }
        .sheet(item: $loginTarget) { source in
            CayLoginSheet(source: source)
        }
        .sheet(item: $diagnoseTarget) { source in
            CayDiagnosticsView(source: source)
        }
        .navigationDestination(for: CaySourceRoute.self) { route in
            if let source = sources.first(where: { $0.id == route.id }) {
                CaySourceSearchView(source: source)
            }
        }
    }

    private func reload() {
        CaySourceStore.shared.reload()
        sources = CaySourceStore.shared.sources
    }

    private func importPasted() {
        do {
            let added = try CaySourceStore.shared.importText(pasted)
            reload()
            message = "已导入 \(added.count) 个书源：" + added.map(\.name).joined(separator: "、")
            pasted = ""
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }

    private func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let added = try CaySourceStore.shared.importData(data)
            reload()
            message = "已导入 \(added.count) 个书源：" + added.map(\.name).joined(separator: "、")
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }
}

/// 书源搜索页：需要密钥的书源（`login.fields`）先在这里填好并验证，再搜书。
@MainActor
struct CaySourceSearchView: View {
    let source: CayBookSource
    @State private var keyword = ""
    @State private var results: [CayBookMeta] = []
    @State private var loading = false
    @State private var error = ""
    @State private var loginValues: [String: String] = [:]
    @State private var checking = false
    @State private var checkMessage = ""
    @State private var enabledFlag = true
    @State private var readerTarget: CayReaderTarget?

    private var loginFields: [CayFormField] { source.login?.fields ?? [] }

    var body: some View {
        List {
            if !source.enabled {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                        Text("这个书源处于停用状态").font(.callout)
                        Spacer()
                        Button("启用") {
                            CaySourceStore.shared.setEnabled(true, id: source.id)
                            enabledFlag = true
                        }
                        .font(.callout.weight(.medium))
                    }
                }
            }
            if !loginFields.isEmpty {
                Section("书源密钥 / 登录") {
                    ForEach(loginFields, id: \.key) { field in
                        if field.type == "password" {
                            SecureField(field.label.isEmpty ? field.key : field.label,
                                        text: binding(for: field))
                        } else {
                            TextField(field.label.isEmpty ? field.key : field.label,
                                      text: binding(for: field))
                                .autocorrectionDisabled()
                        }
                    }
                    HStack {
                        Button(checking ? "验证中…" : "保存并验证") { Task { await saveAndCheck() } }
                            .disabled(checking)
                        Spacer()
                    }
                    if !checkMessage.isEmpty {
                        Text(checkMessage).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            if loading {
                HStack(spacing: 8) { ProgressView(); Text("搜索中…").foregroundStyle(.secondary) }
            }
            if !error.isEmpty {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            Section("结果") {
                if results.isEmpty && !loading && !error.isEmpty {
                    Text("没有结果").foregroundStyle(.secondary)
                }
                ForEach(results, id: \.id) { book in
                    Button {
                        readerTarget = CayReaderTarget(source: source, book: book)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(book.name)
                            Text("\(book.author)｜\(book.lastChapter)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .searchable(text: $keyword, placement: .navigationBarDrawer(displayMode: .always), prompt: "书名 / 作者")
        .onSubmit(of: .search) { Task { await search() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(loading ? "搜索中…" : "搜索") { Task { await search() } }
                    .disabled(loading)
            }
        }
        .fullScreenCover(item: $readerTarget) { target in
            CayReaderView(source: target.source, book: target.book)
        }
        .navigationTitle(source.name)
        .onAppear { loadSavedLogin() }
    }

    private func binding(for field: CayFormField) -> Binding<String> {
        Binding(
            get: { loginValues[field.key] ?? field.defaultValue },
            set: { loginValues[field.key] = $0 }
        )
    }

    private func loadSavedLogin() {
        let saved = CaySourceFiles.loginValues(for: source.id)
        var values = saved
        for field in loginFields where values[field.key] == nil {
            if !field.defaultValue.isEmpty { values[field.key] = field.defaultValue }
        }
        loginValues = values
        if !saved.isEmpty {
            checkMessage = "已保存 \(saved.count) 项登录值"
        }
    }

    private func saveAndCheck() async {
        checking = true
        checkMessage = ""
        defer { checking = false }
        CaySourceFiles.setLoginValues(loginValues, sourceId: source.id)
        let engine = CaySourceEngine(source: source)
        for (key, value) in loginValues { engine.setLoginValue(value, forKey: key) }
        let (ok, message) = await engine.runLoginCheck()
        checkMessage = ok ? "✓ \(message)" : "✗ \(message)"
    }

    private func search() async {
        let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        loading = true
        error = ""
        defer { loading = false }
        // 每次搜索都新建引擎，确保刚保存的密钥/选项立刻生效
        let engine = CaySourceEngine(source: source)
        do {
            results = try await engine.search(keyword: key, page: 1)
            if results.isEmpty { error = "没有结果（若书源需要密钥，请先在上方保存并验证）" }
        } catch {
            self.error = error.localizedDescription
        }
    }
}


/// 书源密钥 / 登录表单（孤岛 `login.fields` / `login.actions` / `login.check`）。
struct CayLoginSheet: View {
    let source: CayBookSource
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var checking = false
    @State private var message = ""

    private var fields: [CayFormField] { source.login?.fields ?? [] }

    var body: some View {
        NavigationStack {
            Form {
                if fields.isEmpty {
                    Text("这个书源不需要密钥").foregroundStyle(.secondary)
                } else {
                    Section("书源密钥 / 登录") {
                        ForEach(fields, id: \.key) { field in
                            if field.type == "password" {
                                SecureField(field.label.isEmpty ? field.key : field.label,
                                            text: binding(for: field))
                            } else {
                                TextField(field.label.isEmpty ? field.key : field.label,
                                          text: binding(for: field))
                                    .autocorrectionDisabled()
                            }
                        }
                        if let actions = source.login?.actions, !actions.isEmpty {
                            Text("操作：" + actions.map { $0.label.isEmpty ? ($0.call ?? "") : $0.label }.joined(separator: "、"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        Button(checking ? "验证中…" : "保存并验证") { Task { await saveAndCheck() } }
                            .disabled(checking)
                        if !message.isEmpty {
                            Text(message).font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("\(source.name) · 密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear(perform: load)
        }
    }

    private func binding(for field: CayFormField) -> Binding<String> {
        Binding(get: { values[field.key] ?? field.defaultValue },
                set: { values[field.key] = $0 })
    }

    private func load() {
        var stored = CaySourceFiles.loginValues(for: source.id)
        for field in fields where stored[field.key] == nil && !field.defaultValue.isEmpty {
            stored[field.key] = field.defaultValue
        }
        values = stored
        if !stored.isEmpty { message = "已保存 \(stored.count) 项" }
    }

    private func saveAndCheck() async {
        checking = true
        defer { checking = false }
        CaySourceFiles.setLoginValues(values, sourceId: source.id)
        let engine = CaySourceEngine(source: source)
        for (key, value) in values { engine.setLoginValue(value, forKey: key) }
        if source.login?.check == nil && (source.login?.actions.isEmpty ?? true) {
            message = "已保存"
            return
        }
        let (ok, text) = await engine.runLoginCheck()
        message = ok ? "✓ \(text)" : "✗ \(text)"
    }
}
