import SwiftUI

struct NewSourceView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    let onSaved: () async -> Void

    @State private var name = ""
    @State private var url = ""
    @State private var group = ""
    @State private var searchUrl = ""
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("书源名称", text: $name)
                    TextField("书源地址（唯一标识）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("分组（可空）", text: $group)
                    TextField("搜索地址（可空，创建后可编辑规则）", text: $searchUrl)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    Text("这里创建的是基础书源对象；复杂搜索/详情/目录/正文规则请创建后在「编辑 JSON」里补全。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("新建书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") { save() }
                        .disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || url.trimmingCharacters(in: .whitespaces).isEmpty)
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
    }

    private func save() {
        guard let client = session.client else { return }
        saving = true
        Task {
            do {
                var object: [String: Any] = [
                    "bookSourceName": name.trimmingCharacters(in: .whitespacesAndNewlines),
                    "bookSourceUrl": url.trimmingCharacters(in: .whitespacesAndNewlines),
                    "enabled": true,
                ]
                if !group.isEmpty { object["bookSourceGroup"] = group }
                if !searchUrl.isEmpty { object["searchUrl"] = searchUrl }
                try await client.saveBookSourceRaw(json: object)
                await onSaved()
                dismiss()
            } catch {
                message = error.localizedDescription
            }
            saving = false
        }
    }
}
