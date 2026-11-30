import SwiftUI

struct LocalSourceLinesView: View {
    let source: OfflineSource
    @ObservedObject private var store = OfflineSourceStore.shared
    @State private var message: String?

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
                            if currentLine == line.1 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                }
            } header: {
                Text("线路")
            } footer: {
                Text("切换后下次搜索/阅读使用该线路；具体是否可用取决于源服务器。")
            }
        }
        .navigationTitle("书源线路")
        .navigationBarTitleDisplayMode(.inline)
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

    private func selectLine(_ url: String) {
        var dict = UserDefaults.standard.dictionary(forKey: "offline.cache.\(source.bookSourceUrl)") ?? [:]
        dict["qdBaseOverride"] = url
        UserDefaults.standard.set(dict, forKey: "offline.cache.\(source.bookSourceUrl)")
        store.resetRuntime(source.id)
        message = "已切换到 \(url)"
    }
}
