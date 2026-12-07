import SwiftUI

struct LoginView: View {
    @EnvironmentObject private var session: Session
    @State private var instance = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error = ""
    @State private var showPassword = false
    @State private var showAddress = false
    @State private var addressError = ""
    @FocusState private var focus: Field?

    private enum Field { case instance, username, password }

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    /// 地址是否走 http 明文：登录凭据会明文传输，仅可信局域网可接受。
    private func isHTTPAddress(_ raw: String) -> Bool {
        guard let url = APIClient.normalizeBase(raw) else { return false }
        return url.scheme?.lowercased() == "http"
    }

    var body: some View {
        ZStack {
            background
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    topBar
                    brand
                    welcome
                    addressRow
                    if isHTTPAddress(session.instance) {
                        Text("当前地址使用 http 明文连接，账号密码会以明文传输。仅建议在可信局域网内使用；如有条件，请改用 https 地址。")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    fields
                    toggles
                    loginButton
                    offlineButton
                    footnote
                    Text("胖虎阅读 iOS \(version)")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.35))
                        .frame(maxWidth: .infinity)
                        .padding(.top, 6)
                }
                .padding(.horizontal, 22)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            instance = session.instance
            // 没有服务器地址 = 全新安装/数据被清空。此时绝不再从 Keychain 回填，
            // 避免 iOS 卸载后保留的 Keychain 把上一次的账号密码带回登录页。
            if session.instance.isEmpty {
                username = ""
                password = ""
            } else {
                // 记住的账号密码只从 Keychain 回填，不再读 UserDefaults 明文。
                username = Keychain.read("savedUsername") ?? session.username
                if session.rememberPassword {
                    password = Keychain.read("password") ?? ""
                }
            }
        }
        .sheet(isPresented: $showAddress) {
            NavigationStack {
                Form {
                    Section {
                        TextField(Session.instancePlaceholder, text: $instance)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    } header: {
                        Text("服务地址")
                    } footer: {
                        Text("填你的 reader-panghu 服务地址，例如 服务器地址:端口。也可以留空使用本地模式。")
                    }
                    if isHTTPAddress(instance) {
                        Section {
                            Text("当前地址使用 http 明文连接，账号密码会以明文传输。仅建议在可信局域网内使用；如有条件，请改用 https 地址。")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }
                    if !addressError.isEmpty {
                        Section {
                            Text(addressError)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .navigationTitle("更改地址")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            let trimmed = instance.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                // 留空使用本地模式：清空地址后关闭弹窗。
                                session.instance = ""
                                instance = ""
                                addressError = ""
                                showAddress = false
                                return
                            }
                            session.instance = instance
                            if session.normalizeInstance() {
                                instance = session.instance
                                addressError = ""
                                showAddress = false
                            } else {
                                addressError = "地址不合法，请填写完整的服务器地址"
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .onChange(of: showAddress) { _, newValue in
            if newValue { addressError = "" }
        }
    }

    // MARK: - 背景与品牌

    private var background: some View {
        ZStack {
            Color(red: 0.10, green: 0.09, blue: 0.065).ignoresSafeArea()
            RadialGradient(
                colors: [Color(red: 0.96, green: 0.84, blue: 0.50).opacity(0.38), .clear],
                center: .topTrailing,
                startRadius: 10,
                endRadius: 520
            )
            .ignoresSafeArea()
            RadialGradient(
                colors: [Color(red: 0.99, green: 0.91, blue: 0.66).opacity(0.22), .clear],
                center: .bottomLeading,
                startRadius: 10,
                endRadius: 480
            )
            .ignoresSafeArea()
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                showAddress = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "server.rack")
                    Text("更改地址")
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
            }
            .buttonStyle(.plain)
            Spacer()
            Text("登录")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
            Spacer()
            Color.clear.frame(width: 104, height: 1)
        }
        .foregroundStyle(.white)
    }

    private var brand: some View {
        HStack(spacing: 14) {
            Image("LaunchLogo")
                .resizable()
                .scaledToFill()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.15)))
                .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text("胖虎阅读")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                Text("你的书库，随身连接。")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .padding(.top, 18)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("欢迎回来")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
            Text("登录你的服务，继续管理与阅读。")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(.top, 6)
    }

    private var addressRow: some View {
        Button {
            showAddress = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color(red: 0.96, green: 0.85, blue: 0.55))
                Text(session.instance.isEmpty ? "填写服务器地址（例如 \(Session.instancePlaceholder)）" : session.instance)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.3))
            }
            .padding(.horizontal, 6)
        }
        .buttonStyle(.plain)
    }

    private var fields: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "person")
                    .font(.system(size: 17))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 24)
                TextField("账号", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(nil)
                    .focused($focus, equals: .username)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 16)
            .frame(height: 56)

            Divider().overlay(.white.opacity(0.08)).padding(.leading, 52)

            HStack(spacing: 12) {
                Image(systemName: "lock")
                    .font(.system(size: 17))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 24)
                Group {
                    if showPassword {
                        TextField("密码", text: $password)
                    } else {
                        SecureField("密码", text: $password)
                    }
                }
                .textContentType(nil)
                .focused($focus, equals: .password)
                .foregroundStyle(.white)
                .onSubmit(submit)
                Button {
                    showPassword.toggle()
                } label: {
                    Image(systemName: showPassword ? "eye.slash" : "eye")
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.4))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
        }
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.1), lineWidth: 1)
        )
    }

    private var toggles: some View {
        VStack(spacing: 14) {
            Toggle(isOn: $session.keepSignedIn) {
                Text("保持登录").font(.subheadline).foregroundStyle(.white.opacity(0.85))
            }
            .tint(Color(red: 0.95, green: 0.83, blue: 0.48))
            Toggle(isOn: $session.rememberPassword) {
                Text("记住账号密码").font(.subheadline).foregroundStyle(.white.opacity(0.85))
            }
            .tint(Color(red: 0.95, green: 0.83, blue: 0.48))
        }
        .padding(.horizontal, 4)
    }

    private var loginButton: some View {
        Button(action: submit) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView().tint(Color(red: 0.21, green: 0.15, blue: 0.05))
                } else {
                    Text("登录").font(.headline)
                    Image(systemName: "arrow.right")
                        .font(.subheadline.weight(.semibold))
                }
            }
            .foregroundStyle(Color(red: 0.21, green: 0.15, blue: 0.05))
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.97, green: 0.86, blue: 0.55), Color(red: 0.92, green: 0.75, blue: 0.36)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: Capsule()
            )
            .shadow(color: Color(red: 0.93, green: 0.77, blue: 0.38).opacity(0.35), radius: 18, y: 8)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private var offlineButton: some View {
        Button {
            session.enterLocalMode()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "internaldrive")
                Text("无需后端，直接使用")
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white.opacity(0.85))
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(.white.opacity(0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }

    private var footnote: some View {
        VStack(spacing: 6) {
            if !error.isEmpty {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Color(red: 1, green: 0.45, blue: 0.45))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            Text("账号信息只会发送到当前服务；记住的账号密码仅保存在本机。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.4))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .padding(.top, 4)
    }

    private func submit() {
        guard !busy else { return }
        error = ""
        focus = nil
        busy = true
        Task {
            do {
                try await session.authenticate(instance: instance, username: username, password: password)
                // 保存失败只提示，不阻塞登录成功本身。
                if !session.persistCredentials(password: password) {
                    self.error = "记住密码保存失败"
                }
                await session.refreshUserInfo()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
