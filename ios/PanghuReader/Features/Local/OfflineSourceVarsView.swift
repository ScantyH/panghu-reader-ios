import SwiftUI

/// 离线书源变量：起点类的 key、Cookie、设备指纹等。
struct OfflineSourceVarsView: View {
    let source: OfflineSource
    @Environment(\.dismiss) private var dismiss
    @State private var vars: [String: String] = [:]
    @State private var showAdd = false
    @State private var draftName = ""
    @State private var draftValue = ""
    @State private var keyValue = ""

    private var keys: [String] { vars.keys.sorted() }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("粘贴书源密钥（例如胖虎源的 key）", text: $keyValue, axis: .vertical)
                        .lineLimit(1...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: keyValue) { value in
                            vars["密钥"] = value
                            vars["key"] = value
                            persist()
                        }
                } header: {
                    Text("书源密钥")
                } footer: {
                    Text("输入即自动保存；点右上角「保存」立即生效并重置该书源运行时。胖虎这类 WebView 源必须填写有效密钥。")
                }

                Section {
                    if keys.isEmpty {
                        Text("还没有设置变量").foregroundStyle(.secondary)
                    } else {
                        ForEach(keys, id: \.self) { key in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(key).font(.subheadline.weight(.medium))
                                TextField("值", text: Binding(
                                    get: { vars[key] ?? "" },
                                    set: { newValue in
                                        vars[key] = newValue
                                        persist()
                                    }
                                ), axis: .vertical)
                                .font(.caption.monospaced())
                                .lineLimit(1...4)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    vars.removeValue(forKey: key)
                                    persist()
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                } footer: {
                    Text("常见：key（书源密钥）、cookie、did。WebView 源与规则源的 @get 共用这些变量；改完会重置该书源运行时。")
                }
            }
            .navigationTitle(source.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        persist()
                        OfflineSourceStore.shared.reload()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        draftName = ""
                        draftValue = ""
                        showAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showAdd) {
                NavigationStack {
                    Form {
                        Section("变量名") {
                            TextField("key", text: $draftName)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Section("值") {
                            TextField("粘贴密钥 / Cookie", text: $draftValue, axis: .vertical)
                                .lineLimit(3...8)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                    .navigationTitle("添加变量")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showAdd = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                let name = draftName.trimmingCharacters(in: .whitespaces)
                                guard !name.isEmpty else { return }
                                vars[name] = draftValue
                                persist()
                                showAdd = false
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .onAppear {
                vars = OfflineSourceVars.load(source.bookSourceUrl)
                keyValue = OfflineSourceVars.key(for: source.bookSourceUrl)
            }
        }
    }

    private func persist() {
        OfflineSourceVars.save(source.bookSourceUrl, vars)
        OfflineSourceStore.shared.resetRuntime(source.id)
    }
}
