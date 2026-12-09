import SwiftUI

struct LocalBookGroupManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LocalLibrary.shared

    @State private var showAdd = false
    @State private var newName = ""
    @State private var renameTarget: String?
    @State private var renameText = ""
    @State private var message: String?

    /// 按规则整理现有书籍：只动没手动移过分组的书；已在目标分组里的不重复移。
    /// 本地文件书与书源网络书共用同一套分组名。
    private func organize() async -> (organized: Int, skipped: Int) {
        let store = ShelfGroupRuleStore.shared
        let books = ShelfBridge.snapshot().books
        let result = store.plan(for: books, groups: library.groups, scope: "local")
        var moved = 0
        for (book, name) in result.apply {
            if ShelfBridge.groupName(for: book.group) == name { continue }
            if let local = ShelfBridge.localBook(for: book.bookUrl) {
                library.setGroup(name, for: local)
                moved += 1
            } else if let source = ShelfBridge.sourceBook(for: book.bookUrl) {
                LocalSourceShelf.shared.setGroup(name, for: source)
                moved += 1
            }
        }
        return (moved, result.skippedManual)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(library.groups, id: \.self) { group in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(group).font(.subheadline)
                                Text("\(library.books.filter { $0.group == group }.count) 本")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("重命名") {
                                renameTarget = group
                                renameText = group
                            }
                            .font(.caption)
                            Button("删除", role: .destructive) {
                                library.deleteGroup(group)
                                LocalSourceShelf.shared.clearGroup(group)
                                message = "已删除分组「\(group)」，书移到未分组"
                            }
                            .font(.caption)
                        }
                    }
                    if library.groups.isEmpty {
                        Text("还没有自定义分组").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("删除分组不会删除书籍。")
                }
                ShelfGroupRuleSection(
                    groups: library.groups,
                    scope: "local",
                    organize: { await organize() }
                )
            }
            .navigationTitle("书架分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        newName = ""
                        showAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("新建分组", isPresented: $showAdd) {
                TextField("分组名称", text: $newName)
                Button("创建") {
                    library.addGroup(newName)
                    newName = ""
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                NavigationStack {
                    Form {
                        TextField("分组名称", text: $renameText)
                    }
                    .navigationTitle("重命名分组")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { renameTarget = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                guard let old = renameTarget else { return }
                                let new = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !new.isEmpty else { return }
                                for book in library.books where book.group == old {
                                    library.setGroup(new, for: book)
                                }
                                library.deleteGroup(old)
                                library.addGroup(new)
                                LocalSourceShelf.shared.renameGroup(old, to: new)
                                renameTarget = nil
                                message = "已重命名为「\(new)」"
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }
}
