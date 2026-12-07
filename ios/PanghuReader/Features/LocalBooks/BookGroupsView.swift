import SwiftUI

/// 「我的 → 数据 → 书籍与分组」
///
/// 后端模式和本地模式共用同一个页面：
/// - 列出所有书籍（本地书 + 网络书）的分组，未分组置顶；
/// - 点分组进入该组书籍列表；
/// - 右上角多功能按钮只有「调整分组顺序」和「删除分组」。
struct BookGroupsView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var sourceShelf = LocalSourceShelf.shared
    @State private var books: [Book] = []
    @State private var groups: [BookGroup] = []
    @State private var loading = true
    @State private var showOrder = false
    @State private var showDelete = false
    @State private var showNewGroup = false
    @State private var newGroupName = ""
    @State private var message: String?

    private var ungrouped: [Book] {
        let ids = Set(groups.map(\.groupId))
        return books.filter { !ids.contains($0.group) }
    }

    var body: some View {
        List {
            if loading && books.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载书籍…").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                if !ungrouped.isEmpty {
                    NavigationLink {
                        LocalBookGroupDetailView(title: "未分组", books: ungrouped)
                    } label: {
                        groupRow(icon: "tray", title: "未分组", count: ungrouped.count)
                    }
                }
                ForEach(groups) { group in
                    groupLink(group)
                }
            } header: {
                Text("分组（\(books.count) 本）")
            } footer: {
                Text("本地书和网络书都在这里；有未分组书籍时显示在最前。")
            }
        }
        .navigationTitle("书籍与分组")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        newGroupName = ""
                        showNewGroup = true
                    } label: {
                        Label("新建分组", systemImage: "plus")
                    }
                    Button {
                        showOrder = true
                    } label: {
                        Label("调整分组顺序", systemImage: "arrow.up.arrow.down")
                    }
                    Button(role: .destructive) {
                        showDelete = true
                    } label: {
                        Label("删除分组", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .onAppear {
            if !books.isEmpty { Task { await load() } }
        }
        .onChange(of: library.books) { _, _ in
            guard session.localMode else { return }
            Task { await load() }
        }
        .onChange(of: library.groups) { _, _ in
            guard session.localMode else { return }
            Task { await load() }
        }
        .onChange(of: sourceShelf.books) { _, _ in
            guard session.localMode else { return }
            Task { await load() }
        }
        .sheet(isPresented: $showOrder, onDismiss: { Task { await load() } }) {
            GroupOrderView(groups: groups)
        }
        .sheet(isPresented: $showDelete, onDismiss: { Task { await load() } }) {
            DeleteGroupsView(groups: groups, books: books)
        }
        .alert("新建分组", isPresented: $showNewGroup) {
            TextField("分组名称", text: $newGroupName)
            Button("创建") { createGroup() }
            Button("取消", role: .cancel) {}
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

    private func books(in group: BookGroup) -> [Book] {
        books.filter { $0.group == group.groupId }
    }

    private func groupLink(_ group: BookGroup) -> some View {
        let items = books(in: group)
        return NavigationLink {
            LocalBookGroupDetailView(title: group.groupName, books: items)
        } label: {
            groupRow(icon: "folder", title: group.groupName, count: items.count)
        }
    }

    private func groupRow(icon: String, title: String, count: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary)
            Text(title)
            Spacer()
            Text("\(count) 本")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func createGroup() {
        let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if session.localMode {
            library.addGroup(name)
            newGroupName = ""
            Task { await load() }
            return
        }
        guard let client = session.client else { return }
        Task {
            do {
                try await client.saveBookGroup(groupId: nil, name: name)
                newGroupName = ""
                await load()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func load() async {        if session.localMode {
            let snapshot = ShelfBridge.snapshot()
            books = snapshot.books
            groups = snapshot.groups
            loading = false
            return
        }
        guard let client = session.client else {
            loading = false
            return
        }
        loading = true
        do {
            async let shelf = client.bookshelf()
            async let groupList = client.groups()
            books = try await shelf
            let fetched = try await groupList
            groups = ShelfBridge.orderedGroups(
                fetched.filter { $0.groupId != 0 },
                scope: ShelfBridge.orderScope(session: session),
                local: false
            )
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }
}

/// 调整分组顺序（顺带可以新建分组）。拖动太容易误触，这里用上下箭头。
struct GroupOrderView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LocalLibrary.shared
    @State private var items: [BookGroup] = []
    @State private var newName = ""
    @State private var message: String?

    let groups: [BookGroup]

    var body: some View {
        NavigationStack {
            List {
                Section("新建分组") {
                    HStack {
                        TextField("分组名称", text: $newName)
                        Button("新建") { create() }
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Section {
                    if items.isEmpty {
                        Text("还没有自定义分组").foregroundStyle(.secondary)
                    }
                    ForEach(items.indices, id: \.self) { index in
                        HStack(spacing: 10) {
                            Text(items[index].groupName)
                            Spacer()
                            Button {
                                move(index, by: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == 0)
                            Button {
                                move(index, by: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .buttonStyle(.borderless)
                            .disabled(index >= items.count - 1)
                        }
                    }
                } header: {
                    Text("分组顺序")
                } footer: {
                    Text(session.localMode
                         ? "顺序只保存在本机，书架和书籍与分组会同步使用。"
                         : "顺序保存在本机，书架分组会按这个顺序显示。")
                }
            }
            .navigationTitle("调整分组顺序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { items = groups }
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

    private func move(_ index: Int, by offset: Int) {
        let target = index + offset
        guard items.indices.contains(index), items.indices.contains(target) else { return }
        items.swapAt(index, target)
        ShelfBridge.saveGroupOrder(items, scope: ShelfBridge.orderScope(session: session), local: session.localMode)
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if session.localMode {
            library.addGroup(name)
            newName = ""
            items = ShelfBridge.snapshot().groups
            return
        }
        guard let client = session.client else { return }
        Task {
            do {
                try await client.saveBookGroup(groupId: nil, name: name)
                newName = ""
                let fetched = try await client.groups()
                items = fetched.filter { $0.groupId != 0 }
                show("已新建分组「\(name)」")
            } catch {
                show(error.localizedDescription)
            }
        }
    }

    private func show(_ text: String) {
        message = text
    }
}

/// 删除分组：只删分组，书回到未分组。
struct DeleteGroupsView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LocalLibrary.shared
    @State private var items: [BookGroup] = []
    @State private var busy = false
    @State private var message: String?

    let groups: [BookGroup]
    /// 当前全部书：删分组后用它找出组内书、移回未分组（后端不做这步清理）。
    let books: [Book]

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Text("还没有自定义分组").foregroundStyle(.secondary)
                }
                ForEach(items) { group in
                    HStack {
                        Text(group.groupName)
                        Spacer()
                        Button(role: .destructive) {
                            Task { await delete(group) }
                        } label: {
                            Text("删除")
                        }
                        .buttonStyle(.borderless)
                        .disabled(busy)
                    }
                }
            }
            .navigationTitle("删除分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { items = groups }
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

    private func delete(_ group: BookGroup) async {
        busy = true
        if session.localMode {
            library.deleteGroup(group.groupName)
            LocalSourceShelf.shared.clearGroup(group.groupName)
            items.removeAll { $0.groupId == group.groupId }
            busy = false
            message = "已删除分组「\(group.groupName)」，书回到未分组"
            return
        }
        guard let client = session.client else {
            busy = false
            return
        }
        do {
            try await client.deleteBookGroup(groupId: group.groupId)
            let failed = await client.moveBooksToUngrouped(books.filter { $0.group == group.groupId })
            items.removeAll { $0.groupId == group.groupId }
            message = failed == 0
                ? "已删除分组「\(group.groupName)」，书回到未分组"
                : "分组已删，但 \(failed) 本书没能移回未分组，请稍后重试"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }
}
