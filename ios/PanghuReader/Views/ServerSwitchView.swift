import SwiftUI

/// 切换后端 / 切换本地模式：服务器重启后旧会话失效，这里也负责重新登录入口。
struct ServerSwitchView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss

    @State private var instance = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("当前模式", value: session.localMode ? "本地模式" : "服务器")
                    LabeledContent("当前地址", value: session.localMode ? "—" : session.instance)
                }

                Section {
                    TextField("https://phyd.179613.xyz:16666", text: $instance)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("切换到其它后端")
                } footer: {
                    Text("保存后会退出当前登录，回到登录页并用新地址连接。后端重启后也需要重新登录。")
                }

                Section {
                    Button {
                        Task { await reconnect() }
                    } label: {
                        if busy {
                            ProgressView()
                        } else {
                            Text("保存并重新登录")
                        }
                    }
                    .disabled(busy)

                    Button {
                        session.instance = normalized(instance)
                        session.exitLocalMode()
                        dismiss()
                    } label: {
                        Label("用新地址连接", systemImage: "server.rack")
                    }
                    .disabled(normalized(instance).isEmpty)
                }

                Section {
                    Button {
                        session.enterLocalMode()
                        dismiss()
                    } label: {
                        Label("无需后端，使用本地模式", systemImage: "internaldrive")
                    }
                }

                if let error {
                    Section {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("切换后端")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                instance = session.instance
            }
        }
    }

    private func normalized(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return "" }
        if !value.contains("://") { value = "https://" + value }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    private func reconnect() async {
        let address = normalized(instance)
        guard !address.isEmpty else {
            error = "请填写后端地址"
            return
        }
        busy = true
        error = nil
        await session.signOutRemotely()
        session.instance = address
        session.localMode = false
        busy = false
        dismiss()
    }
}
