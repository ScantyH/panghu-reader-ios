import SwiftUI

struct LocalNewSourceView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = LocalSourcesStore.shared
    @State private var name = ""
    @State private var url = ""
    @State private var group = ""
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("书源名称", text: $name)
                    TextField("书源地址", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("分组（可空）", text: $group)
                }
                Section {
                    Text("创建后可在本地书源长按「编辑 JSON」补全搜索、目录和正文规则。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("新建本地书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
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
        var object: [String: Any] = [
            "bookSourceName": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "bookSourceUrl": url.trimmingCharacters(in: .whitespacesAndNewlines),
            "enabled": true,
        ]
        if !group.isEmpty { object["bookSourceGroup"] = group }
        do {
            _ = try store.importObjects([object], name: "新建书源.json")
            OfflineSourceStore.shared.reload()
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}
