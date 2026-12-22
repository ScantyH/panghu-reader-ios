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
    @State private var checking = false
    @State private var checkResult: String?
    @State private var showVars = false
    /// 书源自带的扩展内容（发现地址 / 登录地址 / 随源规则 / 扩展字段），只展示。
    @State private var extensionItems: [SourcePack.ExtensionItem] = []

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

            Section {
                ForEach(source.capabilities) { capability in
                    SourceCapabilityRow(capability: capability)
                }
            } header: {
                Text("支持能力")
            } footer: {
                Text("按书源静态特征判定：不支持的能力明说原因，拿不准的标未验证，不冒充支持。")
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

            Section("备注") {
                TextField("备注（可留空）", text: $comment, axis: .vertical)
                    .lineLimit(2...6)
                Button("保存备注") { saveComment() }
            }

            if !extensionItems.isEmpty {
                Section {
                    ForEach(extensionItems) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.caption2).foregroundStyle(.secondary)
                            Text(item.value).font(.caption).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("扩展")
                } footer: {
                    Text("书源自带内容，随源导入导出；只展示，不改书源解析规则。")
                }
            }

            Section {
                SecureField("书源密钥（胖虎源需要）", text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存密钥") { saveKey() }
                if source.requiresKey {
                    Button {
                        Task { await checkAvailability(keyCheck: true) }
                    } label: {
                        HStack {
                            Label(checking ? "检测中…" : "检测密钥 / 连通性", systemImage: "key.viewfinder")
                            Spacer()
                            if checking { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(checking)
                    Text("检测会用当前密钥真实搜索一次，并测试书源地址连通性；不填密钥时发现页搜索会自动跳过。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let checkResult {
                    Text(checkResult)
                        .font(.caption)
                        .foregroundStyle(checkResult.hasPrefix("可用") || checkResult.hasPrefix("连通") ? Color.secondary : Color.red)
                }
            } header: {
                Text("书源密钥")
            }

            Section("工具") {
                if !NativeRuleExplore.kinds(source: source).isEmpty {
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
                Button {
                    Task { await checkAvailability(keyCheck: false) }
                } label: {
                    HStack {
                        Label(checking ? "检测中…" : "检测可用性", systemImage: "checkmark.seal")
                        Spacer()
                        if checking { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(checking)
                Button {
                    showVars = true
                } label: {
                    Label("书源变量", systemImage: "curlybraces.square")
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
                if sourceStore.isInvalid(source) {
                    Button {
                        sourceStore.setInvalid(source, false)
                        message = "已清除失效标记"
                    } label: {
                        Label("清除失效标记", systemImage: "checkmark.circle")
                    }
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
            extensionItems = Self.extensionItems(from: source.rawJSON, sourceURL: source.bookSourceUrl)
        }
        .sheet(isPresented: $showJSON) {
            LocalSourceEditorView(source: source)
        }
        .sheet(isPresented: $showTest) {
            LocalSourceTestView(source: source)
        }
        .sheet(isPresented: $showVars) {
            OfflineSourceVarsView(source: source)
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

    private func checkAvailability(keyCheck: Bool) async {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.requiresKey, value.isEmpty {
            message = "请先填写书源密钥再检测"
            return
        }
        if !value.isEmpty {
            var vars = OfflineSourceVars.load(source.bookSourceUrl)
            vars["密钥"] = value
            vars["key"] = value
            OfflineSourceVars.save(source.bookSourceUrl, vars)
            sourceStore.resetRuntime(source.id)
        }
        checking = true
        checkResult = nil
        let pingMs = await Self.ping(source.bookSourceUrl)
        let started = Date()
        let result = await sourceStore.testSource(source, keyword: "斗罗大陆", markInvalid: true)
        let searchMs = Int(Date().timeIntervalSince(started) * 1000)
        checking = false
        let pingText = pingMs.map { "连通 \($0) ms" } ?? "地址不通（或不允许直接访问）"
        if let error = result.error {
            checkResult = "\(keyCheck ? "密钥检测" : "可用性检测")失败：\(pingText)；搜索失败：\(error)（已标记为失效）"
        } else {
            checkResult = "可用（\(pingText)，搜索 \(result.count) 个结果，\(searchMs) ms）"
        }
        message = checkResult
    }

    private static func ping(_ raw: String) async -> Int? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let started = Date()
        if let (_, response) = try? await URLSession.shared.data(for: request),
           let http = response as? HTTPURLResponse,
           (200..<500).contains(http.statusCode) {
            return Int(Date().timeIntervalSince(started) * 1000)
        }
        return nil
    }

    private func saveComment() {
        guard let data = source.rawJSON.data(using: .utf8),
              var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            message = "书源 JSON 解析失败"
            return
        }
        dict["bookSourceComment"] = comment
        guard let newData = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
              let json = String(data: newData, encoding: .utf8) else {
            message = "备注保存失败"
            return
        }
        do {
            try store.updateSourceJSON(url: source.bookSourceUrl, json: json)
            sourceStore.reload()
            message = "备注已保存"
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

    /// 扩展板块：书源原始 JSON 里的扩展内容 + 随源附带的规则（只留本地规则列表里还存在的名）。
    private static func extensionItems(from raw: String, sourceURL: String) -> [SourcePack.ExtensionItem] {
        guard let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let currentNames = Set(LocalReplaceRulesStore.shared.rules.map(\.name))
        let attached = SourcePack.attachedRuleNames(forSourceURL: sourceURL)
            .filter { currentNames.contains($0) }
        return SourcePack.extensionItems(from: dict, attachedRuleNames: attached)
    }
}
