import SwiftUI

struct AccountView: View {
    @EnvironmentObject private var session: Session
    @State private var info: UserInfo?
    @State private var oldPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var saving = false
    @State private var message: String?
    @State private var newUsername = ""
    @State private var savingName = false

    var body: some View {
        Form {
            Section("账号") {
                LabeledContent("用户名", value: session.username)
                LabeledContent("角色", value: info?.role == "admin" ? "管理员" : "普通用户")
                LabeledContent("实例", value: session.instance)
            }

            Section {
                TextField("新用户名", text: $newUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(savingName ? "保存中…" : "保存用户名") {
                    Task { await saveUsername() }
                }
                .disabled(savingName ||
                          newUsername.trimmingCharacters(in: .whitespaces).count < 2 ||
                          newUsername == session.username)
            } header: {
                Text("修改用户名")
            } footer: {
                Text("改完用新用户名登录；已有登录态不受影响。")
            }

            Section {
                SecureField("原密码", text: $oldPassword)
                SecureField("新密码（至少 6 位）", text: $newPassword)
                SecureField("确认新密码", text: $confirmPassword)
                Button(saving ? "保存中…" : "保存密码") {
                    Task { await save() }
                }
                .disabled(saving || newPassword.count < 6 || newPassword != confirmPassword)
            } header: {
                Text("修改密码")
            } footer: {
                Text("首次设置密码时原密码可留空；修改后需要重新登录。")
            }
        }
        .navigationTitle("账号与密码")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            newUsername = session.username
            if let client = session.client {
                info = try? await client.userInfo()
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

    private func saveUsername() async {
        guard let client = session.client else { return }
        savingName = true
        do {
            let name = try await client.renameUser(username: newUsername.trimmingCharacters(in: .whitespaces))
            session.username = name
            newUsername = name
            message = "用户名已改为 \(name)"
        } catch {
            message = error.localizedDescription
        }
        savingName = false
    }

    private func save() async {
        guard let client = session.client else { return }
        guard newPassword == confirmPassword else {
            message = "两次输入的新密码不一致"
            return
        }
        saving = true
        do {
            try await client.changePassword(old: oldPassword, new: newPassword)
            message = "密码已更新，请重新登录"
            oldPassword = ""
            newPassword = ""
            confirmPassword = ""
        } catch {
            message = error.localizedDescription
        }
        saving = false
    }
}
