import SwiftUI

struct LocalSourceLinesView: View {
    let source: OfflineSource
    @ObservedObject private var store = OfflineSourceStore.shared
    @State private var message: String?
    @State private var latency: [String: Int] = [:]
    @State private var failedLines: Set<String> = []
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
            let url = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !result.contains(where: { $0.1 == url }) { result.append((name, url)) }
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
                                Text("不可用")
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
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private var cacheLine: String {
        UserDefaults.standard.dictionary(forKey: "offline.cache.\(source.bookSourceUrl)")?["qdBaseOverride"] as? String ?? ""
    }

    private var currentLine: String { cacheLine }

    private func measureAll() async {
        guard !checking else { return }
        checking = true
        for line in lines {
            if let ms = await Self.measure(line.1) {
                latency[line.1] = ms
                failedLines.remove(line.1)
            } else {
                latency[line.1] = nil
                failedLines.insert(line.1)
            }
        }
        checking = false
    }

    private static func measure(_ raw: String) async -> Int? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.httpMethod = "HEAD"
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let started = Date()
        if let (_, response) = try? await URLSession.shared.data(for: request),
           let http = response as? HTTPURLResponse,
           http.statusCode < 500 {
            return Int(Date().timeIntervalSince(started) * 1000)
        }
        return nil
    }

    private func selectLine(_ url: String) {
        var dict = UserDefaults.standard.dictionary(forKey: "offline.cache.\(source.bookSourceUrl)") ?? [:]
        dict["qdBaseOverride"] = url
        UserDefaults.standard.set(dict, forKey: "offline.cache.\(source.bookSourceUrl)")
        store.resetRuntime(source.id)
        message = "已切换到 \(url)"
    }
}
