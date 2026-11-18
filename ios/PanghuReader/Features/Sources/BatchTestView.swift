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
                        Task { await run() }
                    } label: {
                        Label(running ? "检测中…" : "开始检测", systemImage: "play.fill")
                    }
                    .disabled(running || keyword.trimmingCharacters(in: .whitespaces).isEmpty || sources.isEmpty)
                } footer: {
                    Text("逐个书源跑一次关键词搜索。全部跑完可能要好几分钟，中途可以关闭页面，已完成的标记会保留在服务端。")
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

    private func run() async {
        guard let client = session.client else { return }
        running = true
        finished = 0
        results = [:]
        for source in sources {
            if Task.isCancelled { break }
            do {
                let result = try await client.testSource(
                    url: source.bookSourceUrl,
                    keyword: keyword.trimmingCharacters(in: .whitespaces),
                    markInvalid: markInvalid
                )
                let items = result["results"] as? [[String: Any]] ?? []
                let first = items.first ?? [:]
                let valid = (first["valid"] as? Bool) ?? false
                if valid {
                    results[source.bookSourceUrl] = "可用"
                } else if let error = first["searchError"] as? String, !error.isEmpty {
                    results[source.bookSourceUrl] = "失效：\(error.prefix(30))"
                } else {
                    results[source.bookSourceUrl] = "失效"
                }
            } catch {
                results[source.bookSourceUrl] = "错误：\(error.localizedDescription.prefix(30))"
            }
            finished += 1
        }
        running = false
    }
}
