import SwiftUI

struct LocalSourceLinesView: View {
    let source: OfflineSource
    @ObservedObject private var store = OfflineSourceStore.shared
    @State private var message: String?
    @State private var latency: [String: Int] = [:]
    @State private var failedLines: Set<String> = []
    @State private var lineErrors: [String: String] = [:]
    @State private var checking = false

    private var lines: [(String, String)] {
        guard let data = source.rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let html = dict["html"] as? String else { return [] }
        var result: [(String, String)] = []
        let regex = try? NSRegularExpression(pattern: "\\{\\s*name:\\s*[\"']([^\"']+)[\"']\\s*,\\s*url:\\s*[\"']([^\"']+)[\"']\\s*\\}")
        let ns = html as NSString
        for match in regex?.matches(in: html, range: NSRange(location: 0, length: ns.length)) ?? [] {
            let name = ns.substring(with: match.range(at: 1))
            let url = ns.substring(with: match.range(at: 2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 空地址是书源里预留的“第三线路”，不算可用线路，直接不展示。
            guard !url.isEmpty, !result.contains(where: { $0.1 == url }) else { continue }
            result.append((name, url))
        }
        if result.isEmpty,
           let match = try? NSRegularExpression(pattern: "var\\s+API\\s*=\\s*[\"']([^\"']+)[\"']")
            .firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) {
            result.append(("主线路", ns.substring(with: match.range(at: 1))))
        }
        return result
    }

    var body: some View {
        List {
            Section {
                if lines.isEmpty {
                    Text("这个书源没有发现可切换的线路").foregroundStyle(.secondary)
                }
                ForEach(lines, id: \.1) { line in
                    Button {
                        selectLine(line.1)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(line.0).font(.subheadline)
                                Text(line.1).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if checking {
                                ProgressView().controlSize(.small)
                            } else if let ms = latency[line.1] {
                                Text("\(ms) ms")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else if failedLines.contains(line.1) {
                                Text(lineErrors[line.1] ?? "不可用")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                            if currentLine == line.1 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                }
            } header: {
                Text("线路")
            } footer: {
                Text("线路延迟为当前网络实测；切换后下次搜索/阅读使用该线路。")
            }
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("书源线路")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await measureAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(checking)
            }
        }
        .task { await measureAll() }
    }

    private var cacheLine: String {
        UserDefaults.standard.dictionary(forKey: "offline.cache.\(source.bookSourceUrl)")?["qdBaseOverride"] as? String ?? ""
    }

    private var currentLine: String { cacheLine }

    private func measureAll() async {
        guard !checking else { return }
        checking = true
        let key = OfflineSourceVars.key(for: source.bookSourceUrl)
        // 1.9.133 15：复用 LocalSourceLineProbe.measure（删重复实现），并发测。
        let results: [(url: String, ms: Int?, reason: String?)] = await withTaskGroup(
            of: (url: String, ms: Int?, reason: String?).self
        ) { group in
            for line in lines {
                group.addTask {
                    let result = await LocalSourceLineProbe.measure(line.1, key: key)
                    return (url: line.1, ms: result.ms, reason: result.reason)
                }
            }
            var collected: [(url: String, ms: Int?, reason: String?)] = []
            for await entry in group { collected.append(entry) }
            return collected
        }
        for result in results {
            latency[result.url] = result.ms
            if let ms = result.ms {
                latency[result.url] = ms
                failedLines.remove(result.url)
                lineErrors.removeValue(forKey: result.url)
            } else {
                failedLines.insert(result.url)
                lineErrors[result.url] = result.reason ?? "不可用"
            }
        }
        checking = false
    }

    private func selectLine(_ url: String) {
        var dict = UserDefaults.standard.dictionary(forKey: "offline.cache.\(source.bookSourceUrl)") ?? [:]
        dict["qdBaseOverride"] = url
        UserDefaults.standard.set(dict, forKey: "offline.cache.\(source.bookSourceUrl)")
        store.resetRuntime(source.id)
        message = "已切换到 \(url)"
    }
}
