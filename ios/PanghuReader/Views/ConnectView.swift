import SwiftUI
import UIKit

struct ConnectView: View {
    @EnvironmentObject private var state: AppState

    @State private var instance = AppState.defaultInstance
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error = ""
    @State private var hint = ""

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    /// 当前填的地址是否走 http 明文：登录凭据会明文传输，仅可信局域网可接受。
    private var isHTTPAddress: Bool {
        guard let url = APIClient.normalizeBase(instance) else { return false }
        return url.scheme?.lowercased() == "http"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header

                VStack(alignment: .leading, spacing: 8) {
                    Text("实例地址")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.secondary)
                    TextField("https://phyd.179613.xyz:16666", text: $instance)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                    if isHTTPAddress {
                        Text("当前地址使用 http 明文连接，账号密码会以明文传输。仅建议在可信局域网内使用；如有条件，请改用 https 地址。")
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("账号")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.secondary)
                    TextField("后端用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .textFieldStyle(.roundedBorder)
                    SecureField("密码", text: $password)
                        .textFieldStyle(.roundedBorder)
                }

                if !error.isEmpty {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !hint.isEmpty {
                    Text(hint)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Button(action: submit) {
                    HStack {
                        Spacer()
                        if busy {
                            ProgressView().tint(.white)
                        } else {
                            Text("连接并登录").fontWeight(.semibold)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 14)
                }
                .background(Color(red: 0.87, green: 0.56, blue: 0.15))
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .disabled(busy)

                VStack(alignment: .leading, spacing: 6) {
                    Text("说明")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.secondary)
                    Text("账号密码就是你在胖虎阅读网页端使用的同一套。登录成功后，App 会加载该实例的手机版页面，阅读进度与网页实时同步。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 4)

                HStack {
                    Spacer()
                    Text("胖虎阅读 iOS \(version)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.top, 12)
            }
            .padding(22)
        }
        .background(Color(red: 0.98, green: 0.96, blue: 0.93).ignoresSafeArea())
        .onAppear {
            instance = state.instanceURL
            username = state.username
        }
        .onTapGesture { hideKeyboard() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image("LaunchLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("胖虎阅读")
                        .font(.system(size: 24, weight: .bold))
                    Text("连接你的阅读服务")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.top, 18)
        }
    }

    private func submit() {
        guard !busy else { return }
        error = ""
        hint = ""
        guard let base = APIClient.normalizeBase(instance) else {
            error = "实例地址不合法，例如 https://phyd.179613.xyz:16666"
            return
        }
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)

        busy = true
        Task {
            do {
                let enabled = try await BackendClient.authEnabled(base: base)
                if !enabled {
                    await MainActor.run {
                        busy = false
                        hint = "该实例未启用账号体系，已直接进入单用户模式。"
                        state.signIn(instance: base.absoluteString, username: name.isEmpty ? "本地用户" : name, token: "")
                    }
                    return
                }
                guard !name.isEmpty, !password.isEmpty else {
                    await MainActor.run {
                        busy = false
                        error = "请填写账号和密码"
                    }
                    return
                }
                let probe = APIClient(baseURL: base, token: "")
                let payload = try await probe.login(username: name, password: password)
                await MainActor.run {
                    busy = false
                    state.signIn(instance: base.absoluteString, username: payload.username, token: payload.token)
                }
            } catch {
                await MainActor.run {
                    busy = false
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
