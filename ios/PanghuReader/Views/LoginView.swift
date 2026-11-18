import SwiftUI

struct LoginView: View {
    @EnvironmentObject private var session: Session
    @State private var instance = Session.defaultInstance
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error = ""
    @FocusState private var focus: Field?

    private enum Field { case instance, username, password }

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                header
                fields
                if !error.isEmpty {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(action: submit) {
                    Group {
                        if busy { ProgressView().tint(.white) }
                        else { Text("连接并登录").fontWeight(.semibold) }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                }
                .buttonStyle(.borderedProminent)
                .tint(.primary)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .disabled(busy)

                Text("账号密码与网页端相同。登录后书架、阅读进度与网页实时同步。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)

                Text("胖虎阅读 iOS \(version)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 8)
            }
            .padding(24)
        }
        .background(Color(.systemGroupedBackground))
        .onAppear {
            instance = session.instance
            username = session.username
        }
        .onTapGesture { focus = nil }
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image("LaunchLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 18, y: 8)
                .padding(.top, 24)
            Text("胖虎阅读")
                .font(.largeTitle.weight(.bold))
            Text("连接你的阅读服务")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var fields: some View {
        VStack(spacing: 0) {
            row {
                TextField("实例地址", text: $instance)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focus, equals: .instance)
            }
            Divider().padding(.leading, 16)
            row {
                TextField("账号", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                    .focused($focus, equals: .username)
            }
            Divider().padding(.leading, 16)
            row {
                SecureField("密码", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .onSubmit(submit)
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .font(.body)
            .padding(.horizontal, 16)
            .frame(height: 50)
    }

    private func submit() {
        guard !busy else { return }
        error = ""
        focus = nil
        busy = true
        Task {
            do {
                try await session.authenticate(instance: instance, username: username, password: password)
                await session.refreshUserInfo()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
