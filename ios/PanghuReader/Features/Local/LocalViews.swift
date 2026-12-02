import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - 无后端主界面

struct LocalMainView: View {
    var body: some View {
        TabView {
            LocalShelfView()
                .tabItem { Label("书架", systemImage: "books.vertical") }
            LocalExploreHomeView()
                .tabItem { Label("发现", systemImage: "safari") }
            LocalStatsView()
                .tabItem { Label("统计", systemImage: "chart.bar") }
            LocalSettingsView()
                .tabItem { Label("我的", systemImage: "person") }
        }
        .tint(.accentColor)
    }
}

// MARK: - 本地书架

struct LocalShelfView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject private var library = LocalLibrary.shared
    @State private var importing = false
    @State private var message: String?
    @State private var pendingDelete: LocalBook?
    @State private var detailBook: LocalBook?
    @State private var showSources = false
    @AppStorage("local.shelf.group") private var selectedGroupRaw = ""

    private var selectedGroup: String? {
        selectedGroupRaw.isEmpty ? nil : selectedGroupRaw
    }
    @State private var showNewGroup = false
    @State private var newGroupName = ""
    @State private var showGroupManager = false
    @State private var layout = "grid"
    @State private var displayLimit = 60
    @State private var shelfQuery = ""
    @State private var showShelfSearch = false

    private var visibleBooks: [LocalBook] {
        let key = shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [LocalBook]
        if let selectedGroup {
            base = selectedGroup == "__none__"
                ? library.books.filter { $0.group == nil || $0.group?.isEmpty == true }
                : library.books.filter { $0.group == selectedGroup }
        } else {
            base = library.books
        }
        return key.isEmpty ? base : base.filter {
            $0.title.localizedCaseInsensitiveContains(key) || $0.author.localizedCaseInsensitiveContains(key)
        }
    }

    private var pagedBooks: [LocalBook] {
        Array(visibleBooks.prefix(displayLimit))
    }

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 16)]
    private let compactColumns = [GridItem(.adaptive(minimum: 78), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if showShelfSearch {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索书名或作者", text: $shelfQuery)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !shelfQuery.isEmpty {
                            Button { shelfQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }
                if library.books.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("本地书架还是空的")
                            .font(.headline)
                        Text("点右上角导入 TXT / EPUB / DOCX / PDF / MOBI / AZW3，不需要后端也能直接阅读；EPUB 会读取封面和目录。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 40)
                    .padding(.top, 120)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                groupChip("全部", value: nil).id("all")
                                ForEach(library.groups, id: \.self) { group in
                                    groupChip(group, value: group)
                                        .id(group)
                                        .contextMenu {
                                            Button("删除分组", role: .destructive) {
                                                library.deleteGroup(group)
                                                if selectedGroup == group { selectedGroupRaw = "" }
                                            }
                                        }
                                }
                                groupChip("未分组", value: "__none__").id("none")
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                        }
                        .onAppear {
                            if let selectedGroup { proxy.scrollTo(selectedGroup == "__none__" ? "none" : selectedGroup, anchor: .leading) }
                        }
                        .onChange(of: selectedGroupRaw) { _, value in
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo(value.isEmpty ? "all" : (value == "__none__" ? "none" : value), anchor: .leading)
                            }
                        }
                    }
                    if showShelfSearch, shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass").font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                            Text("输入书名或作者搜索书架").font(.footnote).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                    } else if layout == "list" {
                        LazyVStack(spacing: 0) {
                            ForEach(pagedBooks) { book in
                                Button {
                                    detailBook = book
                                } label: {
                                    localBookRow(book)
                                }
                                .buttonStyle(.plain)
                                .onAppear {
                                    if book.id == pagedBooks.last?.id, pagedBooks.count < visibleBooks.count { displayLimit += 60 }
                                }
                                Divider().padding(.leading, 70)
                            }
                        }
                        .padding(20)
                    } else {
                        LazyVGrid(columns: layout == "compact" ? compactColumns : columns, alignment: .leading, spacing: layout == "compact" ? 14 : 22) {
                            ForEach(pagedBooks) { book in
                                Button {
                                    detailBook = book
                                } label: {
                                    LocalBookCell(book: book, coverURL: library.coverURL(for: book))
                                }
                                .buttonStyle(PressableCardStyle())
                                .onAppear {
                                    if book.id == pagedBooks.last?.id, pagedBooks.count < visibleBooks.count { displayLimit += 60 }
                                }
                                .contextMenu {
                                    Menu("移到分组") {
                                        Button("未分组") { library.setGroup(nil, for: book) }
                                        ForEach(library.groups, id: \.self) { group in
                                            Button(group) { library.setGroup(group, for: book) }
                                        }
                                    }
                                    Button {
                                        pendingDelete = book
                                    } label: {
                                        Label("删除本地书", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(20)
                    }
                }
            }
            .navigationTitle("本地书架")
            .sheet(isPresented: $showSources) {
                NavigationStack { LocalSourcesView() }
            }
            .sheet(item: $detailBook) { book in
                NavigationStack {
                    LocalBookDetailView(book: book)
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showShelfSearch.toggle()
                        if !showShelfSearch { shelfQuery = "" }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            library.reload()
                            message = "已刷新本地书架"
                        } label: {
                            Label("更新目录", systemImage: "arrow.clockwise")
                        }
                        Button {
                            importing = true
                        } label: {
                            Label("本地书", systemImage: "plus")
                        }
                        Button {
                            showGroupManager = true
                        } label: {
                            Label("书架分组", systemImage: "square.grid.2x2")
                        }
                        Menu {
                            Button { layout = "grid" } label: { Label("网格", systemImage: "square.grid.2x2") }
                            Button { layout = "list" } label: { Label("列表", systemImage: "list.bullet") }
                            Button { layout = "compact" } label: { Label("紧凑", systemImage: "rectangle.grid.1x2") }
                        } label: {
                            Label("书架布局", systemImage: "square.grid.3x3")
                        }
                        NavigationLink {
                            LocalStorageUsageView()
                        } label: {
                            Label("文件管理", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showGroupManager) {
                LocalBookGroupManagerView()
            }
            .sheet(isPresented: $importing) {
                MultiDocumentPicker { urls in
                    importing = false
                    var imported = 0
                    var failures: [String] = []
                    for url in urls {
                        do {
                            _ = try LocalLibrary.shared.importFile(url: url)
                            imported += 1
                        } catch {
                            failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                        }
                    }
                    if failures.isEmpty {
                        message = "已导入 \(imported) 本本地书"
                    } else {
                        message = "已导入 \(imported) 本；失败 \(failures.count) 个：\(failures.prefix(3).joined(separator: "；"))"
                    }
                } onCancel: {
                    importing = false
                }
            }
            .confirmationDialog("删除后无法恢复，确定移除这本本地书？", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let book = pendingDelete { library.delete(book) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            }
            .alert("新建分组", isPresented: $showNewGroup) {
                TextField("分组名称", text: $newGroupName)
                Button("创建") {
                    library.addGroup(newGroupName)
                    selectedGroupRaw = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                    newGroupName = ""
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("分组只保存在本机。")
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
    }

    private func localBookRow(_ book: LocalBook) -> some View {
        HStack(spacing: 12) {
            LocalCoverView(book: book, coverURL: library.coverURL(for: book))
                .frame(width: 46, height: 62)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(book.author.isEmpty ? "本地书籍" : book.author)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("\(book.chapters.count) 章 · \(book.groupName)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func groupChip(_ title: String, value: String?) -> some View {
        Button {
            selectedGroupRaw = value ?? ""
        } label: {
            Text(title)
                .font(.caption.weight(selectedGroup == value ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selectedGroup == value ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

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

struct LocalSettingsView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var avatars = UserAvatarStore.shared
    @State private var showSwitchServer = false
    @AppStorage("app.appearance") private var appearance = "system"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        AccountView()
                    } label: {
                        HStack(spacing: 14) {
                            UserAvatarView(localImage: avatars.image, remoteAvatar: "", size: 54)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(session.username.isEmpty ? "本地用户" : session.username).font(.headline)
                                Text("本地模式").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                Section("显示") {
                    Picker("外观", selection: $appearance) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }
                    .pickerStyle(.segmented)
                }
                Section("阅读") {
                    NavigationLink {
                        LocalSourcesView()
                    } label: {
                        Label("书源管理", systemImage: "link")
                    }
                    NavigationLink {
                        LocalAllBookmarksView()
                    } label: {
                        Label("书签", systemImage: "bookmark")
                    }
                    NavigationLink {
                        LocalRssView()
                    } label: {
                        Label("RSS 订阅", systemImage: "dot.radiowaves.left.and.right")
                    }
                    NavigationLink {
                        LocalReplaceRulesView()
                    } label: {
                        Label("替换规则", systemImage: "wand.and.stars")
                    }
                }
                Section("数据") {
                    NavigationLink {
                        LocalBookGroupsView()
                    } label: {
                        Label("本地书与分组", systemImage: "folder.badge.plus")
                    }
                    NavigationLink {
                        LocalCacheView()
                    } label: {
                        Label("章节缓存", systemImage: "internaldrive")
                    }
                    NavigationLink {
                        LocalStorageUsageView()
                    } label: {
                        Label("存储用量", systemImage: "chart.pie")
                    }
                    NavigationLink {
                        LocalBackupView()
                    } label: {
                        Label("备份与恢复", systemImage: "externaldrive")
                    }
                }
                Section("设置") {
                    NavigationLink {
                        AboutView()
                    } label: {
                        Label("关于与版本信息", systemImage: "info.circle")
                    }
                }
                Section("服务器") {
                    Button {
                        showSwitchServer = true
                    } label: {
                        Label("切换后端 / 本地模式", systemImage: "arrow.triangle.2.circlepath")
                    }
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        Label("诊断日志", systemImage: "list.bullet.rectangle")
                    }
                    Button("退出本地模式", role: .destructive) {
                        session.exitLocalMode()
                    }
                }
            }
            .navigationTitle("我的")
            .sheet(isPresented: $showSwitchServer) {
                ServerSwitchView()
            }
        }
    }
}


private struct LocalBookCell: View {
    let book: LocalBook
    let coverURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            LocalCoverView(book: book, coverURL: coverURL)
                .aspectRatio(0.72, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.primary.opacity(0.06))
                )
                .shadow(color: .black.opacity(0.1), radius: 8, y: 4)
            Text(book.title)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .foregroundStyle(.primary)
            Text("\(book.chapters.count) 章 · 本地")
                .font(.caption2)
                .foregroundStyle(.secondary)
            ReadingProgressBar(value: book.readingProgress)
        }
    }
}


enum LocalBookTypes {
    static var allowed: [UTType] {
        var types: [UTType] = [.plainText, .text, .pdf, .data, .item]
        for ext in ["epub", "docx", "mobi", "azw3", "azw"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }
}

// MARK: - 本地书源 / 订阅

private struct LocalSourceImportPayload: Identifiable {
    let id = UUID()
    let items: [Any]
    let name: String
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
                                            Text("\(sources.count) 个书源 · \(sources.filter { sourceStore.isEnabled($0) }.count) 个已启用")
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
                var failed: [String] = []
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        let json = try JSONSerialization.jsonObject(with: data)
                        let parsed = Self.normalizeSourceObjects(json)
                        if parsed.isEmpty { failed.append(url.lastPathComponent) }
                        items.append(contentsOf: parsed)
                    } catch {
                        failed.append(url.lastPathComponent)
                    }
                }
                guard !items.isEmpty else {
                    message = failed.isEmpty ? "文件里没有可导入的书源" : "读取失败：\(failed.joined(separator: "、"))"
                    return
                }
                let payload = LocalSourceImportPayload(items: items, name: urls.count == 1 ? (urls.first?.lastPathComponent ?? "导入的书源.json") : "导入的书源（\(urls.count) 个文件）")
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
                                let items = Self.normalizeSourceObjects(json)
                                guard !items.isEmpty else {
                                    throw LocalLibraryError.message("没有可导入的书源")
                                }
                                let payload = LocalSourceImportPayload(items: items, name: "粘贴的书源.json")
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
                sourceLabel: payload.name
            ) { chosen in
                do {
                    let item = try store.importObjects(chosen, name: payload.name)
                    finishImport(item)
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
                let items = Self.normalizeSourceObjects(json)
                guard !items.isEmpty else {
                    throw LocalLibraryError.message("二维码里没有可导入的书源")
                }
                showQRImport = false
                let payload = LocalSourceImportPayload(items: items, name: "扫码导入的书源.json")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    pendingImport = payload
                }
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private static func normalizeSourceObjects(_ json: Any) -> [Any] {
        SourceImportSupport.objects(json).filter { $0 is [String: Any] }
    }

    private func finishImport(_ item: LocalSourceFile) {
        OfflineSourceStore.shared.reload()
        // 刚导入的书源直接启用，避免历史 enabledIDs 里没有它们导致搜索 0 结果。
        OfflineSourceStore.shared.enableAllExecutable()
        if let keySource = sourceStore.sources.first(where: {
            $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
        }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                editingSource = keySource
            }
            message = "已保存《\(item.name)》，\(item.count) 条；该源需要密钥，请填写后使用"
        } else {
            message = "已保存《\(item.name)》，\(item.count) 条"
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
        guard let data = try? JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted, .sortedKeys]) else { return }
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
            let items = Self.normalizeSourceObjects(json)
            guard !items.isEmpty else {
                throw LocalLibraryError.message("订阅里没有可导入的书源")
            }
            showRemote = false
            let payload = LocalSourceImportPayload(items: items, name: name)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                pendingImport = payload
            }
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func dateText(_ stamp: Double) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: stamp))
    }
}