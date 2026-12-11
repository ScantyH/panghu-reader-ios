import SwiftUI
import UniformTypeIdentifiers

/// 六期布局容器编辑器（胖虎 scaffold 皮）：25 区域列表（应用/阅读
/// 两组、日/夜两套）、可视化节点树编辑、样式编辑、高级 HTML 与
/// 可视化双向同一草稿、草稿预览、撤销重做 50 次、保存才生效。
/// 草稿不落盘：离开页面未保存的改动丢弃，已保存配置不受影响。

// MARK: - 区域列表页

struct LayoutEditorView: View {
    @ObservedObject private var store = LayoutContainerStore.shared
    @Environment(\.appPalette) private var appPalette

    @State private var night = false
    @State private var didInitNight = false
    @State private var showImport = false
    @State private var exportFile: LayoutExportFile?
    @State private var message: String?

    private var palette: ReaderPalette {
        ReaderPalette.make(
            base: appPalette.base, text: appPalette.text,
            isDark: appPalette.isDark, scrimOpacity: 0)
    }

    var body: some View {
        ReaderSheetScaffold(
            title: "布局容器", palette: palette, showsHeader: false,
            actionTitle: "导出",
            action: { exportLayout() }
        ) {
            switchSection
            areaSection(title: "应用区域", areas: LayoutArea.appGroup)
            areaSection(title: "阅读区域", areas: LayoutArea.readerGroup)
            dataSection
        }
        .navigationTitle("布局容器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !didInitNight {
                night = appPalette.isDark
                didInitNight = true
            }
        }
        .fileImporter(
            isPresented: $showImport,
            allowedContentTypes: [.json, .plainText],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result,
                  let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                try store.restore(data: data)
                message = "布局导入完成"
            } catch {
                message = "导入未生效：\(error.localizedDescription)"
            }
        }
        .sheet(item: $exportFile) { file in
            VStack(spacing: 16) {
                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text("布局文件已生成").font(.headline)
                Text("含日/夜两套 documents 与总开关")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ShareLink(item: file.url) {
                    Label("分享 / 保存到文件",
                          systemImage: "square.and.arrow.up")
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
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

    private var switchSection: some View {
        ReaderSheetSection(
            palette: palette,
            footer: "关掉总开关全部区域恢复原生界面，自定义文档保留不删。区域值为空串表示移除该组件，恢复原生表示删掉自定义文档。"
        ) {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("使用自定义布局", isOn: Binding(
                    get: { store.documents.enabled },
                    set: { store.setEnabled($0) }))
                    .font(.headline)
                Picker("日夜", selection: $night) {
                    Text("日间").tag(false)
                    Text("夜间").tag(true)
                }
                .pickerStyle(.segmented)
                Text("已自定义 \(store.documents.customizedCount) 个区域（日夜合计）")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    private func areaSection(
        title: String, areas: [LayoutArea]
    ) -> some View {
        ReaderSheetSection(title: title, palette: palette) {
            VStack(spacing: 0) {
                ForEach(areas) { area in
                    if area != areas.first { Divider() }
                    NavigationLink {
                        LayoutAreaEditorView(area: area, night: night)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(area.title)
                                    .foregroundStyle(palette.text)
                                Text(area.rawValue)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(palette.secondaryText)
                            }
                            Spacer()
                            Text(stateText(area))
                                .font(.caption)
                                .foregroundStyle(stateColor(area))
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.secondaryText)
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func stateText(_ area: LayoutArea) -> String {
        let table = night ? store.documents.night : store.documents.day
        guard let value = table[area.rawValue] else { return "原生" }
        return value.isEmpty ? "已移除" : "自定义"
    }

    private func stateColor(_ area: LayoutArea) -> Color {
        switch stateText(area) {
        case "自定义": return palette.accent
        case "已移除": return .orange
        default: return palette.secondaryText
        }
    }

    private var dataSection: some View {
        ReaderSheetSection(
            title: "导入导出", palette: palette,
            footer: "导出 JSON 含日/夜两套 documents（25 键，null=原生、空串=移除）与总开关，可作备份恢复。导入整份替换，任一区域不合法整份拒绝、现有配置保留。"
        ) {
            HStack(spacing: 12) {
                Button("导出布局") { exportLayout() }
                Button("导入布局") { showImport = true }
                Spacer()
            }
            .buttonStyle(.bordered)
            .font(.subheadline)
        }
    }

    private func exportLayout() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("panghu-layout.json")
        if (try? store.exportData().write(to: url, options: .atomic)) != nil {
            exportFile = LayoutExportFile(url: url)
        } else {
            message = "导出文件生成失败"
        }
    }
}

struct LayoutExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - 单区域编辑

enum LayoutDraftKind: String, CaseIterable {
    case native
    case removed
    case custom

    var title: String {
        switch self {
        case .native: return "原生"
        case .removed: return "移除"
        case .custom: return "自定义"
        }
    }
}

struct LayoutDraftSnapshot: Equatable {
    var kind: LayoutDraftKind
    var nodes: [LayoutNode]
}

struct LayoutAreaEditorView: View {
    let area: LayoutArea
    let night: Bool

    @ObservedObject private var store = LayoutContainerStore.shared
    @Environment(\.appPalette) private var appPalette
    @Environment(\.dismiss) private var dismiss

    @State private var loaded = false
    @State private var kind: LayoutDraftKind = .native
    @State private var nodes: [LayoutNode] = []
    @State private var selectedID: String?
    @State private var htmlText = ""
    @State private var showHTML = false
    @State private var htmlError: String?
    @State private var message: String?
    @State private var undoStack: [LayoutDraftSnapshot] = []
    @State private var redoStack: [LayoutDraftSnapshot] = []
    @State private var lastCoalesceKey = ""
    @State private var lastCoalesceTime = Date.distantPast
    @State private var previewUseDraft = true
    @State private var previewCompact = false
    @State private var previewFullscreen = false
    @State private var lastValidNodes: [LayoutNode] = []
    @StateObject private var previewSession = LayoutProviderSession()

    private var palette: ReaderPalette {
        ReaderPalette.make(
            base: appPalette.base, text: appPalette.text,
            isDark: appPalette.isDark, scrimOpacity: 0)
    }

    private var selectedNode: LayoutNode? {
        guard let selectedID else { return nil }
        return LayoutTreeOps.find(id: selectedID, in: nodes)
    }

    private var providerSpecs: [LayoutProviderSpec] {
        LayoutProviderSpec.specs(in: previewNodes)
    }

    private var previewNodes: [LayoutNode] {
        if previewUseDraft {
            return kind == .custom ? lastValidNodes : []
        }
        let table = night ? store.documents.night : store.documents.day
        guard let html = table[area.rawValue], !html.isEmpty else {
            return []
        }
        return LayoutParseCache.nodes(for: html) ?? []
    }

    var body: some View {
        ReaderSheetScaffold(
            title: "\(area.title)（\(night ? "夜间" : "日间")）",
            palette: palette, showsHeader: false,
            actionTitle: "保存",
            action: { save() }
        ) {
            stateSection
            if kind == .custom {
                previewSection
                treeSection
                if selectedNode != nil {
                    nodeSection
                    styleSection
                }
                htmlSection
            }
            actionSection
        }
        .navigationTitle("\(area.title) · \(night ? "夜间" : "日间")")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .disabled(undoStack.isEmpty)
                .accessibilityLabel("撤销")
                Button {
                    redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                }
                .disabled(redoStack.isEmpty)
                .accessibilityLabel("重做")
            }
        }
        .onAppear { loadDraft() }
        .onDisappear { previewSession.cancel() }
        .fullScreenCover(isPresented: $previewFullscreen) {
            LayoutPreviewFullscreen(
                area: area, nodes: previewNodes, night: night,
                session: previewSession,
                highlightNodeID: selectedID)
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

    // MARK: 草稿加载与保存

    private func loadDraft() {
        guard !loaded else { return }
        loaded = true
        let table = night ? store.documents.night : store.documents.day
        if let html = table[area.rawValue] {
            if html.isEmpty {
                kind = .removed
            } else if let parsed = LayoutParseCache.nodes(for: html) {
                kind = .custom
                nodes = parsed
                lastValidNodes = parsed
                htmlText = html
            } else {
                // 已保存文档解析失败（理论上保存时已校验）：草稿按
                // 原生打开并提示，实际页面本来就回退原生。
                kind = .native
                message = "已保存的布局解析失败，页面已回退原生；草稿按原生打开，保存将覆盖坏文档。"
            }
        } else {
            kind = .native
        }
    }

    private func save() {
        do {
            switch kind {
            case .native:
                try store.setDocument(nil, area: area, night: night)
            case .removed:
                try store.setDocument("", area: area, night: night)
            case .custom:
                let html = LayoutHTMLParser.serialize(nodes)
                try store.setDocument(html, area: area, night: night)
                htmlText = html
            }
            message = "已保存，\(area.title)（\(night ? "夜间" : "日间")）立即生效"
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: 撤销重做（最近 50 次，不随导出）

    private func pushUndo(coalesceKey: String = "") {
        let now = Date()
        if !coalesceKey.isEmpty, coalesceKey == lastCoalesceKey,
           now.timeIntervalSince(lastCoalesceTime) < 2 {
            lastCoalesceTime = now
            return
        }
        lastCoalesceKey = coalesceKey
        lastCoalesceTime = now
        undoStack.append(LayoutDraftSnapshot(kind: kind, nodes: nodes))
        if undoStack.count > 50 {
            undoStack.removeFirst(undoStack.count - 50)
        }
        redoStack.removeAll()
    }

    private func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        redoStack.append(LayoutDraftSnapshot(kind: kind, nodes: nodes))
        apply(snapshot)
    }

    private func redo() {
        guard let snapshot = redoStack.popLast() else { return }
        undoStack.append(LayoutDraftSnapshot(kind: kind, nodes: nodes))
        apply(snapshot)
    }

    private func apply(_ snapshot: LayoutDraftSnapshot) {
        kind = snapshot.kind
        nodes = snapshot.nodes
        lastValidNodes = snapshot.nodes
        if let selectedID,
           LayoutTreeOps.find(id: selectedID, in: nodes) == nil {
            self.selectedID = nil
        }
        if !showHTML {
            htmlText = LayoutHTMLParser.serialize(nodes)
        }
        htmlError = nil
    }

    /// 所有草稿改动走这里：先记撤销点，改完校验（元素/层数/标签），
    /// 超限或不合法则整步回退、草稿不变并提示。
    private func mutate(
        coalesceKey: String = "",
        _ transform: (inout [LayoutNode]) -> Void
    ) {
        let before = LayoutDraftSnapshot(kind: kind, nodes: nodes)
        pushUndo(coalesceKey: coalesceKey)
        transform(&nodes)
        let html = LayoutHTMLParser.serialize(nodes)
        let errors = LayoutHTMLParser.validate(html: html)
        if let first = errors.first {
            nodes = before.nodes
            if undoStack.last == before {
                undoStack.removeLast()
            }
            message = "改动未生效：\(first)"
            return
        }
        lastValidNodes = nodes
        if !showHTML {
            htmlText = html
        }
    }
}

// MARK: - 单区域编辑分区

extension LayoutAreaEditorView {

    var stateSection: some View {
        ReaderSheetSection(
            title: "区域状态（\(area.rawValue)）", palette: palette,
            footer: "原生=null（用胖虎原界面）；移除=空串（该组件不出现）；自定义=下面的 HTML 布局。改动先在草稿里，点保存才生效。"
        ) {
            Picker("状态", selection: Binding(
                get: { kind },
                set: { newKind in
                    guard newKind != kind else { return }
                    pushUndo()
                    kind = newKind
                    if newKind == .custom, nodes.isEmpty {
                        nodes = LayoutTreeOps.defaultTemplate(area: area)
                        lastValidNodes = nodes
                        htmlText = LayoutHTMLParser.serialize(nodes)
                    }
                })) {
                ForEach(LayoutDraftKind.allCases, id: \.self) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    var previewSection: some View {
        ReaderSheetSection(
            title: "草稿预览", palette: palette,
            footer: "预览用示例插槽内容；橙色虚线标当前选中组件。数据提供器预览默认不运行，点「运行数据提供器」手动跑并看状态/耗时/结果。"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Picker("预览来源", selection: $previewUseDraft) {
                        Text("草稿").tag(true)
                        Text("原布局").tag(false)
                    }
                    .pickerStyle(.segmented)
                    Picker("宽度", selection: $previewCompact) {
                        Text("适应").tag(false)
                        Text("紧凑").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Button {
                        previewFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .accessibilityLabel("全屏预览")
                }
                if previewNodes.isEmpty {
                    Text(previewUseDraft
                        ? "草稿为空，添加组件后这里实时预览"
                        : "原布局是原生/已移除，没有自定义文档可预览")
                        .font(.footnote)
                        .foregroundStyle(palette.secondaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                } else {
                    LayoutDocumentView(
                        nodes: previewNodes,
                        slots: LayoutSampleSlots.slots(for: area),
                        session: previewSession,
                        context: LayoutSampleSlots.context(for: area),
                        night: night,
                        autoLoadProviders: false,
                        highlightNodeID: selectedID)
                        .frame(width: previewCompact ? 300 : nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(
                            appPalette.base,
                            in: RoundedRectangle(
                                cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(
                                cornerRadius: 16, style: .continuous)
                                .strokeBorder(
                                    palette.text.opacity(0.10),
                                    lineWidth: 1)
                        }
                }
                if !providerSpecs.isEmpty {
                    providerPreview
                }
            }
        }
    }

    var providerPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("数据提供器（\(providerSpecs.count)）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("运行数据提供器") {
                    previewSession.refresh(
                        specs: providerSpecs,
                        context: LayoutSampleSlots.context(for: area),
                        night: night)
                }
                .font(.subheadline.weight(.semibold))
            }
            ForEach(providerSpecs) { spec in
                LayoutProviderPreviewRow(
                    spec: spec,
                    state: previewSession.state(for: spec.nodeID),
                    palette: palette)
            }
        }
    }

    var treeSection: some View {
        ReaderSheetSection(
            title: "组件树", palette: palette,
            footer: "点一行选中它，在下方改内容与样式；插槽放的是真实原生组件，未放入布局的插槽不会显示。"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(LayoutTreeOps.flatten(nodes), id: \.node.id) { row in
                    LayoutTreeRow(
                        row: row,
                        selected: row.node.id == selectedID,
                        palette: palette)
                        .onTapGesture { selectedID = row.node.id }
                    Divider()
                }
                addMenu(parentID: nil, title: "添加组件")
                    .padding(.top, 10)
            }
        }
    }

    func addMenu(parentID: String?, title: String) -> some View {
        Menu {
            Button("文字") {
                addNode(LayoutTreeOps.textNode("文字"), parentID: parentID)
            }
            Button("标题") {
                addNode(LayoutTreeOps.headingNode("标题"), parentID: parentID)
            }
            Button("留白") {
                addNode(LayoutTreeOps.spacerNode(), parentID: parentID)
            }
            Button("分隔线") {
                addNode(LayoutTreeOps.dividerNode(), parentID: parentID)
            }
            Button("嵌套容器") {
                addNode(LayoutTreeOps.containerNode(), parentID: parentID)
            }
            Button("液态玻璃容器") {
                addNode(LayoutTreeOps.glassContainerNode(),
                        parentID: parentID)
            }
            Menu("插槽") {
                ForEach(area.slotNames, id: \.self) { name in
                    Button(name) {
                        addNode(LayoutTreeOps.slotNode(name),
                                parentID: parentID)
                    }
                }
            }
            Button("图片") {
                addNode(LayoutTreeOps.imageNode(), parentID: parentID)
            }
            Button("书籍卡") {
                addNode(LayoutTreeOps.bookNode(), parentID: parentID)
            }
            Button("数据容器（内嵌 JS）") {
                addNode(LayoutTreeOps.dataNode(), parentID: parentID)
            }
        } label: {
            Label(title, systemImage: "plus.circle")
                .font(.subheadline.weight(.medium))
        }
    }

    func addNode(_ node: LayoutNode, parentID: String?) {
        mutate { tree in
            LayoutTreeOps.insert(node, parentID: parentID, into: &tree)
        }
        selectedID = node.id
    }

    var nodeSection: some View {
        ReaderSheetSection(title: "选中组件", palette: palette) {
            VStack(alignment: .leading, spacing: 12) {
                if let node = selectedNode {
                    Text(node.summary)
                        .font(.subheadline.weight(.semibold))
                    nodeContentEditor(node)
                    nodeActionButtons(node)
                }
            }
        }
    }

    @ViewBuilder
    func nodeContentEditor(_ node: LayoutNode) -> some View {
        if node.isTextTag {
            TextField("文字内容（可用 {{字段}} 绑定）", text: Binding(
                get: { selectedNode?.text ?? "" },
                set: { value in
                    mutate(coalesceKey: "text-\(node.id)") { tree in
                        LayoutTreeOps.update(id: node.id, in: &tree) {
                            $0.text = value
                        }
                    }
                }), axis: .vertical)
                .textFieldStyle(.roundedBorder)
        }
        if node.tag == "cay-slot" {
            Picker("插槽", selection: Binding(
                get: { selectedNode?.slotName ?? area.slotNames.first ?? "" },
                set: { value in
                    mutate { tree in
                        LayoutTreeOps.update(id: node.id, in: &tree) {
                            $0.attributes["name"] = value
                        }
                    }
                })) {
                ForEach(area.slotNames, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .pickerStyle(.menu)
        }
        if node.tag == "cay-image" {
            attributeField(node, key: "src",
                           title: "图片地址（可用 {{字段}}）")
            attributeField(node, key: "alt", title: "图片说明")
        }
        if node.tag == "cay-book" {
            attributeField(node, key: "title", title: "书名（留空取数据 title/name）")
            attributeField(node, key: "author", title: "作者（留空取数据 author）")
            attributeField(node, key: "cover", title: "封面地址（留空取数据 coverUrl）")
            attributeField(node, key: "intro", title: "简介（留空取数据 intro）")
        }
        if node.tag == "cay-data" {
            dataNodeEditor(node)
        }
        attributeField(node, key: "data",
                       title: "data 数据路径（可选，如 items）")
        attributeField(node, key: "each",
                       title: "each 重复路径（可选，如 list）")
        attributeField(node, key: "if",
                       title: "if 条件（可选，如 count>0）")
        attributeField(node, key: "unless",
                       title: "unless 条件（可选）")
    }

    func attributeField(
        _ node: LayoutNode, key: String, title: String
    ) -> some View {
        TextField(title, text: Binding(
            get: { selectedNode?.attributes[key] ?? "" },
            set: { value in
                mutate(coalesceKey: "attr-\(node.id)-\(key)") { tree in
                    LayoutTreeOps.update(id: node.id, in: &tree) {
                        if value.isEmpty {
                            $0.attributes.removeValue(forKey: key)
                        } else {
                            $0.attributes[key] = value
                        }
                    }
                }
            }))
            .textFieldStyle(.roundedBorder)
            .font(.subheadline)
            .autocorrectionDisabled()
    }

    @ViewBuilder
    func dataNodeEditor(_ node: LayoutNode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("数据来源三选一：内嵌 JS、远程 JS（script-src）、书源/模块函数（source/module/call）。返回 JSON 后子组件用 data/each/if/unless/{{绑定}} 渲染。")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
            attributeField(node, key: "script-src",
                           title: "远程 JS 地址 script-src")
            attributeField(node, key: "provide",
                           title: "远程 JS 入口 provide（默认 provide）")
            attributeField(node, key: "source",
                           title: "书源 id source（模块函数）")
            attributeField(node, key: "module",
                           title: "模块 id module（模块函数）")
            attributeField(node, key: "call",
                           title: "函数名 call（模块/远程）")
            attributeField(node, key: "params",
                           title: "参数 params（JSON 对象）")
            attributeField(node, key: "timeout",
                           title: "超时 timeout（秒，1–30）")
            Text("内嵌 JS（async function(ctx) 函数体，≤48KB）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryText)
            TextEditor(text: Binding(
                get: {
                    selectedNode?.children
                        .first { $0.tag == "script" }?.text ?? ""
                },
                set: { value in
                    mutate(coalesceKey: "script-\(node.id)") { tree in
                        LayoutTreeOps.update(id: node.id, in: &tree) {
                            if let index = $0.children.firstIndex(
                                where: { $0.tag == "script" }) {
                                $0.children[index].text = value
                            } else {
                                $0.children.insert(
                                    LayoutNode(
                                        id: LayoutTreeOps.newID(),
                                        tag: "script", text: value),
                                    at: 0)
                            }
                        }
                    }
                }))
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 110)
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(palette.text.opacity(0.15))
                }
        }
    }

    @ViewBuilder
    func nodeActionButtons(_ node: LayoutNode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Button("上移") {
                    mutate { LayoutTreeOps.move(
                        id: node.id, offset: -1, in: &$0) }
                }
                Button("下移") {
                    mutate { LayoutTreeOps.move(
                        id: node.id, offset: 1, in: &$0) }
                }
                Button(node.isHidden ? "显示" : "隐藏") {
                    mutate { tree in
                        LayoutTreeOps.update(id: node.id, in: &tree) {
                            if $0.isHidden {
                                $0.attributes.removeValue(forKey: "hidden")
                            } else {
                                $0.attributes["hidden"] = ""
                            }
                        }
                    }
                }
                Button("删除", role: .destructive) {
                    mutate { LayoutTreeOps.remove(id: node.id, in: &$0) }
                    selectedID = nil
                }
            }
            .font(.subheadline)
            HStack(spacing: 14) {
                Button("包裹容器") {
                    mutate { LayoutTreeOps.wrap(id: node.id, in: &$0) }
                }
                if node.isContainerTag || node.tag == "cay-data" {
                    Button("拆开容器") {
                        mutate { LayoutTreeOps.unwrap(
                            id: node.id, in: &$0) }
                        selectedID = nil
                    }
                    addMenu(parentID: node.id, title: "添加子组件")
                }
            }
            .font(.subheadline)
            let containers = LayoutTreeOps.containers(
                in: nodes, excludingSubtreeOf: node.id)
            if !containers.isEmpty {
                Menu {
                    ForEach(containers) { target in
                        Button(target.summary) {
                            mutate { tree in
                                LayoutTreeOps.moveInto(
                                    id: node.id, targetID: target.id,
                                    in: &tree)
                            }
                        }
                    }
                } label: {
                    Label("移入其他容器", systemImage: "arrow.right.square")
                        .font(.subheadline)
                }
            }
        }
    }

    var styleSection: some View {
        ReaderSheetSection(title: "样式", palette: palette) {
            VStack(alignment: .leading, spacing: 12) {
                if let node = selectedNode {
                    styleControls(node)
                }
            }
        }
    }

    @ViewBuilder
    func styleControls(_ node: LayoutNode) -> some View {
        Picker("方向", selection: styleBinding(node, key: "layout-mode")) {
            Text("纵向").tag("column")
            Text("横向").tag("row")
            Text("网格").tag("grid")
            Text("隐藏").tag("none")
        }
        .pickerStyle(.segmented)
        HStack(spacing: 12) {
            styleNumberField(node, key: "gap", title: "间距")
            styleNumberField(node, key: "grid-template-columns",
                             title: "网格列数")
        }
        HStack(spacing: 12) {
            styleNumberField(node, key: "width", title: "宽度")
            styleNumberField(node, key: "height", title: "高度")
        }
        HStack(spacing: 12) {
            styleNumberField(node, key: "padding", title: "内边距")
            styleNumberField(node, key: "margin", title: "外边距")
        }
        HStack(spacing: 12) {
            styleNumberField(node, key: "border-radius", title: "圆角")
            styleNumberField(node, key: "font-size", title: "字号")
        }
        Picker("背景", selection: styleBinding(node, key: "background")) {
            Text("无").tag("")
            Text("液态玻璃").tag("glass")
            Text("卡片色").tag("card")
            Text("强调色").tag("accent")
            Text("主题底色").tag("base")
        }
        .pickerStyle(.menu)
        styleTextField(node, key: "background",
                       title: "背景色（#RRGGBB 或 glass，留空无）")
        styleTextField(node, key: "color",
                       title: "文字色（#RRGGBB / accent / text）")
        HStack(spacing: 12) {
            styleTextField(node, key: "border-color", title: "边框色")
            styleNumberField(node, key: "border-width", title: "边框宽")
        }
        Picker("形状", selection: styleBinding(node, key: "-cay-shape")) {
            Text("圆角矩形").tag("")
            Text("胶囊").tag("capsule")
            Text("圆形").tag("circle")
            Text("直角").tag("rect")
        }
        .pickerStyle(.menu)
        Picker("对齐", selection: styleBinding(node, key: "align-items")) {
            Text("靠前").tag("")
            Text("居中").tag("center")
            Text("靠后").tag("end")
        }
        .pickerStyle(.segmented)
        Picker("文字对齐", selection: styleBinding(node, key: "text-align")) {
            Text("左").tag("")
            Text("中").tag("center")
            Text("右").tag("right")
        }
        .pickerStyle(.segmented)
        HStack(spacing: 12) {
            styleNumberField(node, key: "opacity", title: "不透明度 0–1")
            styleNumberField(node, key: "-cay-background-opacity",
                             title: "背景不透明度")
        }
    }

    /// 样式键读写：layout-mode 是编辑器合成键，映射 display+
    /// flex-direction；其余键直写 style 声明，保留未知声明。
    func styleBinding(_ node: LayoutNode, key: String) -> Binding<String> {
        Binding(
            get: {
                guard let current = selectedNode else { return "" }
                let style = LayoutStyle.parse(current.attributes["style"])
                if key == "layout-mode" {
                    if style.display == "none" { return "none" }
                    if style.display == "grid" { return "grid" }
                    if style.flexDirection.hasPrefix("row") {
                        return "row"
                    }
                    return "column"
                }
                return LayoutTreeOps.styleValue(
                    current.attributes["style"], key: key)
            },
            set: { value in
                mutate(coalesceKey: "style-\(node.id)-\(key)") { tree in
                    LayoutTreeOps.update(id: node.id, in: &tree) {
                        if key == "layout-mode" {
                            switch value {
                            case "row":
                                $0.attributes["style"] =
                                    LayoutTreeOps.settingStyle(
                                        $0.attributes["style"],
                                        key: "display", value: "flex")
                                $0.attributes["style"] =
                                    LayoutTreeOps.settingStyle(
                                        $0.attributes["style"],
                                        key: "flex-direction",
                                        value: "row")
                            case "grid":
                                $0.attributes["style"] =
                                    LayoutTreeOps.settingStyle(
                                        $0.attributes["style"],
                                        key: "display", value: "grid")
                            case "none":
                                $0.attributes["style"] =
                                    LayoutTreeOps.settingStyle(
                                        $0.attributes["style"],
                                        key: "display", value: "none")
                            default:
                                $0.attributes["style"] =
                                    LayoutTreeOps.settingStyle(
                                        $0.attributes["style"],
                                        key: "display", value: "flex")
                                $0.attributes["style"] =
                                    LayoutTreeOps.settingStyle(
                                        $0.attributes["style"],
                                        key: "flex-direction",
                                        value: "column")
                            }
                        } else {
                            $0.attributes["style"] =
                                LayoutTreeOps.settingStyle(
                                    $0.attributes["style"],
                                    key: key,
                                    value: value.isEmpty ? nil : value)
                        }
                    }
                }
            })
    }

    func styleNumberField(
        _ node: LayoutNode, key: String, title: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
            TextField(title, text: styleBinding(node, key: key))
                .textFieldStyle(.roundedBorder)
                .keyboardType(.decimalPad)
                .font(.subheadline)
        }
    }

    func styleTextField(
        _ node: LayoutNode, key: String, title: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
            TextField(title, text: styleBinding(node, key: key))
                .textFieldStyle(.roundedBorder)
                .font(.subheadline)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
    }

    var htmlSection: some View {
        ReaderSheetSection(
            title: "高级 HTML", palette: palette,
            footer: "与可视化是同一份草稿：校验通过才回写可视化树，错误保留草稿并提示。标签子集 div/p/span/h1/h2/h3/label/hr/cay-spacer/cay-slot/cay-image/cay-book/cay-data；单区 ≤64KB、≤128 元素、≤8 层。"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("编辑 HTML 源码", isOn: Binding(
                    get: { showHTML },
                    set: { value in
                        showHTML = value
                        if value {
                            htmlText = LayoutHTMLParser.serialize(nodes)
                            htmlError = nil
                        }
                    }))
                if showHTML {
                    TextEditor(text: $htmlText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 220)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(palette.text.opacity(0.15))
                        }
                    if let htmlError {
                        Text(htmlError)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    HStack(spacing: 12) {
                        Button("校验并应用到可视化") { applyHTML() }
                            .buttonStyle(.borderedProminent)
                        Button("从可视化刷新") {
                            htmlText = LayoutHTMLParser.serialize(nodes)
                            htmlError = nil
                        }
                        .buttonStyle(.bordered)
                    }
                    .font(.subheadline)
                }
            }
        }
    }

    func applyHTML() {
        do {
            let parsed = try LayoutHTMLParser.parse(html: htmlText)
            pushUndo()
            nodes = parsed
            lastValidNodes = parsed
            selectedID = nil
            htmlError = nil
            message = "HTML 校验通过，已同步到可视化草稿（保存后生效）"
        } catch {
            // 错误保留草稿与上次有效预览，只提示。
            htmlError = error.localizedDescription
        }
    }

    var actionSection: some View {
        ReaderSheetSection(palette: palette) {
            VStack(alignment: .leading, spacing: 12) {
                Button("保存并生效") { save() }
                    .buttonStyle(.borderedProminent)
                    .font(.headline)
                HStack(spacing: 14) {
                    Button("恢复原生") {
                        pushUndo()
                        kind = .native
                    }
                    Button("移除区域") {
                        pushUndo()
                        kind = .removed
                    }
                    Button(night ? "复制到日间" : "复制到夜间") {
                        copyToOtherSide()
                    }
                }
                .font(.subheadline)
            }
        }
    }

    func copyToOtherSide() {
        do {
            switch kind {
            case .native:
                try store.setDocument(nil, area: area, night: !night)
            case .removed:
                try store.setDocument("", area: area, night: !night)
            case .custom:
                try store.setDocument(
                    LayoutHTMLParser.serialize(nodes),
                    area: area, night: !night)
            }
            message = "已复制到\(night ? "日间" : "夜间")并生效"
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - 树操作（纯函数，改完由调用方校验限额）

enum LayoutTreeOps {
    static func newID() -> String {
        "e" + UUID().uuidString.prefix(8).lowercased()
    }

    static func find(id: String, in nodes: [LayoutNode]) -> LayoutNode? {
        for node in nodes {
            if node.id == id { return node }
            if let found = find(id: id, in: node.children) {
                return found
            }
        }
        return nil
    }

    static func update(
        id: String, in nodes: inout [LayoutNode],
        _ transform: (inout LayoutNode) -> Void
    ) {
        for index in nodes.indices {
            if nodes[index].id == id {
                transform(&nodes[index])
                return
            }
            update(id: id, in: &nodes[index].children, transform)
        }
    }

    static func insert(
        _ node: LayoutNode, parentID: String?,
        into nodes: inout [LayoutNode]
    ) {
        guard let parentID else {
            nodes.append(node)
            return
        }
        update(id: parentID, in: &nodes) { $0.children.append(node) }
    }

    @discardableResult
    static func remove(id: String, in nodes: inout [LayoutNode]) -> LayoutNode? {
        if let index = nodes.firstIndex(where: { $0.id == id }) {
            return nodes.remove(at: index)
        }
        for index in nodes.indices {
            if let removed = remove(id: id, in: &nodes[index].children) {
                return removed
            }
        }
        return nil
    }

    static func move(id: String, offset: Int, in nodes: inout [LayoutNode]) {
        if let index = nodes.firstIndex(where: { $0.id == id }) {
            let target = index + offset
            guard nodes.indices.contains(target) else { return }
            nodes.swapAt(index, target)
            return
        }
        for index in nodes.indices {
            move(id: id, offset: offset, in: &nodes[index].children)
        }
    }

    /// 包裹：选中节点外面套一层容器（原位置不变）。
    static func wrap(id: String, in nodes: inout [LayoutNode]) {
        if let index = nodes.firstIndex(where: { $0.id == id }) {
            let child = nodes[index]
            nodes[index] = LayoutNode(
                id: newID(), tag: "div",
                attributes: ["style":
                    "display:flex;flex-direction:column;gap:8px"],
                children: [child])
            return
        }
        for index in nodes.indices {
            wrap(id: id, in: &nodes[index].children)
        }
    }

    /// 拆开：容器子节点提升到容器原位置（script 子节点随数据容器
    /// 一起拆会失去来源，调用方校验会拦下并回退）。
    static func unwrap(id: String, in nodes: inout [LayoutNode]) {
        if let index = nodes.firstIndex(where: { $0.id == id }) {
            let children = nodes[index].children
            nodes.replaceSubrange(index...index, with: children)
            return
        }
        for index in nodes.indices {
            unwrap(id: id, in: &nodes[index].children)
        }
    }

    static func moveInto(
        id: String, targetID: String, in nodes: inout [LayoutNode]
    ) {
        guard id != targetID,
              let node = find(id: id, in: nodes),
              find(id: targetID, in: [node]) == nil else {
            return
        }
        guard let removed = remove(id: id, in: &nodes) else { return }
        update(id: targetID, in: &nodes) { $0.children.append(removed) }
    }

    struct FlatRow {
        var node: LayoutNode
        var depth: Int
    }

    static func flatten(_ nodes: [LayoutNode]) -> [FlatRow] {
        var rows: [FlatRow] = []
        func walk(_ list: [LayoutNode], depth: Int) {
            for node in list {
                rows.append(FlatRow(node: node, depth: depth))
                walk(node.children, depth: depth + 1)
            }
        }
        walk(nodes, depth: 0)
        return rows
    }

    /// 可移入的目标容器：排除选中节点自身子树内的容器。
    static func containers(
        in nodes: [LayoutNode], excludingSubtreeOf excludedID: String
    ) -> [LayoutNode] {
        var result: [LayoutNode] = []
        func walk(_ list: [LayoutNode], excluded: Bool) {
            for node in list {
                let nowExcluded = excluded || node.id == excludedID
                if !nowExcluded,
                   node.isContainerTag || node.tag == "cay-data" {
                    result.append(node)
                }
                walk(node.children, excluded: nowExcluded)
            }
        }
        walk(nodes, excluded: false)
        return result
    }

    // MARK: style 声明读写（保留未知声明）

    static func styleDeclarations(
        _ raw: String?
    ) -> [(key: String, value: String)] {
        guard let raw else { return [] }
        return raw.split(separator: ";").compactMap { part in
            let pair = part.split(
                separator: ":", maxSplits: 1,
                omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            return (
                pair[0].trimmingCharacters(in: .whitespaces).lowercased(),
                pair[1].trimmingCharacters(in: .whitespaces))
        }
    }

    static func styleValue(_ raw: String?, key: String) -> String {
        styleDeclarations(raw).last { $0.key == key }?.value ?? ""
    }

    static func settingStyle(
        _ raw: String?, key: String, value: String?
    ) -> String {
        var declarations = styleDeclarations(raw)
            .filter { $0.key != key }
        if let value, !value.isEmpty {
            declarations.append((key, value))
        }
        return declarations
            .map { "\($0.key):\($0.value)" }
            .joined(separator: ";")
    }

    // MARK: 新节点模板

    static func defaultTemplate(area: LayoutArea) -> [LayoutNode] {
        let slots = area.slotNames.map { slotNode($0) }
        return [LayoutNode(
            id: newID(), tag: "div",
            attributes: ["style":
                "display:flex;flex-direction:column;gap:12px"],
            children: slots)]
    }

    static func textNode(_ text: String) -> LayoutNode {
        LayoutNode(id: newID(), tag: "p", text: text)
    }

    static func headingNode(_ text: String) -> LayoutNode {
        LayoutNode(id: newID(), tag: "h2", text: text)
    }

    static func spacerNode() -> LayoutNode {
        LayoutNode(id: newID(), tag: "cay-spacer",
                   attributes: ["style": "height:16px"])
    }

    static func dividerNode() -> LayoutNode {
        LayoutNode(id: newID(), tag: "hr")
    }

    static func containerNode() -> LayoutNode {
        LayoutNode(
            id: newID(), tag: "div",
            attributes: ["style":
                "display:flex;flex-direction:column;gap:8px;padding:12px"],
            children: [textNode("容器内容")])
    }

    static func glassContainerNode() -> LayoutNode {
        LayoutNode(
            id: newID(), tag: "div",
            attributes: ["style":
                "display:flex;flex-direction:column;gap:8px;"
                + "padding:16px;background:glass;border-radius:22px"],
            children: [textNode("液态玻璃容器")])
    }

    static func slotNode(_ name: String) -> LayoutNode {
        LayoutNode(id: newID(), tag: "cay-slot",
                   attributes: ["name": name])
    }

    static func imageNode() -> LayoutNode {
        LayoutNode(id: newID(), tag: "cay-image",
                   attributes: ["src": "", "alt": "图片"])
    }

    static func bookNode() -> LayoutNode {
        LayoutNode(id: newID(), tag: "cay-book",
                   attributes: ["title": "{{title}}",
                                "author": "{{author}}",
                                "cover": "{{coverUrl}}"])
    }

    static func dataNode() -> LayoutNode {
        let script = """
        // async function(ctx) 函数体，return JSON
        return { items: [
          { title: "示例书一", author: "作者甲", coverUrl: "" },
          { title: "示例书二", author: "作者乙", coverUrl: "" }
        ] };
        """
        return LayoutNode(
            id: newID(), tag: "cay-data",
            attributes: ["style":
                "display:flex;flex-direction:column;gap:8px"],
            children: [
                LayoutNode(id: newID(), tag: "script", text: script),
                LayoutNode(
                    id: newID(), tag: "div",
                    attributes: ["each": "items", "limit": "10"],
                    children: [bookNode()]),
            ])
    }
}

// MARK: - 树行与预览小件（独立 struct）

struct LayoutTreeRow: View {
    let row: LayoutTreeOps.FlatRow
    let selected: Bool
    let palette: ReaderPalette

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(selected ? palette.accent
                    : palette.secondaryText)
                .frame(width: 20)
            Text(row.node.summary)
                .font(.subheadline)
                .foregroundStyle(row.node.isHidden
                    ? palette.secondaryText : palette.text)
                .lineLimit(1)
            if row.node.isHidden {
                Text("已隐藏")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Spacer()
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(palette.accent)
            }
        }
        .padding(.leading, CGFloat(row.depth) * 18)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .background(selected ? palette.accent.opacity(0.10) : Color.clear)
    }

    private var icon: String {
        switch row.node.tag {
        case "cay-slot": return "rectangle.dashed"
        case "cay-data": return "curlybraces"
        case "script": return "chevron.left.forwardslash.chevron.right"
        case "cay-image": return "photo"
        case "cay-book": return "book"
        case "cay-spacer", "br": return "arrow.up.and.down"
        case "hr": return "minus"
        default:
            return row.node.isTextTag ? "textformat" : "square.stack.3d.up"
        }
    }
}

struct LayoutProviderPreviewRow: View {
    let spec: LayoutProviderSpec
    let state: LayoutProviderState
    let palette: ReaderPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(spec.kindTitle)
                    .font(.caption.weight(.semibold))
                Text(state.statusText)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(2)
                Spacer()
            }
            if state.status == .loaded {
                Text(state.value.jsonText(
                    truncatedTo: LayoutProviderLimits.previewJSONLimit))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(palette.secondaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        palette.artFill,
                        in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

struct LayoutPreviewFullscreen: View {
    let area: LayoutArea
    let nodes: [LayoutNode]
    let night: Bool
    @ObservedObject var session: LayoutProviderSession
    var highlightNodeID: String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var palette

    var body: some View {
        NavigationStack {
            ScrollView {
                LayoutDocumentView(
                    nodes: nodes,
                    slots: LayoutSampleSlots.slots(for: area),
                    session: session,
                    context: LayoutSampleSlots.context(for: area),
                    night: night,
                    autoLoadProviders: false,
                    highlightNodeID: highlightNodeID)
                    .padding(16)
            }
            .background(palette.base)
            .navigationTitle("\(area.title)预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 预览示例插槽

enum LayoutSampleSlots {
    static func slots(for area: LayoutArea) -> [LayoutSlot] {
        area.slotNames.map { name in
            LayoutSlot(name) {
                LayoutSampleSlotView(area: area, name: name)
            }
        }
    }

    static func context(for area: LayoutArea) -> LayoutContext {
        var context = LayoutContext(area: area)
        context.book = [
            "name": .string("示例书名"),
            "author": .string("示例作者"),
            "bookUrl": .string(""),
            "coverUrl": .string(""),
            "kind": .string("玄幻"),
            "chapterCount": .number(128),
            "progressIndex": .number(12),
        ]
        context.chapter = [
            "title": .string("第 13 章 示例章节"),
            "index": .number(12),
        ]
        return context
    }
}

/// 示例插槽内容：书架类给 6 本示例书，其余给带名的占位卡，
/// 让草稿预览能看出插槽位置与尺寸。
struct LayoutSampleSlotView: View {
    let area: LayoutArea
    let name: String
    @Environment(\.appPalette) private var palette

    var body: some View {
        if name == "books" || name == "list" && area == .shelfBooks {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: 12),
                    count: 3),
                spacing: 12
            ) {
                ForEach(1...6, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(palette.cardFill)
                            .aspectRatio(3.0 / 4.0, contentMode: .fit)
                            .overlay {
                                Image(systemName: "book.closed")
                                    .foregroundStyle(palette.secondaryText)
                            }
                        Text("示例书 \(index)")
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                        Text("示例作者")
                            .font(.caption2)
                            .foregroundStyle(palette.secondaryText)
                    }
                }
            }
        } else {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.dashed")
                    .foregroundStyle(palette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("原生组件 · \(name)")
                        .font(.subheadline.weight(.medium))
                    Text("实际页面这里是\(area.title)的真实组件")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                Spacer()
            }
            .padding(14)
            .background(
                palette.cardFill,
                in: RoundedRectangle(cornerRadius: 14,
                                     style: .continuous))
        }
    }
}
