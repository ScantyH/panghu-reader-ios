import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - 无后端主界面

struct LocalCoverView: View {
    let book: LocalBook
    let coverURL: URL?

    var body: some View {
        Group {
            if let url = coverURL {
                CachedCoverImage(url: url, name: book.title)
            } else {
                generated
            }
        }
    }

    private var generated: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(
                colors: [Color(red: 0.93, green: 0.87, blue: 0.74), Color(red: 0.85, green: 0.74, blue: 0.55)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "book.closed.fill")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Color.black.opacity(0.25))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text(book.title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.black.opacity(0.55))
                .lineLimit(3)
                .padding(8)
        }
    }
}

// MARK: - 本地阅读器

private struct LocalSourceImportPayload: Identifiable {
    let id = UUID()
    let items: [Any]
    let name: String
    /// 书源包里附带的替换规则（老格式没有，为空）。
    let attachedRules: [ReplaceRule]

    init(items: [Any], name: String, attachedRules: [ReplaceRule] = []) {
        self.items = items
        self.name = name
        self.attachedRules = attachedRules
    }
}

struct LocalSourcesView: View {
    @ObservedObject private var store = LocalSourcesStore.shared
    @ObservedObject private var sourceStore = OfflineSourceStore.shared
    @State private var importing = false
    @State private var showRemote = false
    @State private var remoteURL = ""
    @State private var busy = false
    @State private var editingSource: OfflineSource?
    @State private var expandedSourceGroups: Set<String> = []
    @State private var message: String?
    @State private var showPasteJSON = false
    @State private var pastedJSON = ""
    @State private var showQRImport = false
    @State private var pendingImport: LocalSourceImportPayload?
    @State private var query = ""
    @State private var groupFilter = "全部"
    @State private var renameFileID: String?
    @State private var renameFileText = ""
    @State private var renameSourceURL: String?
    @State private var renameSourceText = ""
    @State private var sourceLimits: [String: Int] = [:]
    @State private var loginSource: OfflineSource?
    @State private var movingSource: OfflineSource?
    @State private var moveGroup = ""
    @State private var deletingSource: OfflineSource?
    @State private var showBatch = false
    @State private var showNewSource = false
    @State private var showTestPicker = false
    @State private var showBatchTest = false
    @State private var exportURL: URL?
    @State private var showOrder = false
    @State private var showLocalGroupManager = false
    @State private var editingJSONSource: OfflineSource?
    @State private var testingSource: OfflineSource?

