import SwiftUI

struct LocalSourceDebugView: View {
    let source: OfflineSource
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    @State private var keyword = "斗罗大陆"
    @State private var running = false
    @State private var result = "尚未检测"

    var body: some View {
        List {
            Section("书源") {
                LabeledContent("名称", value: source.name)
                LabeledContent("类型", value: source.isWebViewSource ? "WebView" : (source.isRuleSource ? "规则" : "不可执行"))
                LabeledContent("需要密钥", value: source.requiresKey ? "是" : "否")
                LabeledContent("密钥状态", value: OfflineSourceVars.key(for: source.bookSourceUrl).isEmpty ? "未填写" : "已填写")
                Text(source.bookSourceUrl).font(.caption.monospaced()).textSelection(.enabled)
            }

            Section("检测") {
                TextField("关键词", text: $keyword)
                Button(running ? "检测中…" : "开始检测") {
                    run()
                }
                .disabled(running || keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                Text(result).font(.caption)
            }

            Section("原始 JSON") {
                ScrollView {
                    Text(source.rawJSON)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 320)
            }
        }
        .navigationTitle("调试 · \(source.name)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func run() {
        running = true
        result = "检测中…"
        Task {
            let outcome = await sourceStore.testSource(source, keyword: keyword)
            if let error = outcome.error {
                result = "失败：\(error)"
            } else {
                result = "成功：返回 \(outcome.count) 个结果"
            }
            running = false
        }
    }
}
