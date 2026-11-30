import SwiftUI

struct LocalBatchTestView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sourceStore = OfflineSourceStore.shared

    @State private var keyword = "斗罗大陆"
    @State private var running = false
    @State private var results: [String: String] = [:]
    @State private var failed: Set<String> = []

    private var sources: [OfflineSource] { sourceStore.executableSources }

    var body: some View {
        NavigationStack {
            List {
                Section("检测关键词") {
                    HStack {
                        TextField("书名/作者", text: $keyword)
                        Button(running ? "停止" : "开始检测") {
                            if running { running = false }
                            else { run() }
                        }
                        .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Section {
                    ForEach(sources) { source in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.name).font(.subheadline).lineLimit(1)
                                Text(results[source.bookSourceUrl] ?? "等待检测")
                                    .font(.caption2)
                                    .foregroundStyle(failed.contains(source.bookSourceUrl) ? .red : .secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { sourceStore.isEnabled(source) },
                                set: { sourceStore.setEnabled(source, enabled: $0) }
                            ))
                            .labelsHidden()
                        }
                    }
                } header: {
                    Text("已启用 \(sources.count) 个")
                } footer: {
                    Text("检测只验证搜索能否返回结果，不会自动删除书源。")
                }
                if !failed.isEmpty {
                    Section {
                        Button(role: .destructive) {
                            for source in sources where failed.contains(source.bookSourceUrl) {
                                sourceStore.setEnabled(source, enabled: false)
                            }
                        } label: {
                            Label("停用全部失败书源", systemImage: "pause.circle")
                        }
                    }
                }
            }
            .navigationTitle("批量检测书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func run() {
        guard !running else { return }
        running = true
        results = [:]
        failed = []
        let targets = sources
        Task { @MainActor in
            for source in targets {
                guard running else { break }
                let outcome = await sourceStore.testSource(source, keyword: keyword)
                results[source.bookSourceUrl] = outcome.error ?? "\(outcome.count) 个结果"
                if outcome.error != nil || outcome.count == 0 {
                    failed.insert(source.bookSourceUrl)
                }
            }
            running = false
        }
    }
}
