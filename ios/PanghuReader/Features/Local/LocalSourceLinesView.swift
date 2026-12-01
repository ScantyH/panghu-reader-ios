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
        let key = OfflineSourceVars.key(for: source.bookSourceUrl)
        for line in lines {
            if let ms = await Self.measure(line.1, key: key) {
                latency[line.1] = ms
                failedLines.remove(line.1)
            } else {
                latency[line.1] = nil
                failedLines.insert(line.1)
            }
        }
        checking = false
    }

    private static func measure(_ raw: String, key: String) async -> Int? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        var candidates: [String] = []
        if text.contains("://") {
            candidates = [text]
        } else if text.contains(":") {
            // 只写了 host:port 时，http 优先（胖虎这类 API 走 http），再试 https。
            candidates = ["http://" + text, "https://" + text]
        } else {
            candidates = ["https://" + text, "http://" + text]
        }
        for candidate in candidates {
            // 有密钥时用 /source/check 做真实可用性探测；根路径 401 只说明管理面板要登录。
            var probe = candidate
            if !key.isEmpty {
                let escaped = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
                probe = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/source/check?k=" + escaped
            }
            guard let url = URL(string: probe) else { continue }
            // 先 HEAD，很多 API 网关不支持 HEAD，再用 GET（只取 1 字节）兜底。
            for method in ["HEAD", "GET"] {
                var request = URLRequest(url: url)
                request.timeoutInterval = 8
                request.httpMethod = method
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                request.setValue("1", forHTTPHeaderField: "Range-Only")
                if method == "GET" { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
                let started = Date()
                if let (_, response) = try? await URLSession.shared.data(for: request),
                   let http = response as? HTTPURLResponse,
                   http.statusCode < 500 {
                    return Int(Date().timeIntervalSince(started) * 1000)
                }
            }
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
