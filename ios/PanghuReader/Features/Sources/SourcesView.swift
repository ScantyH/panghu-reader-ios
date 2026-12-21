import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SourcesView: View {
    @EnvironmentObject private var session: Session
    @State private var sources: [BookSourceRow] = []
    @State private var loading = true
    @State private var error: String?
    @State private var message: String?
    @State private var showURLImport = false
    @State private var showFileImport = false
    @State private var showQRImport = false
    @State private var pendingImport: SourceImportPayload?
    @State private var expandedGroups: Set<String> = []
    @State private var showBatchTest = false
    @State private var exportURL: URL?
    @State private var urlText = ""
    @State private var busy = false
    /// 忙碌遮罩上显示的真实进度文案（如密钥检测进行中）。
    @State private var busyMessage: String?
    @State private var query = ""
    @State private var groupFilter = "全部"
    @State private var groupLimits: [String: Int] = [:]
    @State private var detailSource: BookSourceRow?
    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<String>()
    @State private var showBatchDelete = false
    /// 待确认删除的单个书源（左滑 / 长按菜单）：与批量删除一样先弹确认框。
    @State private var deleteTarget: BookSourceRow?
    @State private var editingSource: BookSourceRow?
    @State private var debuggingSource: BookSourceRow?
    @State private var showNewGroup = false
    @State private var newGroupName = ""
    @State private var showGroupManager = false
    @State private var showBundleManager = false
    @State private var showDeleteAll = false
    @State private var showOrder = false
    @State private var showNewSource = false
    @State private var keyPromptSource: BookSourceRow?
    @State private var keyQueue: [BookSourceRow] = []
    /// 每个书源地址上未完成的开关请求：新拨动先取消旧请求，
    /// 慢请求回包不再覆盖后拨动的状态。
    @State private var toggleTasks: [String: Task<Void, Never>] = [:]
    /// PF-14：load() 进行中任务复用与 generation 令牌：
    /// 并发的 load() 只拉一次，旧响应不覆盖新状态。
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration = 0
    /// PF-31：每个批次上未完成的整批开关请求，新拨动先取消旧请求。
    @State private var bundleTasks: [String: Task<Void, Never>] = [:]
    /// PF-29：密钥检测任务句柄（取消用）与进度：带密钥书源总数、开始时间。
    @State private var checkKeysTask: Task<Void, Never>?
    @State private var keyCheckTotal = 0
    @State private var keyCheckStartedAt: Date?
    /// PF-30：导入任务句柄（取消用）。
    @State private var importTask: Task<Void, Never>?

    /// PF-41：分组/过滤/启用数的缓存值，只在 sources/query/groupFilter
    /// 变化时重算，不再每次 body 求值全量分组 + 两次字符串排序。
    @State private var cachedGroups: [String] = []
    @State private var cachedFiltered: [BookSourceRow] = []
    @State private var cachedGrouped: [(String, [BookSourceRow])] = []
    @State private var cachedEnabledCount = 0

    private var groups: [String] { cachedGroups }
    private var filtered: [BookSourceRow] { cachedFiltered }
    private var grouped: [(String, [BookSourceRow])] { cachedGrouped }
    private var enabledCount: Int { cachedEnabledCount }

    private func recomputeSources() {
        cachedGroups = Array(Set(sources.map(\.bookSourceGroup).filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = groupFilter
        cachedFiltered = sources.filter { source in
            if group != "全部", source.displayGroup != group { return false }
            guard !key.isEmpty else { return true }
            return source.bookSourceName.localizedCaseInsensitiveContains(key)
                || source.bookSourceUrl.localizedCaseInsensitiveContains(key)
                || source.bookSourceGroup.localizedCaseInsensitiveContains(key)
                || source.bundle.localizedCaseInsensitiveContains(key)
        }
        cachedGrouped = Dictionary(grouping: cachedFiltered, by: { $0.displayGroup })
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value.sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }) }
        cachedEnabledCount = sources.filter(\.enabled).count
    }

    var body: some View {
        midView
        .sheet(isPresented: $showNewSource) {
            NewSourceView { await load(force: true) }
        }
        .sheet(isPresented: $showOrder) {
            SourceOrderView(sources: sources) { await load(force: true) }
        }
        .sheet(isPresented: $showBundleManager) {
            SourceBundleManagerView(
                bundles: Array(Set(sources.map { $0.bundle.isEmpty ? "未归类" : $0.bundle })).sorted(),
                count: { name in sources.filter { ($0.bundle.isEmpty ? "未归类" : $0.bundle) == name }.count },
                onChanged: { await load(force: true) }
            )
        }
        .confirmationDialog("删除全部书源？", isPresented: $showDeleteAll, titleVisibility: .visible) {
            Button("删除全部", role: .destructive) { Task { await deleteAllSources() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会删除服务端全部书源，操作不可恢复。")
        }
        .sheet(isPresented: $showGroupManager) {
            SourceGroupManagerView(
                groups: groups,
                count: { group in sources.filter { $0.bookSourceGroup == group }.count },
                onRename: { old, new in await renameGroup(old, to: new) },
                onDelete: { group in await deleteGroup(group) }
            )
        }
        .sheet(isPresented: $showFileImport) {
            MultiDocumentPicker { urls in
                importFiles(urls)
            } onCancel: {
                showFileImport = false
            }
        }
        .sheet(isPresented: $showBatchTest) {
            BatchTestView(sources: sources)
        }
        .sheet(isPresented: Binding(
            get: { exportURL != nil },
            set: { if !$0 { exportURL = nil } }
        )) {
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.secondary)
                Text("书源文件已生成").font(.headline)
                if let exportURL {
                    Text(exportURL.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ShareLink(item: exportURL) {
                        Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.primary)
                }
            }
            .padding(28)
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
    }

    /// 文件导入：解析放后台线程，主线程只接结果弹预览。
    private func importFiles(_ urls: [URL]) {
        showFileImport = false
        Task {
            // PF-30：解析移到后台线程（Task.detached），主线程只接
            // 结果弹预览。大文件/多文件不再卡界面。
            // 多个文件合并成一次预览：以前每个文件各约 0.4 秒后写 pendingImport，
            // 后面的会覆盖前面的，用户最终只看到最后一个文件，前面静默丢失。
            let parsed = await Task.detached(priority: .userInitiated) {
                var allItems: [Any] = []
                var allRules: [ReplaceRule] = []
                var labels: [String] = []
                var failed: [String] = []
                for url in urls {
                    do {
                        let (items, rules) = try Self.parseImportFile(url)
                        allItems.append(contentsOf: items)
                        allRules.append(contentsOf: rules)
                        labels.append(url.lastPathComponent)
                    } catch {
                        failed.append(url.lastPathComponent)
                    }
                }
                return (allItems, SourcePack.deduped(allRules), labels, failed)
            }.value
            let (allItems, allRules, labels, failed) = parsed
            if !allItems.isEmpty {
                let label: String
                if labels.count == 1 {
                    label = labels[0]
                } else {
                    label = "\(labels.count) 个文件，共 \(allItems.count) 个书源"
                }
                pendingImport = SourceImportPayload(items: allItems, label: label, attachedRules: allRules)
            }
            if !failed.isEmpty {
                message = "以下文件没有解析出书源，已跳过：\(failed.joined(separator: "、"))"
            } else if allItems.isEmpty {
                message = "所选文件里没有可导入的书源"
            }
        }
    }

    /// body 的中段：前半部分弹窗；再拆一层，给类型检查减负。
    private var midView: some View {
        baseView
            .sheet(isPresented: $showURLImport) { urlImportSheet }
            .sheet(isPresented: $showQRImport) { qrImportSheet }
            .sheet(item: $pendingImport) { payload in importPreview(for: payload) }
            .sheet(item: $editingSource) { source in
                NavigationStack {
                    SourceEditorView(source: source)
                }
            }
            .sheet(item: $debuggingSource) { source in
                NavigationStack {
                    SourceDebugView(source: source)
                }
            }
            .sheet(item: $keyPromptSource, onDismiss: { nextKeyPrompt() }) { source in
                keyPromptSheet(for: source)
            }
    }

    private var qrImportSheet: some View {
        QRCodeImportView { code in
            Task { await importFromQR(code) }
        }
    }

    private func importPreview(for payload: SourceImportPayload) -> some View {
        SourceImportPreview(
            items: payload.items,
            existingURLs: Set(sources.map(\.bookSourceUrl)),
            sourceLabel: payload.label,
            attachedRules: payload.attachedRules
        ) { chosen, rules in
            importTask = Task { await performImport(chosen, attachedRules: rules) }
            }
    }

    private func keyPromptSheet(for source: BookSourceRow) -> some View {
        SourceKeyPromptView(
            source: source,
            onSave: { key in
                Task {
                    if let client = session.client {
                        try? await client.setSourceKey(url: source.bookSourceUrl, key: key)
                        await load(force: true)
                    }
                    keyPromptSource = nil
                }
            },
            onCancel: {
                Task {
                    if let client = session.client {
                        try? await client.setSourceEnabled(url: source.bookSourceUrl, enabled: false)
                        replaceSource(source.bookSourceUrl, enabled: false)
                    }
                    message = "《\(source.bookSourceName)》未填写密钥，已停用"
                    keyPromptSource = nil
                }
            }
        )
    }

    /// body 的前半段：内容区 + 导航 + 前半部分弹窗；拆出来给类型检查减负。
    private var baseView: some View {
        Group {
            if loading && sources.isEmpty {
                ProgressView()
            } else if let error, sources.isEmpty {
                ErrorState(message: error) { Task { await load(force: true) } }
            } else {
                list
            }
        }
        .navigationTitle("书源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task { await load() }
        .refreshable { await load(force: true) }
        .onChange(of: sources) { _, _ in recomputeSources() }
        .onChange(of: query) { _, _ in recomputeSources() }
        .onChange(of: groupFilter) { _, _ in recomputeSources() }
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
                        if isBundle(group, items: items) {
                            Toggle("", isOn: Binding(
                                get: { allEnabled(items) },
                                set: { enabled in
                                    setBundle(group, enabled: enabled)
                                }
                            ))
                            .labelsHidden()
                            .tint(.green)
                            .controlSize(.small)
                            .accessibilityLabel("整批启用")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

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
                                        deleteTarget = source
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
                Button(role: .destructive) {
                    Task { await purgeInvalid() }
                } label: {
                    Label("清理已标记失效的书源", systemImage: "trash.slash")
                }
                .disabled(sources.allSatisfy { !$0.invalid })
            } footer: {
                Text("在书源详情里「检测可用性」后，失效的源会带红色标记，可在这里一次清掉。")
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "名称、地址或分组")
        .environment(\.editMode, $editMode)
        .safeAreaInset(edge: .bottom) {
            if editMode.isEditing { batchBar }
        }
        .confirmationDialog("删除已选的 \(selection.count) 个书源？", isPresented: $showBatchDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await batchDelete() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后需要重新导入才能恢复。")
        }
        .confirmationDialog("删除书源「\(deleteTarget?.bookSourceName ?? "")」？", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        ), titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let target = deleteTarget { Task { await delete(target) } }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("删除后需要重新导入才能恢复。")
        }
        .navigationDestination(item: $detailSource) { source in
            SourceDetailView(source: source)
        }
        .overlay {
            if busy {
                VStack(spacing: 10) {
                    ProgressView()
                    if let busyMessage {
                        Text(busyMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let startedAt = keyCheckStartedAt {
                        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                            Text("已用 \(Int(context.date.timeIntervalSince(startedAt))) 秒")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if checkKeysTask != nil || importTask != nil {
                        Button("取消", role: .destructive) {
                            checkKeysTask?.cancel()
                            importTask?.cancel()
                        }
                        .font(.footnote)
                    }
                }
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func row(_ source: BookSourceRow) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 24)
            Button {
                if !editMode.isEditing { detailSource = source }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(source.bookSourceName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if source.invalid {
                            Text("失效")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.red)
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
                if !editMode.isEditing { detailSource = source }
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
                Task { await toggle(source, !source.enabled) }
            } label: {
                Label(source.enabled ? "停用" : "启用", systemImage: source.enabled ? "pause.circle" : "play.circle")
            }
            Button {
                editingSource = source
            } label: {
                Label("编辑 JSON", systemImage: "curlybraces")
            }
            Button {
                debuggingSource = source
            } label: {
                Label("分阶段调试", systemImage: "ladybug")
            }
            Button {
                UIPasteboard.general.string = source.bookSourceUrl
                message = "书源地址已复制"
            } label: {
                Label("复制书源地址", systemImage: "doc.on.doc")
            }
            Button(role: .destructive) {
                deleteTarget = source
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
                    checkKeysTask = Task { await checkKeys() }
                } label: {
                    Label("检测书源密钥", systemImage: "key.viewfinder")
                }
                Button {
                    Task { await exportSources() }
                } label: {
                    Label("导出书源文件", systemImage: "square.and.arrow.up")
                }
                Button {
                    showGroupManager = true
                } label: {
                    Label("管理分组", systemImage: "folder")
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
                    Text("支持阅读 3 的书源 JSON 地址；导入后会追加到现有书源。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        Task {
                            await importFromClipboard()
                            showURLImport = false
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
                        Task { await importFromURL() }
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    // MARK: - 行为

    /// PF-14：内存缓存 + load(force:)。非强制且已有列表时直接用缓存，
    /// 不再全量重拉；仅下拉刷新、首次进入、导入/删源/密钥检测等明确
    /// 需要新鲜数据的调用方传 force: true。开关与批量操作成功后只做
    /// 本地增量更新（见各操作函数），失败时回滚并提示。
    private func load(force: Bool = false) async {
        if !force, !sources.isEmpty { return }
        if let task = loadTask {
            await task.value
            return
        }
        let task = Task { await performLoad() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func performLoad() async {
        guard let client = session.client else {
            loading = false
            error = "未连接后端"
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        loading = true
        error = nil
        do {
            let fetched = try await client.sourceList()
            guard generation == loadGeneration else { return }
            sources = fetched
        } catch {
            guard generation == loadGeneration else { return }
            if sources.isEmpty {
                self.error = error.localizedDescription
            } else {
                // 已有列表时保留旧列表，只提示一次，不整页弹错。
                message = error.localizedDescription
            }
        }
        if generation == loadGeneration { loading = false }
    }

    /// 本地增量更新：BookSourceRow 除 enabled 外都是 let，改分组等字段
    /// 时整体替换该行。失败回滚时用同一方法拨回原值。
    private func replaceSource(_ url: String, group: String? = nil, enabled: Bool? = nil) {
        guard let index = sources.firstIndex(where: { $0.bookSourceUrl == url }) else { return }
        let old = sources[index]
        sources[index] = BookSourceRow(
            bookSourceUrl: old.bookSourceUrl,
            bookSourceName: old.bookSourceName,
            bookSourceGroup: group ?? old.bookSourceGroup,
            bundle: old.bundle,
            enabled: enabled ?? old.enabled,
            type: old.type,
            invalid: old.invalid,
            hasKey: old.hasKey,
            requiresKey: old.requiresKey
        )
    }

    private func toggle(_ source: BookSourceRow, _ value: Bool) {
        guard let client = session.client else { return }
        // 同一书源快速连点：取消前一次未完成的请求，只保留最新一次；
        // 完成（无论成功失败）后都重载列表，以服务端状态为准。
        toggleTasks[source.bookSourceUrl]?.cancel()
        if let index = sources.firstIndex(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
            sources[index].enabled = value
        }
        let url = source.bookSourceUrl
        let task = Task {
            do {
                try await client.setSourceEnabled(url: url, enabled: value)
                guard !Task.isCancelled else { return }
                // PF-31：成功只做本地确认（拨动时已乐观更新），不再全量重拉。
            } catch {
                // 被新拨动取消的旧请求不报错、不回滚。
                guard !Task.isCancelled else { return }
                if let index = sources.firstIndex(where: { $0.bookSourceUrl == url }) {
                    sources[index].enabled = !value
                }
                self.message = error.localizedDescription
                await load(force: true)
            }
        }
        toggleTasks[url] = task
    }

    private func allEnabled(_ items: [BookSourceRow]) -> Bool {
        items.allSatisfy(\.enabled)
    }

    private func isBundle(_ group: String, items: [BookSourceRow]) -> Bool {
        items.contains { !$0.bundle.isEmpty && $0.bundle == group }
    }

    /// PF-31：整批开关补乐观更新 + 按批次名取消旧任务。成功只做本地
    /// 确认，不全量重拉；失败拨回整组原值并提示，再强制重拉一次校准。
    private func setBundle(_ name: String, enabled: Bool) {
        guard let client = session.client else { return }
        bundleTasks[name]?.cancel()
        let targets = sources.filter { $0.bundle == name }
        let previous = Dictionary(uniqueKeysWithValues: targets.map { ($0.bookSourceUrl, $0.enabled) })
        for source in targets { replaceSource(source.bookSourceUrl, enabled: enabled) }
        let task = Task {
            do {
                try await client.setBundleEnabled(bundle: name, enabled: enabled)
                guard !Task.isCancelled else { return }
                message = enabled ? "已启用「\(name)」" : "已停用「\(name)」"
            } catch {
                guard !Task.isCancelled else { return }
                for source in targets {
                    replaceSource(source.bookSourceUrl, enabled: previous[source.bookSourceUrl] ?? !enabled)
                }
                message = error.localizedDescription
                await load(force: true)
            }
        }
        bundleTasks[name] = task
    }

    /// 解析单个书源文件（只解析、不弹预览），供多文件合并预览共用。
    /// PF-30：nonisolated，后台解析任务可直接调用，不触主线程。
    /// 胖虎书源包会同时拆出附带的替换规则，老格式 rules 为空。
    private nonisolated static func parseImportFile(_ url: URL) throws -> (items: [Any], rules: [ReplaceRule]) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard let normalizedData = SourceImportSupport.normalized(data),
              let json = try? JSONSerialization.jsonObject(with: normalizedData) else {
            throw LocalLibraryError.message("不是有效的书源 JSON（gzip/zip 备份请先在文件 App 解压）")
        }
        let (items, rules) = SourcePack.split(json)
        guard !items.isEmpty else {
            throw LocalLibraryError.message("文件里没有可导入的书源")
        }
        return (items, rules)
    }
    private func importFromClipboard() async {
        guard let text = UIPasteboard.general.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "剪贴板里没有 JSON 文本"
            return
        }
        do {
            guard let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) else {
                throw LocalLibraryError.message("剪贴板内容不是有效 JSON")
            }
            let (normalized, rules) = SourcePack.split(json)
            guard !normalized.isEmpty else {
                throw LocalLibraryError.message("剪贴板里没有可导入的书源")
            }
            pendingImport = SourceImportPayload(items: normalized, label: "剪贴板", attachedRules: rules)
        } catch {
            message = error.localizedDescription
        }
    }

    private func importFromQR(_ code: String) async {
        guard let client = session.client else { return }
        do {
            let (normalized, rules) = try await resolveSourceCode(code, client: client)
            guard !normalized.isEmpty else {
                throw LocalLibraryError.message("二维码里没有可导入的书源")
            }
            showQRImport = false
            let payload = SourceImportPayload(items: normalized, label: "扫码 / 相册", attachedRules: rules)
            // 直接赋值：0.4 秒延迟曾让连续导入互相覆盖；只留一次主线程派发，
            // 避开“扫码页正在关闭时弹预览”的 SwiftUI 时序问题。
            DispatchQueue.main.async {
                pendingImport = payload
            }
        } catch {
            message = error.localizedDescription
        }
    }

    /// PF-30：分片 POST（每批 50 个源），逐批回包更新进度；取消或某批
    /// 失败时停下，已导入的批次保留（后端 saveBookSources 按批 upsert，
    /// 重试只重发剩余部分即可）。核对：后端 saveBookSources 接受数组
    /// body、无需新接口，前端循环调单条批量导入即可。
    private func performImport(_ items: [Any], attachedRules: [ReplaceRule] = []) async {
        guard let client = session.client else { return }
        guard !items.isEmpty else { return }
        busy = true
        busyMessage = "正在导入 0/\(items.count)…"
        defer {
            busy = false
            busyMessage = nil
            importTask = nil
        }
        var imported = 0
        var failedBatch = false
        var index = 0
        while index < items.count {
            if Task.isCancelled { break }
            let chunk = Array(items[index..<min(index + 50, items.count)])
            index += chunk.count
            do {
                try await client.importSources(json: chunk)
                imported += chunk.count
                busyMessage = "正在导入 \(imported)/\(items.count)…"
            } catch {
                failedBatch = true
                break
            }
        }
        await load(force: true)
        showURLImport = false
        // 附带的替换规则：书源导完再合，只加本机没有的名字，不覆盖已有同名规则。
        // 取消或书源批次失败时不合规则，避免用户没拿到书源却多了一堆规则。
        var ruleNote = ""
        if !attachedRules.isEmpty && !failedBatch && !Task.isCancelled {
            do {
                let existing = (try? await client.replaceRules()) ?? []
                let merged = SourcePack.merged(existing: existing, attached: attachedRules)
                if merged.added > 0 {
                    try await client.saveReplaceRules(merged.all)
                    let urls = items.compactMap { ($0 as? [String: Any])?["bookSourceUrl"] as? String }
                    SourcePack.recordAttachedRules(attachedRules.map(\.name), forSourceURLs: urls)
                    ruleNote = "，同时导入 \(merged.added) 条替换规则"
                    if merged.added < attachedRules.count {
                        ruleNote += "（\(attachedRules.count - merged.added) 条同名已跳过）"
                    }
                } else {
                    ruleNote = "，附带的替换规则都已存在，未重复导入"
                }
            } catch {
                ruleNote = "，替换规则导入失败：\(error.localizedDescription)"
            }
        }
        if Task.isCancelled {
            message = "已取消导入，已导入 \(imported) 个、剩余 \(items.count - imported) 个未导入"
        } else if failedBatch {
            message = "已导入 \(imported) 个，第 \(imported + 1) 个起的批次导入失败，可重试剩余部分"
        } else {
            message = "已导入 \(items.count) 个书源\(ruleNote)"
            promptForMissingKeys()
        }
    }

    private func resolveSourceCode(_ code: String, client: APIClient) async throws -> (items: [Any], rules: [ReplaceRule]) {
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http://") || text.hasPrefix("https://") {
            let items = try await RemoteSourceFetch.fetchItems(url: text)
            return SourcePack.splitItems(items)
        }
        if text.hasPrefix("legado://") {
            guard let components = URLComponents(string: text),
                  let raw = components.queryItems?.first(where: { $0.name == "src" })?.value else {
                throw LocalLibraryError.message("无法解析 legado 导入链接")
            }
            let decoded = raw.removingPercentEncoding ?? raw
            if let data = Data(base64Encoded: decoded),
               let json = try? JSONSerialization.jsonObject(with: data) {
                return SourcePack.split(json)
            }
            if let data = decoded.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) {
                return SourcePack.split(json)
            }
            throw LocalLibraryError.message("legado 导入链接内容不是有效 JSON")
        }
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            throw LocalLibraryError.message("二维码/文本不是有效 JSON")
        }
        return SourcePack.split(json)
    }

    private func batchSetEnabled(_ enabled: Bool) async {
        guard let client = session.client else { return }
        let targets = sources.filter { selection.contains($0.bookSourceUrl) }
        guard !targets.isEmpty else { return }
        busy = true
        var succeeded = 0
        var failed = 0
        // PF-14：先本地改整组状态，失败的单项再拨回原值；成功不再全量重拉。
        let previousEnabled = Dictionary(uniqueKeysWithValues: targets.map { ($0.bookSourceUrl, $0.enabled) })
        for source in targets { replaceSource(source.bookSourceUrl, enabled: enabled) }
        var failedURLs: Set<String> = []
        // PF-28：5 路并行，逐个回包时增量更新进度；单项失败只记该源。
        var chunkStart = 0
        while chunkStart < targets.count {
            let chunk = Array(targets[chunkStart..<min(chunkStart + 5, targets.count)])
            chunkStart += chunk.count
            await withTaskGroup(of: (String, Bool).self) { group in
                for source in chunk {
                    group.addTask {
                        do {
                            try await client.setSourceEnabled(url: source.bookSourceUrl, enabled: enabled)
                            return (source.bookSourceUrl, true)
                        } catch {
                            return (source.bookSourceUrl, false)
                        }
                    }
                }
                for await (url, ok) in group {
                    if ok { succeeded += 1 } else { failed += 1; failedURLs.insert(url) }
                    busyMessage = "正在处理 \(succeeded + failed)/\(targets.count)…"
                }
            }
        }
        busyMessage = nil
        for url in failedURLs {
            replaceSource(url, enabled: previousEnabled[url] ?? !enabled)
        }
        if failed == 0 {
            selection.removeAll()
            editMode = .inactive
        }
        busy = false
        if failed == 0 {
            message = enabled ? "已启用 \(targets.count) 个书源" : "已停用 \(targets.count) 个书源"
        } else {
            message = enabled
                ? "已启用 \(succeeded) 个、\(failed) 个失败，未成功的仍保留在选择里"
                : "已停用 \(succeeded) 个、\(failed) 个失败，未成功的仍保留在选择里"
        }
    }

    private func batchMove(to group: String) async {
        guard let client = session.client else { return }
        let targets = sources.filter { selection.contains($0.bookSourceUrl) }
        guard !targets.isEmpty else { return }
        busy = true
        var succeeded = 0
        var failed = 0
        // PF-14：先本地改分组，失败的单项拨回原分组；成功不再全量重拉。
        let previousGroups = Dictionary(uniqueKeysWithValues: targets.map { ($0.bookSourceUrl, $0.bookSourceGroup) })
        for source in targets { replaceSource(source.bookSourceUrl, group: group) }
        var failedURLs: Set<String> = []
        // PF-28：5 路并行（单源内先读规则再写回仍串行，有依赖）；逐个回包更新进度。
        var chunkStart = 0
        while chunkStart < targets.count {
            let chunk = Array(targets[chunkStart..<min(chunkStart + 5, targets.count)])
            chunkStart += chunk.count
            await withTaskGroup(of: (String, Bool).self) { taskGroup in
                for source in chunk {
                    taskGroup.addTask {
                        do {
                            let raw = try await client.bookSourceRaw(url: source.bookSourceUrl)
                            guard var dict = raw as? [String: Any] else { return (source.bookSourceUrl, false) }
                            dict["bookSourceGroup"] = group
                            try await client.saveBookSourceRaw(json: dict)
                            return (source.bookSourceUrl, true)
                        } catch {
                            return (source.bookSourceUrl, false)
                        }
                    }
                }
                for await (url, ok) in taskGroup {
                    if ok { succeeded += 1 } else { failed += 1; failedURLs.insert(url) }
                    busyMessage = "正在处理 \(succeeded + failed)/\(targets.count)…"
                }
            }
        }
        busyMessage = nil
        for url in failedURLs {
            replaceSource(url, group: previousGroups[url] ?? "")
        }
        if failed == 0 {
            selection.removeAll()
            editMode = .inactive
        }
        busy = false
        if failed == 0 {
            message = group.isEmpty ? "已移出分组" : "已移动到「\(group)」"
        } else if group.isEmpty {
            message = "已移出分组 \(succeeded) 个、\(failed) 个失败，未成功的仍保留在选择里"
        } else {
            message = "已移动 \(succeeded) 个到「\(group)」、\(failed) 个失败，未成功的仍保留在选择里"
        }
    }

    /// 密钥检测本地直连：带密钥书源同步到本地后逐个在本机搜
    /// 一次验证密钥可用；失败的在本机标失效并把停用写回后端
    /// 书源库。不再用后端 checkSourceKeys 代测。
    private func checkKeys() async {
        guard let client = session.client else { return }
        guard !busy else { return }
        busy = true
        let targets = sources.filter(\.hasKey)
        keyCheckTotal = targets.count
        keyCheckStartedAt = Date()
        busyMessage = "正在逐个检测书源密钥（共 \(keyCheckTotal) 个带密钥书源），请稍候"
        defer {
            busy = false
            busyMessage = nil
            keyCheckStartedAt = nil
            checkKeysTask = nil
        }
        await BackendSourceSync.shared.sync(client: client, force: true)
        var done = 0
        var failed = 0
        var index = 0
        while index < targets.count {
            if Task.isCancelled {
                message = "已取消密钥检测"
                return
            }
            let chunk = Array(targets[index..<min(index + 5, targets.count)])
            index += chunk.count
            await withTaskGroup(of: (String, Bool).self) { group in
                for source in chunk {
                    group.addTask { @MainActor in
                        let outcome = await LocalSourceTest.test(
                            client: client, url: source.bookSourceUrl,
                            keyword: "大奉")
                        return (source.bookSourceUrl, outcome.valid)
                    }
                }
                for await (url, valid) in group {
                    done += 1
                    busyMessage = "正在检测书源密钥 \(done)/\(keyCheckTotal)…"
                    if valid {
                        OfflineSourceVars.noteKeyRefreshed(sourceURL: url)
                        if let local = OfflineSourceStore.shared.sources
                            .first(where: { $0.bookSourceUrl == url }) {
                            OfflineSourceStore.shared.setInvalid(local, false)
                        }
                    } else {
                        failed += 1
                        OfflineSourceVars.markKeyInvalid(sourceURL: url)
                        if let local = OfflineSourceStore.shared.sources
                            .first(where: { $0.bookSourceUrl == url }) {
                            OfflineSourceStore.shared.setInvalid(local, true)
                        }
                        try? await client.setSourceEnabled(
                            url: url, enabled: false)
                    }
                }
            }
        }
        await BackendSourceSync.shared.sync(client: client, force: true)
        await load(force: true)
        message = failed == 0
            ? "密钥检测完成，全部可用"
            : "密钥检测完成，\(failed) 个密钥不可用已停用"
    }

    private func promptForMissingKeys() {
        keyQueue = sources.filter { $0.requiresKey && !$0.hasKey }
        nextKeyPrompt()
    }

    private func nextKeyPrompt() {
        guard keyPromptSource == nil, !keyQueue.isEmpty else { return }
        keyPromptSource = keyQueue.removeFirst()
    }

    private func deleteAllSources() async {
        guard let client = session.client else { return }
        busy = true
        do {
            try await client.deleteAllBookSources()
            await load(force: true)
            message = "已删除全部书源"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func renameGroup(_ old: String, to new: String) async {
        guard let client = session.client else { return }
        busy = true
        // PF-14：先本地改分组名，失败的单项拨回原分组；成功不再全量重拉。
        let targets = sources.filter { $0.bookSourceGroup == old }
        for source in targets { replaceSource(source.bookSourceUrl, group: new) }
        var failedURLs: Set<String> = []
        // PF-28：5 路并行，单项失败记标记、不阻塞其他项，失败的拨回原分组。
        var chunkStart = 0
        var completed = 0
        while chunkStart < targets.count {
            let chunk = Array(targets[chunkStart..<min(chunkStart + 5, targets.count)])
            chunkStart += chunk.count
            await withTaskGroup(of: (String, Bool).self) { group in
                for source in chunk {
                    group.addTask {
                        guard let raw = try? await client.bookSourceRaw(url: source.bookSourceUrl),
                              var dict = raw as? [String: Any] else { return (source.bookSourceUrl, false) }
                        dict["bookSourceGroup"] = new
                        do {
                            try await client.saveBookSourceRaw(json: dict)
                            return (source.bookSourceUrl, true)
                        } catch {
                            return (source.bookSourceUrl, false)
                        }
                    }
                }
                for await (url, ok) in group {
                    completed += 1
                    if !ok { failedURLs.insert(url) }
                    busyMessage = "正在处理 \(completed)/\(targets.count)…"
                }
            }
        }
        busyMessage = nil
        for url in failedURLs { replaceSource(url, group: old) }
        busy = false
        message = new.isEmpty ? "已删除分组「\(old)」" : "已重命名为「\(new)」"
    }

    private func deleteGroup(_ group: String) async {
        await renameGroup(group, to: "")
    }

    private func batchDelete() async {
        guard let client = session.client else { return }
        let targets = sources.filter { selection.contains($0.bookSourceUrl) }
        guard !targets.isEmpty else { return }
        busy = true
        var succeeded = 0
        var failed = 0
        var deletedURLs: Set<String> = []
        // PF-28：5 路并行删除，逐个回包时增量更新进度。
        var chunkStart = 0
        while chunkStart < targets.count {
            let chunk = Array(targets[chunkStart..<min(chunkStart + 5, targets.count)])
            chunkStart += chunk.count
            await withTaskGroup(of: (String, Bool).self) { group in
                for source in chunk {
                    group.addTask {
                        do {
                            try await client.deleteSource(url: source.bookSourceUrl)
                            return (source.bookSourceUrl, true)
                        } catch {
                            return (source.bookSourceUrl, false)
                        }
                    }
                }
                for await (url, ok) in group {
                    if ok { succeeded += 1; deletedURLs.insert(url) } else { failed += 1 }
                    busyMessage = "正在处理 \(succeeded + failed)/\(targets.count)…"
                }
            }
        }
        busyMessage = nil
        // PF-14：删成功的直接本地移除，失败的保留；不再全量重拉。
        sources.removeAll { deletedURLs.contains($0.bookSourceUrl) }
        if failed == 0 {
            selection.removeAll()
            editMode = .inactive
        }
        busy = false
        message = failed == 0
            ? "已删除 \(targets.count) 个书源"
            : "已删除 \(succeeded) 个、\(failed) 个失败，未删除的仍保留在选择里"
    }

    private func delete(_ source: BookSourceRow) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteSource(url: source.bookSourceUrl)
            sources.removeAll { $0.bookSourceUrl == source.bookSourceUrl }
        } catch {
            message = error.localizedDescription
        }
    }

    private func purgeInvalid() async {
        guard let client = session.client else { return }
        // 清理对象以本地检测标失效 + 后端列表 invalid 标记为准，
        // 逐源删除写回后端书源库，不用后端批量清理接口。
        let localInvalid = Set(OfflineSourceStore.shared.invalidSources()
            .map(\.bookSourceUrl))
        let targets = sources.filter {
            $0.invalid || localInvalid.contains($0.bookSourceUrl)
        }
        guard !targets.isEmpty else {
            message = "没有失效书源"
            return
        }
        var deleted = 0
        for source in targets {
            if (try? await client.deleteSource(
                url: source.bookSourceUrl)) != nil {
                deleted += 1
            }
        }
        await BackendSourceSync.shared.sync(client: client, force: true)
        await load(force: true)
        message = "已清理 \(deleted) 个失效书源"
    }

    /// 导出全部书源：原始 JSON + 当前替换规则，打成一个胖虎书源包。
    /// 之前导出 sheet 挂在那里但没有入口，这次把入口接上。
    /// 某个书源读不到原始 JSON 时整包不导出，提示失败，不出半截文件。
    private func exportSources() async {
        guard let client = session.client else { return }
        await load()
        guard !sources.isEmpty else {
            message = "没有可导出的书源"
            return
        }
        busy = true
        defer { busy = false }
        let rules = (try? await client.replaceRules()) ?? []
        var raws: [[String: Any]] = []
        var failed = 0
        // 5 路并行读原始 JSON（和批量移组同一并发口径）。
        var index = 0
        while index < sources.count {
            let chunk = Array(sources[index..<min(index + 5, sources.count)])
            index += chunk.count
            await withTaskGroup(of: [String: Any]?.self) { group in
                for source in chunk {
                    group.addTask {
                        guard let raw = try? await client.bookSourceRaw(url: source.bookSourceUrl) as? [String: Any] else { return nil }
                        return raw
                    }
                }
                for await raw in group {
                    if let raw { raws.append(raw) } else { failed += 1 }
                }
            }
        }
        guard failed == 0, !raws.isEmpty else {
            message = failed == 0 ? "没有可导出的书源" : "有 \(failed) 个书源读取失败，未导出"
            return
        }
        let pack = SourcePack.pack(sources: raws, rules: rules)
        guard let data = try? JSONSerialization.data(withJSONObject: pack, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            message = "生成导出文件失败"
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("panghu-sources.json")
        do {
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch {
            message = error.localizedDescription
        }
    }

    private func importFromURL() async {
        guard let client = session.client else { return }
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        // 只要绝对 URL：URL(string: "abc") 是相对 URL 也不为 nil，不能只判非空。
        // 与 Session.baseURL 的校验一致（scheme 为 http/https 且 host 非空）；
        // 注意不像 APIClient.normalizeBase 那样自动补 https://，导入要求
        // 用户给的就是完整地址，裸文本必须在这里拦掉。
        guard !text.isEmpty,
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            message = "链接不合法，请输入 http(s) 开头的完整地址"
            return
        }
        busy = true
        do {
            let items = try await RemoteSourceFetch.fetchItems(url: text)
            let (normalized, rules) = SourcePack.splitItems(items)
            guard !normalized.isEmpty else {
                busy = false
                message = "链接里没有解析到书源"
                return
            }
            showURLImport = false
            let payload = SourceImportPayload(items: normalized, label: text, attachedRules: rules)
            // 直接赋值：0.4 秒延迟曾让连续导入互相覆盖；只留一次主线程派发，
            // 避开“导入页正在关闭时弹预览”的 SwiftUI 时序问题。
            DispatchQueue.main.async {
                pendingImport = payload
            }
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }


}

private struct SourceImportPayload: Identifiable {
    let id = UUID()
    let items: [Any]
    let label: String
    /// 书源包里附带的替换规则（老格式没有，为空）。
    let attachedRules: [ReplaceRule]

    init(items: [Any], label: String, attachedRules: [ReplaceRule] = []) {
        self.items = items
        self.label = label
        self.attachedRules = attachedRules
    }
}
