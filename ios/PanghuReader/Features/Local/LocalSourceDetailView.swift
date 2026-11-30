import SwiftUI
import UIKit

struct LocalSourceDetailView: View {
    let source: OfflineSource
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sourceStore = OfflineSourceStore.shared
    @ObservedObject private var store = LocalSourcesStore.shared

    @State private var name = ""
    @State private var key = ""
    @State private var comment = ""
    @State private var message: String?
    @State private var showDelete = false
    @State private var showJSON = false
    @State private var showTest = false

    var body: some View {
        Form {
            Section("基本信息") {
                TextField("书源名称", text: $name)
                LabeledContent("分组", value: source.group.isEmpty ? "未分组" : source.group)
                LabeledContent("类型", value: source.isWebViewSource ? "WebView 源" : (source.isRuleSource ? "规则源" : "不可执行"))
                Toggle("启用", isOn: Binding(
                    get: { sourceStore.isEnabled(source) },
                    set: { sourceStore.setEnabled(source, enabled: $0) }
                ))
            }

            Section("书源地址") {
                Text(source.bookSourceUrl)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Button {
                    UIPasteboard.general.string = source.bookSourceUrl
                    message = "地址已复制"
                } label: {
                    Label("复制地址", systemImage: "doc.on.doc")
                }
            }

            if !comment.isEmpty {
                Section("备注") {
                    Text(comment).font(.footnote)
                }
            }

            Section {
                SecureField("书源密钥（胖虎源需要）", text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存密钥") { saveKey() }
                if source.requiresKey {
                    Text("该书源检测为需要密钥；不填密钥时发现页搜索会自动跳过。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("书源密钥")
            }

            Section("工具") {
                if source.rawJSON.contains("exploreUrl") {
                    NavigationLink {
                        LocalSourceExploreView(source: source)
                    } label: {
                        Label("分类探索", systemImage: "square.grid.2x2")
                    }
                }
                Button {
                    showJSON = true
                } label: {
                    Label("编辑书源 JSON", systemImage: "curlybraces")
                }
                Button {
                    showTest = true
                } label: {
                    Label("测试搜索", systemImage: "magnifyingglass")
                }
                NavigationLink {
                    LocalSourceLinesView(source: source)
                } label: {
                    Label("书源线路", systemImage: "point.3.connected.trianglepath.dotted")
                }
                NavigationLink {
                    LocalSourceDebugView(source: source)
                } label: {
                    Label("分阶段调试", systemImage: "ladybug")
                }
            }

            Section {
                Button(role: .destructive) {
                    showDelete = true
                } label: {
                    Label("删除书源", systemImage: "trash")
                }
            }
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    saveName()
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear {
            name = source.name
            key = OfflineSourceVars.key(for: source.bookSourceUrl)
            comment = Self.comment(from: source.rawJSON)
        }
        .sheet(isPresented: $showJSON) {
            LocalSourceEditorView(source: source)
        }
        .sheet(isPresented: $showTest) {
            LocalSourceTestView(source: source)
        }
        .confirmationDialog("删除书源？", isPresented: $showDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                do {
                    try store.deleteSource(url: source.bookSourceUrl)
                    sourceStore.reload()
                    dismiss()
                } catch {
                    message = error.localizedDescription
                }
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

    private func saveName() {
        do {
            try store.renameSource(url: source.bookSourceUrl, to: name)
            sourceStore.reload()
            message = "名称已保存"
        } catch {
            message = error.localizedDescription
        }
    }

    private func saveKey() {
        var vars = OfflineSourceVars.load(source.bookSourceUrl)
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        vars["密钥"] = value
        vars["key"] = value
        OfflineSourceVars.save(source.bookSourceUrl, vars)
        sourceStore.resetRuntime(source.id)
        message = value.isEmpty ? "已清除密钥" : "密钥已保存"
    }

    private static func comment(from raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return dict["bookSourceComment"] as? String ?? ""
    }
}
