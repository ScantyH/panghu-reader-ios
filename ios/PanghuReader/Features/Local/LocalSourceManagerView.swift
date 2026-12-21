import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 本地模式的书源管理：完全复刻后端 SourcesView 的排版与交互
/// （分组卡片、整批开关、搜索、选择、排序、分组管理、批量测试、编辑、密钥、删除）。
struct LocalSourceManagerView: View {
    @ObservedObject private var store = LocalSourcesStore.shared
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    @State private var sources: [BookSourceRow] = []
    @State private var loading = true
    @State private var query = ""
    @State private var groupFilter = "全部"
    @State private var expandedGroups: Set<String> = []
    @State private var groupLimits: [String: Int] = [:]
    @State private var selection = Set<String>()
    @State private var editMode: EditMode = .inactive
    @State private var message: String?
    @State private var busy = false
    @State private var showBatchDelete = false
    @State private var showNewGroup = false
    @State private var newGroupName = ""
    @State private var showOrder = false
    @State private var showNewSource = false
    @State private var showGroupManager = false
    @State private var showBatchTest = false
    @State private var showFileImport = false
    @State private var showURLImport = false
    @State private var showQRImport = false
    @State private var urlText = ""
    @State private var detailSource: OfflineSource?
    @State private var editingJSON: OfflineSource?
    @State private var testingSource: OfflineSource?
    @State private var renamingFile: LocalSourceFile?
    @State private var renameFileName = ""
    @State private var deletingFile: LocalSourceFile?
    @State private var showDeleteAll = false
    @State private var showBundleManager = false
    @State private var keySource: OfflineSource?
    @State private var loginSource: OfflineSource?
    @State private var showModules = false

