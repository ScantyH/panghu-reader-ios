import SwiftUI
import PhotosUI
import UIKit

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
    @State private var avatarItem: PhotosPickerItem?
    @State private var avatarBusy = false
    @State private var avatarOverride = ""
    @State private var confirmLogout = false
    @ObservedObject private var avatars = UserAvatarStore.shared
    @AppStorage("app.appearance") private var appearance = "system"

    private var localAvatar: UIImage? {
        session.localMode ? avatars.image : nil
    }

    private var remoteAvatar: String {
        if session.localMode { return "" }
        return avatarOverride.isEmpty ? (info?.avatar ?? "") : avatarOverride
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    UserAvatarView(localImage: localAvatar, remoteAvatar: remoteAvatar, size: 72)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(session.username.isEmpty ? (session.localMode ? "本地用户" : "未登录") : session.username)
                            .font(.headline)
                        Text(session.localMode ? "本地模式 · 头像只保存在本机" : (info?.role == "admin" ? "管理员" : "普通用户"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        PhotosPicker(selection: $avatarItem, matching: .images) {
                            Label("选择头像", systemImage: "photo")
                                .font(.caption)
                        }
                        .disabled(avatarBusy)
                    }
                }
                .padding(.vertical, 4)

                if localAvatar != nil || !remoteAvatar.isEmpty {
                    Button("移除头像", role: .destructive) {
                        Task { await removeAvatar() }
                    }
                    .disabled(avatarBusy)
                }
            } header: {
                Text("头像")
            } footer: {
                Text(session.localMode
                     ? "本地模式头像来自相册，仅保存在本机，不会上传。"
                     : "头像保存到后端账号；没有设置时显示默认占位。")
            }

            Section("账号") {
                LabeledContent("用户名", value: session.username)
                LabeledContent("角色", value: info?.role == "admin" ? "管理员" : "普通用户")
                LabeledContent("实例", value: session.localMode ? "本地模式" : (session.instance.isEmpty ? "未设置" : session.instance))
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

            Section("显示") {
                Picker("外观", selection: $appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
                .pickerStyle(.segmented)
            }

            if !session.localMode {
                Section("账号操作") {
                    if info?.role == "admin" {
                        NavigationLink {
                            UsersView()
                        } label: {
                            Label("用户管理", systemImage: "person.2")
                        }
                    }
                    Button("退出登录", role: .destructive) { confirmLogout = true }
                }
            }
        }
        .navigationTitle("账号")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onChange(of: avatarItem) { item in
            guard let item else { return }
            Task {
                defer { avatarItem = nil }
                if let data = try? await item.loadTransferable(type: Data.self) {
                    await applyAvatar(data)
                }
            }
        }
        .confirmationDialog("退出后回到连接页，可以换服务器或换账号；本地阅读缓存会保留。", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) {
                Task { await session.signOutRemotely() }
            }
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

    private func load() async {
        newUsername = session.username
        guard let client = session.client else { return }
        info = try? await client.userInfo()
    }

    private func applyAvatar(_ data: Data) async {
        avatarBusy = true
        defer { avatarBusy = false }
        if session.localMode {
            UserAvatarStore.shared.save(data)
            return
        }
        guard let client = session.client,
              let image = UIImage(data: data),
              var jpeg = UserAvatarStore.resizedJPEG(image, maxSide: 512, quality: 0.82) else {
            message = "这张图片无法处理"
            return
        }
        var quality: CGFloat = 0.82
        while jpeg.count > 580_000, quality > 0.3 {
            quality -= 0.12
            jpeg = UserAvatarStore.resizedJPEG(image, maxSide: 512, quality: quality) ?? jpeg
        }
        do {
            let saved = try await client.setAvatar(dataURL: "data:image/jpeg;base64," + jpeg.base64EncodedString())
            avatarOverride = saved
            info = try? await client.userInfo()
        } catch {
            message = error.localizedDescription
        }
    }

    private func removeAvatar() async {
        avatarBusy = true
        defer { avatarBusy = false }
        if session.localMode {
            UserAvatarStore.shared.remove()
            return
        }
        guard let client = session.client else { return }
        do {
            avatarOverride = try await client.setAvatar(dataURL: "")
        } catch {
            message = error.localizedDescription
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