    var body: some View {
        List {
            Section {
                if store.files.isEmpty {
                    Text("还没有导入书源或订阅").foregroundStyle(.secondary)
                } else {
                    HStack {
                        Text("分组").font(.subheadline)
                        Spacer()
                        Menu {
                            Button("全部") { groupFilter = "全部" }
                            ForEach(Array(Set(sourceStore.sources.map { $0.group.isEmpty ? "未分组" : $0.group })).sorted(), id: \.self) { group in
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
                    ForEach(store.files) { item in
                        let sources = fileSources(item)
                        let visible = visibleSources(item)
                        let enabledCount = sources.filter { sourceStore.isEnabled($0) }.count
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !visible.isEmpty {
                            HStack(spacing: 10) {
                                Button {
                                    if expandedSourceGroups.contains(item.id) {
                                        expandedSourceGroups.remove(item.id)
                                    } else {
                                        expandedSourceGroups.insert(item.id)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: expandedSourceGroups.contains(item.id) ? "chevron.down" : "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 12)
                                        Image(systemName: "shippingbox")
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                            Text("\(sources.count) 个书源 · \(enabledCount) 个已启用")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { !sources.isEmpty && sources.allSatisfy { sourceStore.isEnabled($0) } },
                                    set: { setFileEnabled(item, enabled: $0) }
                                ))
                                .labelsHidden()
                                .disabled(sources.isEmpty)
                                Menu {
                                    Button {
                                        renameFileID = item.id
                                        renameFileText = item.name
                                    } label: {
                                        Label("重命名批次", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        let removedIDs = sourceStore.sources
                                            .filter { $0.fileID == item.id }
                                            .map(\.id)
                                        store.delete(item)
                                        OfflineSourceStore.shared.reload()
                                        for id in removedIDs {
                                            LocalSourceShelf.shared.removeBooks(ofSource: id)
                                        }
                                    } label: {
                                        Label("删除批次", systemImage: "trash")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                            if expandedSourceGroups.contains(item.id) || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                let limit = sourceLimits[item.id] ?? 20
                                let shown = Array(visible.prefix(limit))
                                ForEach(shown) { source in
                                    sourceRow(source)
                                        .onAppear {
                                            if source.bookSourceUrl == shown.last?.bookSourceUrl,
                                               shown.count < visible.count {
                                                sourceLimits[item.id] = limit + 20
                                            }
                                        }
                                }
                                if shown.count < visible.count {
                                    Button("加载更多（\(shown.count)/\(visible.count)）") {
                                        sourceLimits[item.id] = limit + 20
                                    }
                                    .font(.caption)
                                    .frame(maxWidth: .infinity)
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("书源")
            } footer: {
                Text("共 \(store.files.count) 个批次、\(sourceStore.sources.count) 个书源，\(sourceStore.enabledSources.count) 个已启用。点批次展开。")
            }

            Section {
                Button {
                    importing = true
                } label: {
                    Label("从文件导入 JSON", systemImage: "doc.badge.plus")
                }
                Button {
                    showRemote = true
                } label: {
                    Label("从订阅地址导入", systemImage: "link")
                }
                .disabled(busy)
                Button {
                    pastedJSON = ""
                    showPasteJSON = true
                } label: {
                    Label("粘贴 JSON 文本", systemImage: "doc.on.clipboard")
                }
                Button {
                    showQRImport = true
                } label: {
                    Label("扫码 / 相册导入", systemImage: "qrcode.viewfinder")
                }
            } header: {
                Text("导入")
            } footer: {
                Text("如果 iCloud 里的 JSON 是灰色不可选，先在「文件」App 中打开/下载它；也可以长按/分享 JSON → 胖虎阅读，App 会自动导入；还可以复制 JSON 文本后用「粘贴 JSON 文本」。")
            }
        }
        .navigationTitle("书源")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索书源")
        .toolbar {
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
                        importing = true
                    } label: {
                        Label("从文件导入", systemImage: "doc.badge.plus")
                    }
                    Button {
                        remoteURL = ""
                        showRemote = true
                    } label: {
                        Label("URL 或粘贴 JSON", systemImage: "link.badge.plus")
                    }
                    Divider()
                    Button {
                        showTestPicker = true
                    } label: {
                        Label("测试书源", systemImage: "checkmark.seal")
                    }
                    Button {
                        showBatchTest = true
                    } label: {
                        Label("批量检测", systemImage: "checkmark.seal.fill")
                    }
                    Button {
                        showLocalGroupManager = true
                    } label: {
                        Label("管理分组", systemImage: "folder")
                    }
                    Button {
                        showOrder = true
                    } label: {
                        Label("书源排序", systemImage: "arrow.up.arrow.down")
                    }
                    Button {
                        exportSources()
                    } label: {
                        Label("导出书源文件", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .navigationBarLeading) {
                Button("选择") {
                    showBatch = true
                }
            }
        }
        .sheet(isPresented: $importing) {
            MultiDocumentPicker { urls in
                importing = false
                var items: [Any] = []
                var packRules: [ReplaceRule] = []
                var failed: [String] = []
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        let json = try JSONSerialization.jsonObject(with: data)
                        let (parsed, rules) = SourcePack.split(json)
                        if parsed.isEmpty { failed.append(url.lastPathComponent) }
                        items.append(contentsOf: parsed)
                        packRules.append(contentsOf: rules)
                    } catch {
                        failed.append(url.lastPathComponent)
                    }
                }
                guard !items.isEmpty else {
                    message = failed.isEmpty ? "文件里没有可导入的书源" : "读取失败：\(failed.joined(separator: "、"))"
                    return
                }
                let payload = LocalSourceImportPayload(items: items, name: urls.count == 1 ? (urls.first?.lastPathComponent ?? "导入的书源.json") : "导入的书源（\(urls.count) 个文件）", attachedRules: SourcePack.deduped(packRules))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    pendingImport = payload
                }
                if !failed.isEmpty {
                    message = "部分文件读取失败：\(failed.joined(separator: "、"))"
                }
            } onCancel: {
                importing = false
            }
        }
        .sheet(item: $editingSource) { source in
            OfflineSourceVarsView(source: source)
        }
        .sheet(item: $loginSource) { source in
            LocalSourceLoginView(source: source)
        }
        .sheet(isPresented: $showBatch) {
            LocalSourceBatchView()
        }
        .sheet(isPresented: Binding(
            get: { renameSourceURL != nil },
            set: { if !$0 { renameSourceURL = nil } }
        )) {
            NavigationStack {
                Form {
                    TextField("书源名称", text: $renameSourceText)
                }
                .navigationTitle("重命名书源")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { renameSourceURL = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            if let url = renameSourceURL {
                                do {
                                    try store.renameSource(url: url, to: renameSourceText)
                                    OfflineSourceStore.shared.reload()
                                } catch {
                                    message = error.localizedDescription
                                }
                            }
                            renameSourceURL = nil
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showNewSource) {
            LocalNewSourceView()
        }
        .sheet(isPresented: Binding(
            get: { renameFileID != nil },
            set: { if !$0 { renameFileID = nil } }
        )) {
            NavigationStack {
                Form {
                    TextField("批次名称", text: $renameFileText)
                }
                .navigationTitle("重命名批次")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { renameFileID = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            if let id = renameFileID { store.renameFile(id: id, to: renameFileText) }
                            renameFileID = nil
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showTestPicker) {
            LocalSourceTestPickerView()
        }
        .sheet(isPresented: $showBatchTest) {
            LocalBatchTestView()
        }
        .sheet(isPresented: $showOrder) {
            LocalSourceOrderView()
        }
        .sheet(item: Binding(
            get: { exportURL.map(ExportURL.init) },
            set: { if $0 == nil { exportURL = nil } }
        )) { item in
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up").font(.system(size: 38)).foregroundStyle(.secondary)
                Text("书源文件已生成").font(.headline)
                ShareLink(item: item.url) {
                    Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                        .padding(.horizontal, 18).padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showLocalGroupManager) {
            LocalSourceGroupManagerView()
        }
        .sheet(item: $editingJSONSource) { source in
            LocalSourceEditorView(source: source)
        }
        .sheet(item: $testingSource) { source in
            LocalSourceTestView(source: source)
        }
        .sheet(item: $movingSource) { source in
            NavigationStack {
                Form {
                    Section("目标分组") {
                        TextField("分组名称（留空为未分组）", text: $moveGroup)
                    }
                    Section {
                        Text("会直接改写本地书源 JSON 的 bookSourceGroup，并刷新本地书源。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("移动书源")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { movingSource = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            do {
                                try store.moveSource(url: source.bookSourceUrl, to: moveGroup.trimmingCharacters(in: .whitespacesAndNewlines))
                                sourceStore.reload()
                                message = "已移动到「\(moveGroup.isEmpty ? "未分组" : moveGroup)」"
                                movingSource = nil
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .confirmationDialog("删除书源「\(deletingSource?.name ?? "")」？", isPresented: Binding(
            get: { deletingSource != nil },
            set: { if !$0 { deletingSource = nil } }
        ), titleVisibility: .visible) {
            Button("删除书源", role: .destructive) {
                guard let source = deletingSource else { return }
                do {
                    try store.deleteSource(url: source.bookSourceUrl)
                    sourceStore.reload()
                    LocalSourceShelf.shared.removeBooks(ofSource: source.bookSourceUrl)
                    message = "已删除书源「\(source.name)」"
                } catch {
                    message = error.localizedDescription
                }
                deletingSource = nil
            }
            Button("取消", role: .cancel) { deletingSource = nil }
        } message: {
            Text("会从本地书源 JSON 文件中移除这一条，其他书源不受影响。")
        }
        .sheet(isPresented: $showRemote) {
            NavigationStack {
                Form {
                    Section("订阅地址") {
                        TextField("订阅地址", text: $remoteURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    Section {
                        Button("从剪贴板粘贴 JSON") {
                            showRemote = false
                            pastedJSON = UIPasteboard.general.string ?? ""
                            showPasteJSON = true
                        }
                    }
                }
                .navigationTitle("导入订阅")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showRemote = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(busy ? "导入中…" : "导入") {
                            Task { await importRemote() }
                        }
                        .disabled(busy || remoteURL.isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showPasteJSON) {
            NavigationStack {
                VStack(spacing: 0) {
                    TextEditor(text: $pastedJSON)
                        .font(.system(.footnote, design: .monospaced))
                        .padding(12)
                    HStack {
                        Button("从剪贴板粘贴") {
                            pastedJSON = UIPasteboard.general.string ?? ""
                        }
                        Spacer()
                        Text("\(pastedJSON.count) 字符")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .navigationTitle("粘贴书源 JSON")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showPasteJSON = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入") {
                            do {
                                guard let data = pastedJSON.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                                      let json = try? JSONSerialization.jsonObject(with: data) else {
                                    throw LocalLibraryError.message("粘贴内容不是有效 JSON")
                                }
                                let (items, packRules) = SourcePack.split(json)
                                guard !items.isEmpty else {
                                    throw LocalLibraryError.message("没有可导入的书源")
                                }
                                let payload = LocalSourceImportPayload(items: items, name: "粘贴的书源.json", attachedRules: packRules)
                                showPasteJSON = false
                                pastedJSON = ""
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                    pendingImport = payload
                                }
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                        .disabled(pastedJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .sheet(isPresented: $showQRImport) {
            QRCodeImportView { code in
                Task { await importFromQR(code) }
            }
        }
        .sheet(item: $pendingImport) { payload in
            SourceImportPreview(
                items: payload.items,
                existingURLs: Set(sourceStore.sources.map(\.bookSourceUrl)),
                sourceLabel: payload.name,
                attachedRules: payload.attachedRules
            ) { chosen, rules in
                do {
                    let item = try store.importObjects(chosen, name: payload.name)
                    // 附带的替换规则：只加本机没有的名字，不覆盖已有同名规则。
                    var extraMessage = ""
                    if !rules.isEmpty {
                        let localRules = rules.map {
                            LocalReplaceRule(id: UUID().uuidString, name: $0.name, pattern: $0.pattern, replacement: $0.replacement, isRegex: $0.isRegex)
                        }
                        let added = LocalReplaceRulesStore.shared.mergeImported(localRules)
                        let urls = chosen.compactMap { ($0 as? [String: Any])?["bookSourceUrl"] as? String }
                        SourcePack.recordAttachedRules(rules.map(\.name), forSourceURLs: urls)
                        if added > 0 {
                            extraMessage = "，同时导入 \(added) 条替换规则"
                            if added < rules.count { extraMessage += "（\(rules.count - added) 条同名已跳过）" }
                        } else {
                            extraMessage = "，附带的替换规则都已存在"
                        }
                    }
                    finishImport(item, extraMessage: extraMessage)
                } catch {
                    message = error.localizedDescription
                }
            }
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private func importFromQR(_ code: String) async {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        do {
            if text.hasPrefix("http://") || text.hasPrefix("https://") {
                let item = try await store.importRemote(urlString: text)
                finishImport(item)
            } else {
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
                guard let data = jsonText.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) else {
                    throw LocalLibraryError.message("二维码内容不是有效 JSON")
                }
                let (items, packRules) = SourcePack.split(json)
                guard !items.isEmpty else {
                    throw LocalLibraryError.message("二维码里没有可导入的书源")
                }
                showQRImport = false
                let payload = LocalSourceImportPayload(items: items, name: "扫码导入的书源.json", attachedRules: packRules)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    pendingImport = payload
                }
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func finishImport(_ item: LocalSourceFile, extraMessage: String = "") {
        OfflineSourceStore.shared.reload()
        // 刚导入的书源直接启用，避免历史 enabledIDs 里没有它们导致搜索 0 结果。
        OfflineSourceStore.shared.enableAllExecutable()
        if let keySource = sourceStore.sources.first(where: {
            $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
        }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                editingSource = keySource
            }
            message = "已保存《\(item.name)》，\(item.count) 条\(extraMessage)；该源需要密钥，请填写后使用"
        } else {
            message = "已保存《\(item.name)》，\(item.count) 条\(extraMessage)"
        }
    }

    private func fileSources(_ item: LocalSourceFile) -> [OfflineSource] {
        sourceStore.orderedSources(in: sourceStore.sources.filter { $0.fileID == item.id })
    }

    private func visibleSources(_ item: LocalSourceFile) -> [OfflineSource] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return fileSources(item).filter { source in
            if groupFilter != "全部",
               (source.group.isEmpty ? "未分组" : source.group) != groupFilter {
                return false
            }
            guard !key.isEmpty else { return true }
            return source.name.localizedCaseInsensitiveContains(key)
                || source.bookSourceUrl.localizedCaseInsensitiveContains(key)
                || source.group.localizedCaseInsensitiveContains(key)
        }
    }

    private func setFileEnabled(_ item: LocalSourceFile, enabled: Bool) {
        for source in sourceStore.sources where source.fileID == item.id {
            sourceStore.setEnabled(source, enabled: enabled)
        }
    }

    private struct ExportURL: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    private func exportSources() {
        let objects = sourceStore.sources.compactMap { source -> [String: Any]? in
            guard let data = source.rawJSON.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        // 规则随源走：本地替换规则一起打进包，导入时按名合并、不覆盖同名规则。
        let localRules = LocalReplaceRulesStore.shared.rules.map {
            ReplaceRule(name: $0.name, pattern: $0.pattern, replacement: $0.replacement, isRegex: $0.isRegex)
        }
        let pack = SourcePack.pack(sources: objects, rules: localRules)
        guard let data = try? JSONSerialization.data(withJSONObject: pack, options: [.prettyPrinted, .sortedKeys]) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("panghu-sources.json")
        do {
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch {
            message = error.localizedDescription
        }
    }

    private var sourceGroups: [(String, [OfflineSource])] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = groupFilter
        let filtered = sourceStore.sources.filter { source in
            if group != "全部", (source.group.isEmpty ? "未分组" : source.group) != group { return false }
            guard !key.isEmpty else { return true }
            return source.name.localizedCaseInsensitiveContains(key)
                || source.bookSourceUrl.localizedCaseInsensitiveContains(key)
                || source.group.localizedCaseInsensitiveContains(key)
        }
        return Dictionary(grouping: filtered, by: { $0.group.isEmpty ? "未分组" : $0.group })
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
    }

    private func setAllEnabled(_ enabled: Bool) {
        for source in sourceStore.sources {
            sourceStore.setEnabled(source, enabled: enabled)
        }
        message = enabled ? "已启用全部书源" : "已停用全部书源"
    }

    private func sourceRow(_ source: OfflineSource) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name).font(.subheadline).lineLimit(1)
                Text(source.group.isEmpty ? "未分组" : source.group)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if source.requiresKey,
               OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
                Text("需要密钥")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
            Spacer()
            if !source.loginUrl.isEmpty {
                Button {
                    loginSource = source
                } label: {
                    Image(systemName: "person.crop.circle").font(.footnote)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("登录书源")
            }
            Button {
                editingSource = source
            } label: {
                Image(systemName: "key").font(.footnote)
            }
            .buttonStyle(.borderless)
            Toggle("", isOn: Binding(
                get: { sourceStore.isEnabled(source) },
                set: { enabled in
                    sourceStore.setEnabled(source, enabled: enabled)
                    if enabled, source.requiresKey,
                       OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty {
                        editingSource = source
                    }
                }
            ))
            .labelsHidden()
            .disabled(!source.isExecutable)
            NavigationLink {
                LocalSourceDetailView(source: source)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.borderless)
        }
        .contextMenu {
            Button {
                renameSourceURL = source.bookSourceUrl
                renameSourceText = source.name
            } label: {
                Label("重命名书源", systemImage: "pencil")
            }
            Button {
                editingJSONSource = source
            } label: {
                Label("编辑 JSON", systemImage: "curlybraces")
            }
            Button {
                testingSource = source
            } label: {
                Label("测试搜索", systemImage: "magnifyingglass")
            }
            Button {
                moveGroup = source.group
                movingSource = source
            } label: {
                Label("移动到分组", systemImage: "folder")
            }
            Button(role: .destructive) {
                deletingSource = source
            } label: {
                Label("删除书源", systemImage: "trash")
            }
        }
    }

    private func importRemote() async {
        busy = true
        do {
            let (data, name) = try await store.fetchRemoteData(urlString: remoteURL)
            let json = try JSONSerialization.jsonObject(with: data)
            let (items, packRules) = SourcePack.split(json)
            guard !items.isEmpty else {
                throw LocalLibraryError.message("订阅里没有可导入的书源")
            }
            showRemote = false
            let payload = LocalSourceImportPayload(items: items, name: name, attachedRules: packRules)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                pendingImport = payload
            }
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func dateText(_ stamp: Double) -> String {
        SharedDateFormatters.monthDayTime(Date(timeIntervalSince1970: stamp))
    }
}