    private var groups: [String] {
        Array(Set(sources.map(\.bookSourceGroup).filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var filtered: [BookSourceRow] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return sources.filter { source in
            if groupFilter != "全部", source.displayGroup != groupFilter { return false }
            guard !key.isEmpty else { return true }
            return source.bookSourceName.localizedCaseInsensitiveContains(key)
                || source.bookSourceUrl.localizedCaseInsensitiveContains(key)
                || source.bookSourceGroup.localizedCaseInsensitiveContains(key)
                || source.bundle.localizedCaseInsensitiveContains(key)
        }
    }

    private var grouped: [(String, [BookSourceRow])] {
        Dictionary(grouping: filtered, by: { $0.displayGroup })
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value.sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }) }
    }

    var body: some View {
        Group {
            if loading && sources.isEmpty {
                ProgressView()
            } else {
                list
            }
        }
        .navigationTitle("书源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task { reload() }
        .refreshable { reload() }
        .sheet(isPresented: $showNewSource) {
            LocalNewSourceView()
                .onDisappear { reload() }
        }
        .sheet(isPresented: $showOrder) {
            LocalSourceOrderView()
                .onDisappear { reload() }
        }
        .sheet(isPresented: $showGroupManager) {
            LocalSourceGroupManagerView()
                .onDisappear { reload() }
        }
        .sheet(isPresented: $showBatchTest) {
            LocalBatchTestView()
        }
        .sheet(item: $keySource) { source in
            OfflineSourceVarsView(source: source)
                .onDisappear { reload() }
        }
        .sheet(item: $loginSource) { source in
            LocalSourceLoginView(source: source)
                .onDisappear {
                    CookieSync.syncAll { reload() }
                }
        }
        .sheet(item: $editingJSON) { source in
            LocalSourceEditorView(source: source)
                .onDisappear { reload() }
        }
        .sheet(item: $testingSource) { source in
            NavigationStack { LocalSourceDebugView(source: source) }
        }
        .sheet(isPresented: $showModules) {
            NavigationStack { SourceModuleManagerView() }
        }
        .sheet(isPresented: $showBundleManager) {
            LocalSourceBundleManagerView()
                .onDisappear { sourceStore.reload(); reload() }
        }
        .sheet(isPresented: $showQRImport) {
            QRCodeImportView { code in
                Task { await importQR(code) }
            }
        }
        .sheet(isPresented: $showFileImport) {
            MultiDocumentPicker { urls in
                showFileImport = false
                Task {
                    for url in urls { await importFile(url) }
                }
            } onCancel: {
                showFileImport = false
            }
        }
        .sheet(isPresented: $showURLImport) { urlImportSheet }
        .navigationDestination(item: $detailSource) { source in
            LocalSourceDetailView(source: source)
        }
        .alert("重命名批次", isPresented: Binding(
            get: { renamingFile != nil },
            set: { if !$0 { renamingFile = nil } }
        )) {
            TextField("批次名称", text: $renameFileName)
            Button("保存") {
                if let file = renamingFile {
                    store.renameFile(id: file.id, to: renameFileName.trimmingCharacters(in: .whitespacesAndNewlines))
                    sourceStore.reload()
                    reload()
                }
                renamingFile = nil
            }
            Button("取消", role: .cancel) { renamingFile = nil }
        }
        .confirmationDialog("删除批次？", isPresented: Binding(
            get: { deletingFile != nil },
            set: { if !$0 { deletingFile = nil } }
        ), titleVisibility: .visible) {
            Button("删除批次，书源一起移除", role: .destructive) {
                if let file = deletingFile {
                    let ids = sourceStore.sources.filter { $0.fileID == file.id }.map(\.id)
                    store.delete(file)
                    sourceStore.reload()
                    for id in ids { LocalSourceShelf.shared.removeBooks(ofSource: id) }
                    reload()
                }
                deletingFile = nil
            }
            Button("取消", role: .cancel) { deletingFile = nil }
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .alert("新建分组", isPresented: $showNewGroup) {
            TextField("分组名称", text: $newGroupName)
            Button("移动") {
                let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                Task { await batchMove(to: name) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("把已选的 \(selection.count) 个书源移动到新分组。")
        }
        .overlay {
            if busy {
                ProgressView().padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private var list: some View {
        List(selection: $selection) {
            Section {
                NavigationLink {
                    CaySourcesView()
                } label: {
                    Label("Cay 书源（.cay）", systemImage: "doc.text")
                }
            }
            Section {
                HStack {
                    Text("分组").font(.subheadline)
                    Spacer()
                    Menu {
                        Button("全部") { groupFilter = "全部" }
                        ForEach(Array(Set(sources.map(\.displayGroup))).sorted(), id: \.self) { group in
                            Button(group) { groupFilter = group }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(groupFilter)
                            Image(systemName: "chevron.up.chevron.down").font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text("\(filtered.count) 个书源")
                    Spacer()
                    Text("已启用 \(filtered.filter(\.enabled).count)")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
            } footer: {
                Text("共 \(filtered.count) 个书源，\(filtered.filter(\.enabled).count) 个已启用")
            }

            ForEach(grouped, id: \.0) { group, items in
                Section {
                    HStack(spacing: 8) {
                        Button {
                            if expandedGroups.contains(group) {
                                expandedGroups.remove(group)
                            } else {
                                expandedGroups.insert(group)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: expandedGroups.contains(group) ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Text("\(items.count) 个书源").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { items.allSatisfy(\.enabled) },
                            set: { enabled in setBundle(group, enabled: enabled, items: items) }
                        ))
                        .labelsHidden()
                        .tint(.green)
                        .controlSize(.small)
                        .accessibilityLabel("整批启用")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .contextMenu {
                        if let file = store.files.first(where: { $0.name == group }) {
                            Button {
                                renameFileName = file.name
                                renamingFile = file
                            } label: {
                                Label("重命名批次", systemImage: "pencil")
                            }
                            Menu("合并批次到本批") {
                                ForEach(store.files.filter { $0.id != file.id }) { other in
                                    Button(other.name) {
                                        store.merge([other], into: file)
                                        sourceStore.reload()
                                        reload()
                                        message = "已把「\(other.name)」合并进「\(file.name)」"
                                    }
                                }
                            }
                            Button(role: .destructive) {
                                deletingFile = file
                            } label: {
                                Label("删除批次", systemImage: "trash")
                            }
                        }
                    }

                    if !query.isEmpty || expandedGroups.contains(group) {
                        let limit = groupLimits[group] ?? 20
                        let visible = Array(items.prefix(limit))
                        ForEach(visible) { source in
                            row(source)
                                .tag(source.bookSourceUrl)
                                .onAppear {
                                    if source.bookSourceUrl == visible.last?.bookSourceUrl,
                                       visible.count < items.count {
                                        groupLimits[group] = limit + 20
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        Task { await delete(source) }
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                        if visible.count < items.count {
                            Button("加载更多（\(visible.count)/\(items.count)）") {
                                groupLimits[group] = limit + 20
                            }
                            .font(.caption)
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }

            Section {
                Button {
                    showFileImport = true
                } label: {
                    Label("从文件导入书源", systemImage: "doc.badge.plus")
                }
                Button {
                    Task { await enableAll() }
                } label: {
                    Label("启用全部书源", systemImage: "checkmark.circle")
                }
                Button {
                    showModules = true
                } label: {
                    Label("书源模块", systemImage: "puzzlepiece.extension")
                }
            } footer: {
                Text("本地书源只保存在本机；导入后默认启用，需要密钥的源会提示填写。")
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "名称、地址或分组")
        .environment(\.editMode, $editMode)
        .safeAreaInset(edge: .bottom) {
            if editMode.isEditing { batchBar }
        }
        .confirmationDialog("删除全部本地书源？", isPresented: $showDeleteAll, titleVisibility: .visible) {
            Button("全部删除", role: .destructive) { deleteAll() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会删除本机全部书源文件和书架里的对应网络书，操作不可恢复。")
        }
        .confirmationDialog("删除已选的 \(selection.count) 个书源？", isPresented: $showBatchDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await batchDelete() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会从本地书源 JSON 里移除这些条目，操作不可恢复。")
        }
    }

    private func row(_ source: BookSourceRow) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 24)
            Button {
                if !editMode.isEditing { openDetail(source) }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(source.bookSourceName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if source.requiresKey, !source.hasKey {
                            Image(systemName: "key.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                        }
                        if source.invalid {
                            Text("失效").font(.system(size: 10, weight: .semibold)).foregroundStyle(.red)
                        }
                        Text(source.type == "cay" || source.bookSourceUrl.hasPrefix("cay://") ? "Cay 孤岛" : (source.type == "webview" ? "WebView" : "规则"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Text(source.bookSourceUrl)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(editMode.isEditing)
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { source.enabled },
                set: { value in toggle(source, value) }
            ))
            .labelsHidden()
            .disabled(editMode.isEditing)
            Button {
                if !editMode.isEditing { openDetail(source) }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(width: 18, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(editMode.isEditing)
        }
        .padding(.vertical, 6)
        .contextMenu {
            Button {
                toggle(source, !source.enabled)
            } label: {
                Label(source.enabled ? "停用" : "启用", systemImage: source.enabled ? "pause.circle" : "play.circle")
            }
            Button {
                keySource = offline(source)
            } label: {
                Label(source.hasKey ? "修改密钥" : "填写密钥", systemImage: "key")
            }
            if !(offline(source)?.loginUrl ?? "").isEmpty {
                Button {
                    loginSource = offline(source)
                } label: {
                    Label("登录书源", systemImage: "person.crop.circle")
                }
            }
            Button {
                editingJSON = offline(source)
            } label: {
                Label("编辑 JSON", systemImage: "curlybraces")
            }
            Button {
                testingSource = offline(source)
            } label: {
                Label("测试搜索", systemImage: "magnifyingglass")
            }
            Button {
                UIPasteboard.general.string = source.bookSourceUrl
                message = "书源地址已复制"
            } label: {
                Label("复制书源地址", systemImage: "doc.on.doc")
            }
            Button(role: .destructive) {
                Task { await delete(source) }
            } label: {
                Label("删除书源", systemImage: "trash")
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Button(editMode.isEditing ? "完成" : "选择") {
                withAnimation(.easeInOut(duration: 0.15)) {
                    editMode = editMode.isEditing ? .inactive : .active
                    if !editMode.isEditing { selection.removeAll() }
                }
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                showOrder = true
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .accessibilityLabel("书源排序")
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Button {
                    showNewSource = true
                } label: {
                    Label("新建书源", systemImage: "plus")
                }
                Button {
                    showQRImport = true
                } label: {
                    Label("二维码导入", systemImage: "qrcode.viewfinder")
                }
                Button {
                    showFileImport = true
                } label: {
                    Label("从文件导入", systemImage: "doc.badge.plus")
                }
                Button {
                    urlText = ""
                    showURLImport = true
                } label: {
                    Label("URL 或粘贴 JSON", systemImage: "link.badge.plus")
                }
                Divider()
                Button {
                    showBatchTest = true
                } label: {
                    Label("测试书源", systemImage: "checkmark.seal")
                }
                Button {
                    showGroupManager = true
                } label: {
                    Label("管理分组", systemImage: "folder")
                }
                Button {
                    Task { await checkKeys() }
                } label: {
                    Label("检测书源密钥", systemImage: "key.viewfinder")
                }
                Button {
                    showBundleManager = true
                } label: {
                    Label("批次管理", systemImage: "shippingbox")
                }
                Button {
                    showModules = true
                } label: {
                    Label("书源模块", systemImage: "puzzlepiece.extension")
                }
                Button(role: .destructive) {
                    Task { await purgeInvalid() }
                } label: {
                    Label("清理失效书源", systemImage: "trash.slash")
                }
                Button(role: .destructive) {
                    showDeleteAll = true
                } label: {
                    Label("删除全部书源", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    private var batchBar: some View {
        HStack(spacing: 16) {
            Text("已选 \(selection.count)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Menu {
                Button("未分组") { Task { await batchMove(to: "") } }
                ForEach(groups, id: \.self) { group in
                    Button(group) { Task { await batchMove(to: group) } }
                }
                Button("新建分组…") {
                    newGroupName = ""
                    showNewGroup = true
                }
            } label: {
                Text("分组")
            }
            .disabled(selection.isEmpty)
            Button("启用") { Task { await batchSetEnabled(true) } }
                .disabled(selection.isEmpty)
            Button("停用") { Task { await batchSetEnabled(false) } }
                .disabled(selection.isEmpty)
            Button("删除", role: .destructive) { showBatchDelete = true }
                .disabled(selection.isEmpty)
        }
        .font(.subheadline)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var urlImportSheet: some View {
        NavigationStack {
            Form {
                Section("书源订阅链接") {
                    TextField("书源订阅地址", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section {
                    Text("支持阅读 3 的书源 JSON 地址；导入后会保存成本地书源文件。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        if let text = UIPasteboard.general.string,
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Task { await importText(text, name: "粘贴的书源.json") }
                        } else {
                            message = "剪贴板里没有 JSON 文本"
                        }
                    } label: {
                        Label("从剪贴板粘贴 JSON", systemImage: "doc.on.clipboard")
                    }
                }
            }
            .navigationTitle("导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showURLImport = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        Task { await importRemote() }
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    // MARK: - 密钥检测 / 失效清理

    private func checkKeys() async {
        let targets = sourceStore.sources.filter { $0.requiresKey }
        guard !targets.isEmpty else {
            message = "没有需要密钥的书源"
            return
        }
        busy = true
        var ok = 0
        var failed: [String] = []
        for source in targets {
            let result = await sourceStore.testSource(source, keyword: "斗罗大陆", markInvalid: true)
            if result.error == nil { ok += 1 } else { failed.append(source.name) }
        }
        busy = false
        reload()
        message = "密钥检测完成：\(ok) 个可用" + (failed.isEmpty ? "" : "，\(failed.count) 个失败：\(failed.prefix(3).joined(separator: "、"))")
    }

    private func deleteAll() {
        let ids = sourceStore.sources.map(\.id)
        for file in store.files { store.delete(file) }
        for id in ids { LocalSourceShelf.shared.removeBooks(ofSource: id) }
        sourceStore.reload()
        reload()
        message = "已删除全部书源"
    }

    private func purgeInvalid() async {
        let doomed = sourceStore.invalidSources()
        guard !doomed.isEmpty else {
            message = "没有检测到失效书源"
            return
        }
        for source in doomed {
            try? store.deleteSource(url: source.bookSourceUrl)
        }
        sourceStore.reload()
        reload()
        message = "已清理 \(doomed.count) 个失效书源"
    }

    // MARK: - 数据

    private func reload() {
        sources = LocalSourceManagerView.rows(from: sourceStore, store: store)
        loading = false
    }

    static func rows(from sourceStore: OfflineSourceStore, store: LocalSourcesStore) -> [BookSourceRow] {
        sourceStore.sources.map { source in
            BookSourceRow(
                bookSourceUrl: source.bookSourceUrl,
                bookSourceName: source.name,
                bookSourceGroup: source.group,
                bundle: source.fileName,
                enabled: sourceStore.isEnabled(source),
                type: source.isCaySource ? "cay" : (source.isWebViewSource ? "webview" : "rule"),
                invalid: sourceStore.isInvalid(source),
                hasKey: !OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty,
                requiresKey: source.requiresKey
            )
        }
    }

    private func offline(_ row: BookSourceRow) -> OfflineSource? {
        sourceStore.sources.first { $0.bookSourceUrl == row.bookSourceUrl }
    }

    private func openDetail(_ row: BookSourceRow) {
        detailSource = offline(row)
    }

    // MARK: - 行为

    private func toggle(_ source: BookSourceRow, _ value: Bool) {
        guard let item = offline(source) else { return }
        sourceStore.setEnabled(item, enabled: value)
        if let index = sources.firstIndex(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
            sources[index].enabled = value
        }
    }

    private func setBundle(_ name: String, enabled: Bool, items: [BookSourceRow]) {
        for row in items {
            if let item = offline(row) {
                sourceStore.setEnabled(item, enabled: enabled)
            }
        }
        reload()
        message = enabled ? "已启用「\(name)」" : "已停用「\(name)」"
    }

    private func enableAll() async {
        sourceStore.enableAllExecutable()
        reload()
        message = "已启用全部书源"
    }

    private func delete(_ source: BookSourceRow) async {
        do {
            try store.deleteSource(url: source.bookSourceUrl)
            sourceStore.reload()
            reload()
        } catch {
            message = error.localizedDescription
        }
    }

    private func batchDelete() async {
        let targets = sources.filter { selection.contains($0.bookSourceUrl) }
        guard !targets.isEmpty else { return }
        busy = true
        for source in targets {
            try? store.deleteSource(url: source.bookSourceUrl)
        }
        sourceStore.reload()
        reload()
        selection.removeAll()
        editMode = .inactive
        busy = false
        message = "已删除 \(targets.count) 个书源"
    }

    private func batchSetEnabled(_ enabled: Bool) async {
        let targets = sources.filter { selection.contains($0.bookSourceUrl) }
        guard !targets.isEmpty else { return }
        for row in targets {
            if let item = offline(row) { sourceStore.setEnabled(item, enabled: enabled) }
        }
        reload()
        selection.removeAll()
        editMode = .inactive
        message = enabled ? "已启用 \(targets.count) 个书源" : "已停用 \(targets.count) 个书源"
    }

    private func batchMove(to group: String) async {
        let targets = sources.filter { selection.contains($0.bookSourceUrl) }
        guard !targets.isEmpty else { return }
        busy = true
        for row in targets {
            try? store.moveSource(url: row.bookSourceUrl, to: group)
        }
        sourceStore.reload()
        reload()
        selection.removeAll()
        editMode = .inactive
        busy = false
        message = group.isEmpty ? "已移出分组" : "已移动到「\(group)」"
    }

    // MARK: - 导入

    private func importFile(_ url: URL) async {
        busy = true
        do {
            // Cay Source v1（.cay）：转到 Cay 书源存储，走「我的 → Cay 书源」入口的孤岛 UI。
            let scoped = url.startAccessingSecurityScopedResource()
            let data = try Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            if CaySourceFiles.looksLikeCay(data) {
                let added = try CaySourceFiles.importData(data)
                OfflineSourceStore.shared.reload()
                message = "已导入 \(added.count) 个 Cay 书源（统一搜索与「Cay 孤岛」页均可使用）"
                busy = false
                return
            }
            _ = try store.importFile(url: url)
            finishImport("已导入《\(url.lastPathComponent)》")
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func importRemote() async {
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, URL(string: text) != nil else {
            message = "链接不合法"
            return
        }
        busy = true
        do {
            let (data, name) = try await store.fetchRemoteData(urlString: text)
            if CaySourceFiles.looksLikeCay(data) {
                let added = try CaySourceFiles.importData(data)
                OfflineSourceStore.shared.reload()
                showURLImport = false
                message = "已导入 \(added.count) 个 Cay 书源（统一搜索与「Cay 孤岛」页均可使用）"
                busy = false
                return
            }
            let item = try store.importText(String(decoding: data, as: UTF8.self), name: name)
            showURLImport = false
            finishImport("已导入《\(item.name)》，\(item.count) 条")
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func importText(_ text: String, name: String) async {
        // Cay Source v1（.cay）：粘贴 JSON / 扫码得到的文本同样转存到 Cay 书源。
        if CaySourceFiles.looksLikeCayText(text) {
            do {
                let added = try CaySourceFiles.importData(Data(text.utf8))
                OfflineSourceStore.shared.reload()
                showURLImport = false
                message = "已导入 \(added.count) 个 Cay 书源（统一搜索与「Cay 孤岛」页均可使用）"
            } catch {
                message = error.localizedDescription
            }
            return
        }
        busy = true
        do {
            let item = try store.importText(text, name: name)
            showURLImport = false
            finishImport("已导入《\(item.name)》，\(item.count) 条")
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func importQR(_ code: String) async {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http://") || text.hasPrefix("https://") {
            busy = true
            do {
                let item = try await store.importRemote(urlString: text)
                showQRImport = false
                finishImport("已导入《\(item.name)》，\(item.count) 条")
            } catch {
                message = error.localizedDescription
            }
            busy = false
            return
        }
        var jsonText = text
        if text.hasPrefix("legado://"),
           let components = URLComponents(string: text),
           let raw = components.queryItems?.first(where: { $0.name == "src" })?.value {
            let decoded = raw.removingPercentEncoding ?? raw
            if let data = Data(base64Encoded: decoded),
               let string = String(data: data, encoding: .utf8) {
                jsonText = string
            } else {
                jsonText = decoded
            }
        }
        await importText(jsonText, name: "扫码导入的书源.json")
    }

    private func finishImport(_ text: String) {
        sourceStore.reload()
        reload()
        showBatchPromptIfNeeded()
        message = text
    }

    private func showBatchPromptIfNeeded() {
        if let keyless = sourceStore.sources.first(where: {
            $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
        }) {
            keySource = keyless
        }
    }
}
