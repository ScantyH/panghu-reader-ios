import SwiftUI

struct UsersView: View {
    @EnvironmentObject private var session: Session
    @State private var users: [UserRow] = []
    @State private var loading = true
    @State private var message: String?
    @State private var showAdd = false
    @State private var editing: UserRow?
    @State private var newName = ""
    @State private var newPassword = ""

    var body: some View {
        List {
            ForEach(users) { user in
                row(user)
                    .swipeActions {
                        if !user.current {
                            Button(role: .destructive) {
                                Task { await remove(user) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                    .contextMenu {
                        Button(user.isAdmin ? "降为普通用户" : "设为管理员") {
                            Task { await toggleRole(user) }
                        }
                        if !user.isAdmin {
                            Button("配额与权限") { editing = user }
                            Button("分配我的书源") { Task { await copyLibrary(user) } }
                        }
                    }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("用户管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    newName = ""
                    newPassword = ""
                    showAdd = true
                } label: {
                    Image(systemName: "person.badge.plus")
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $showAdd) { addSheet }
        .sheet(item: $editing) { user in
            UserSettingsSheet(user: user) {
                Task { await load() }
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

    private func row(_ user: UserRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(user.username).font(.subheadline.weight(.medium))
                if user.current {
                    Text("当前").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(user.isAdmin ? "管理员" : "普通用户")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !user.isAdmin {
                Text("书籍 \(user.bookLimit == 0 ? "不限" : "\(user.bookLimit)") · 书源 \(user.sourceLimit == 0 ? "不限" : "\(user.sourceLimit)")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text([
                    user.allowEditSources ? "可编辑书源" : "书源只读",
                    user.allowWebdav ? "WebDAV 开" : "WebDAV 关",
                    user.allowWarehouse ? "书仓开" : "书仓关",
                ].joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if !user.note.isEmpty {
                Text(user.note).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if !user.isAdmin { editing = user }
        }
    }

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section("新账号") {
                    TextField("用户名", text: $newName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码（至少 6 位）", text: $newPassword)
                }
                Section {
                    Text("新账号默认是普通用户，可在列表中给它设配额与权限。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("添加用户")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAdd = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") { Task { await addUser() } }
                        .disabled(newName.trimmingCharacters(in: .whitespaces).count < 2 || newPassword.count < 6)
                }
            }
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        do {
            users = try await client.userList()
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }

    private func addUser() async {
        guard let client = session.client else { return }
        do {
            _ = try await client.register(username: newName.trimmingCharacters(in: .whitespaces), password: newPassword)
            showAdd = false
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func toggleRole(_ user: UserRow) async {
        guard let client = session.client else { return }
        do {
            try await client.setUserRole(username: user.username, role: user.isAdmin ? "user" : "admin")
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func remove(_ user: UserRow) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteUser(username: user.username)
            users.removeAll { $0.username == user.username }
        } catch {
            message = error.localizedDescription
        }
    }

    private func copyLibrary(_ user: UserRow) async {
        guard let client = session.client else { return }
        do {
            try await client.copyUserLibrary(username: user.username)
            message = "已把我的书源与 RSS 复制给 \(user.username)"
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct UserSettingsSheet: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    let user: UserRow
    let onSaved: () -> Void

    @State private var note = ""
    @State private var bookLimit = ""
    @State private var sourceLimit = ""
    @State private var allowWebdav = false
    @State private var allowWarehouse = false
    @State private var allowEditSources = false
    @State private var allowEditRss = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("备注") {
                    TextField("例如：家人 / 手机端", text: $note)
                }
                Section("配额（0 = 不限）") {
                    LabeledContent("书籍上限") {
                        TextField("0", text: $bookLimit).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("书源上限") {
                        TextField("0", text: $sourceLimit).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    }
                }
                Section("功能") {
                    Toggle("编辑书源", isOn: $allowEditSources)
                    Toggle("编辑 RSS 源", isOn: $allowEditRss)
                    Toggle("WebDAV", isOn: $allowWebdav)
                    Toggle("书仓", isOn: $allowWarehouse)
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle(user.username)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }
                }
            }
            .onAppear {
                note = user.note
                bookLimit = String(user.bookLimit)
                sourceLimit = String(user.sourceLimit)
                allowWebdav = user.allowWebdav
                allowWarehouse = user.allowWarehouse
                allowEditSources = user.allowEditSources
                allowEditRss = user.allowEditRss
            }
        }
    }

    private func save() async {
        guard let client = session.client else { return }
        do {
            try await client.setUserSettings(
                username: user.username,
                note: note,
                bookLimit: Int(bookLimit) ?? 0,
                sourceLimit: Int(sourceLimit) ?? 0,
                webdav: allowWebdav,
                warehouse: allowWarehouse,
                editSources: allowEditSources,
                editRss: allowEditRss
            )
            onSaved()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
