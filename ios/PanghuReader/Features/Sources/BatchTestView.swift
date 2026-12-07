import SwiftUI

struct BatchTestView: View {
    @EnvironmentObject private var session: Session
    let sources: [BookSourceRow]

    @Environment(\.dismiss) private var dismiss
    @State private var keyword = "大奉"
    @State private var markInvalid = true
    @State private var running = false
    @State private var finished = 0
    @State private var results: [String: String] = [:]
    /// PF-28：批量检测任务句柄，取消按钮用；取消后保留已完成结果。
    @State private var runTask: Task<Void, Never>?
    @State private var cancelled = false

    private var validCount: Int {
        results.values.filter { $0 == "可用" }.count
    }

    private var testedCount: Int {
        results.count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("检测关键词", text: $keyword)
                        .autocorrectionDisabled()
                    Toggle("把不可用的书源标记为失效", isOn: $markInvalid)
                    Button {
                        runTask = Task { await run() }
                    } label: {
                        Label(running ? "检测中…" : "开始检测", systemImage: "play.fill")
                    }
                    .disabled(running || keyword.trimmingCharacters(in: .whitespaces).isEmpty || sources.isEmpty)
                    if running {
                        Button("取消检测", role: .destructive) {
                            runTask?.cancel()
                        }
                    }
                } footer: {
                    Text("每次最多 5 个书源并行检测，逐个出结果。全部跑完可能要几分钟，中途可以取消或关闭页面，已完成的标记会保留在服务端。")
                }

                Section("进度") {
                    ProgressView(value: Double(finished), total: Double(max(1, sources.count)))
                    HStack {
                        Text("\(finished)/\(sources.count)")
                        Spacer()
                        Text("可用 \(validCount) · 已检测 \(testedCount)")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    if cancelled {
                        Text("已取消，保留已完成的结果")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("结果") {
                    ForEach(sources) { source in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.bookSourceName).font(.subheadline).lineLimit(1)
                                Text(source.displayGroup)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(results[source.bookSourceUrl] ?? "未检测")
                                .font(.caption2)
                                .foregroundStyle(results[source.bookSourceUrl] == "可用" ? .green : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle("批量检测")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    /// PF-28：5 路并行检测（分片 withTaskGroup），逐个回包时增量更新
    /// finished/results；单源失败只记该源结果，不阻塞其他源。
    /// 取消：runTask.cancel() 会取消组内在途的 testSource 请求
    /// （Task 取消会传导到 URLSessionTask），已完成结果保留。
    private func run() async {
        guard let client = session.client else { return }
        running = true
        cancelled = false
        finished = 0
        results = [:]
        defer { running = false }
        let keyword = keyword.trimmingCharacters(in: .whitespaces)
        let markInvalid = markInvalid
        var index = 0
        while index < sources.count {
            if Task.isCancelled { cancelled = true; break }
            let chunk = Array(sources[index..<min(index + 5, sources.count)])
            index += chunk.count
            await withTaskGroup(of: (String, String?).self) { group in
                for source in chunk {
                    group.addTask {
                        do {
                            let result = try await client.testSource(
                                url: source.bookSourceUrl,
                                keyword: keyword,
                                markInvalid: markInvalid
                            )
                            let items = result["results"] as? [[String: Any]] ?? []
                            let first = items.first ?? [:]
                            let valid = (first["valid"] as? Bool) ?? false
                            if valid {
                                return (source.bookSourceUrl, "可用")
                            } else if let error = first["searchError"] as? String, !error.isEmpty {
                                return (source.bookSourceUrl, "失效：\(error.prefix(30))")
                            } else {
                                return (source.bookSourceUrl, "失效")
                            }
                        } catch {
                            if Task.isCancelled { return (source.bookSourceUrl, nil) }
                            return (source.bookSourceUrl, "错误：\(error.localizedDescription.prefix(30))")
                        }
                    }
                }
                for await (url, label) in group {
                    guard let label else { continue }
                    results[url] = label
                    finished += 1
                }
            }
        }
        if Task.isCancelled { cancelled = true }
    }
}
