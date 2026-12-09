import SwiftUI

struct ShelfGroupManagerView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss

    @Binding var groups: [BookGroup]
    let count: (BookGroup) -> Int
    /// 当前书架上的书：删分组后用它找出组内书、移回未分组（后端不做这步清理）。
    let books: [Book]
    let onChanged: () async -> Void

    private enum EditorMode: Identifiable {
        case add
        case rename(BookGroup)

        var id: String {
            switch self {
            case .add: return "add"
            case .rename(let group): return "rename-\(group.groupId)"
            }
        }

        var title: String {
            switch self {
            case .add: return "新建分组"
            case .rename: return "重命名分组"
            }
        }
    }

    @State private var editorMode: EditorMode?
    @State private var editorName = ""
    @State private var deleteTarget: BookGroup?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Section {
                        Text(message).font(.footnote).foregroundStyle(.red)
                    }
                }
                Section {
                    ForEach(groups.filter { $0.groupId != 0 }) { group in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(group.groupName).font(.subheadline)
                                Text("\(count(group)) 本")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("重命名") {
                                editorName = group.groupName
                                editorMode = .rename(group)
                            }
                            .font(.caption)
                            Button("删除", role: .destructive) {
                                deleteTarget = group
                            }
                            .font(.caption)
                        }
                    }
                    if groups.filter({ $0.groupId != 0 }).isEmpty {
                        Text("还没有自定义分组").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("书架分组")
                } footer: {
                    Text("删除分组不会删除书籍，书会回到未分组。")
                }
                ShelfGroupRuleSection(
                    groups: groups.map(\.groupName),
                    scope: ShelfBridge.orderScope(session: session),
                    organize: { await organize() }
                )
            }
            .navigationTitle("分组管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        editorName = ""
                        editorMode = .add
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert(editorMode?.title ?? "分组", isPresented: Binding(
                get: { editorMode != nil },
                set: { if !$0 { editorMode = nil } }
            )) {
                TextField("分组名称", text: $editorName)
                Button("保存") { saveEditor() }
                Button("取消", role: .cancel) { editorMode = nil }
            }
            .confirmationDialog("删除分组「\(deleteTarget?.groupName ?? "")」？", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ), titleVisibility: .visible) {
                Button("删除分组，书籍移到未分组", role: .destructive) {
                    guard let group = deleteTarget else { return }
                    Task { await delete(group) }
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            }
        }
    }

    private func saveEditor() {
        guard let mode = editorMode else { return }
        let name = editorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        editorMode = nil
        Task {
            switch mode {
            case .add:
                await save(nil, name)
            case .rename(let group):
                await save(group.groupId, name)
            }
        }
    }

    private func save(_ groupId: Int?, _ name: String) async {
        guard let client = session.client else { return }
        do {
            try await client.saveBookGroup(groupId: groupId, name: name)
            await onChanged()
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    /// 按规则整理现有书籍：只动没手动移过分组的书；已在目标分组里的不重复移。
    private func organize() async -> (organized: Int, skipped: Int) {
        guard let client = session.client else { return (0, 0) }
        let scope = ShelfBridge.orderScope(session: session)
        let store = ShelfGroupRuleStore.shared
        let result = store.plan(for: books, groups: groups.map(\.groupName), scope: scope)
        var moved = 0
        let byTarget = Dictionary(grouping: result.apply, by: { $0.group })
        for (name, items) in byTarget {
            guard let target = groups.first(where: { $0.groupName == name }) else { continue }
            let urls = items.map { $0.book.bookUrl }.filter { url in
                books.first(where: { $0.bookUrl == url })?.group != target.groupId
            }
            guard !urls.isEmpty else { continue }
            do {
                let batch = try await client.saveBookGroupIds(bookUrls: urls, groupId: target.groupId)
                moved += urls.count - batch.notFound.count
            } catch let error as APIError where error.isNotFound {
                // 老后端（2.0.15）没有批量端点：逐个走旧接口。
                for url in urls {
                    do {
                        try await client.saveBookGroupId(bookUrl: url, groupId: target.groupId)
                        moved += 1
                    } catch { }
                }
            } catch {
                // 这一组失败留到下次整理，不拦其它组。
            }
        }
        await onChanged()
        return (moved, result.skippedManual)
    }

    private func delete(_ group: BookGroup) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteBookGroup(groupId: group.groupId)
            let failed = await client.moveBooksToUngrouped(books.filter { $0.group == group.groupId })
            await onChanged()
            message = failed == 0
                ? nil
                : "分组已删，但 \(failed) 本书没能移回未分组，请稍后重试"
        } catch {
            message = error.localizedDescription
        }
    }
}
