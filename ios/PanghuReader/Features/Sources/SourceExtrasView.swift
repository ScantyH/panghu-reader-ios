import SwiftUI

/// 书源变量：起点这类源会用到 key / cookie / did 等变量，存在本机
/// 运行时变量里（密钥类同时写回后端书源库并同步回本地 Keychain）。
struct SourceVariablesView: View {
    @EnvironmentObject private var session: Session
    let source: BookSourceRow

    @State private var values: [String: String] = [:]
    @State private var loading = true
    @State private var error: String?
    @State private var showAdd = false
    @State private var draftName = ""
    @State private var draftValue = ""

    private var sortedKeys: [String] { values.keys.sorted() }

    var body: some View {
        List {
            Section {
                if loading {
                    ProgressView()
                } else if sortedKeys.isEmpty {
                    Text("这个书源还没有设置变量").foregroundStyle(.secondary)
                } else {
                    ForEach(sortedKeys, id: \.self) { key in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(key).font(.subheadline.weight(.medium))
                            Text(values[key] ?? "")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                Task { await save(name: key, value: "") }
                            } label: {
                                Label("清除", systemImage: "trash")
                            }
                        }
                    }
                }
            } footer: {
                Text("常见变量：key（书源密钥）、cookie、did。保存后书源运行时会带上。")
            }
            if let error {
                Section { Text(error).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("书源变量")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    draftName = ""
                    draftValue = ""
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showAdd) {
            NavigationStack {
                Form {
                    Section("变量名") {
                        TextField("key", text: $draftName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Section("值") {
                        TextField("粘贴密钥或 Cookie", text: $draftValue, axis: .vertical)
                            .lineLimit(3...8)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                .navigationTitle("添加变量")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showAdd = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            let name = draftName.trimmingCharacters(in: .whitespaces)
                            let value = draftValue.trimmingCharacters(in: .whitespaces)
                            guard !name.isEmpty else { return }
                            Task {
                                await save(name: name, value: value)
                                showAdd = false
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        if let client = session.client {
            await BackendSourceSync.shared.ensureSource(
                client: client, url: source.bookSourceUrl)
        }
        values = OfflineSourceVars.load(source.bookSourceUrl)
        loading = false
    }

    private func save(name: String, value: String) async {
        // 运行时变量以本地为准；密钥类变量同时写回后端书源库，
        // 再同步回本地 Keychain，两边一致。
        OfflineSourceVars.setValue(
            value.isEmpty ? nil : value, forKey: name,
            sourceURL: source.bookSourceUrl)
        if ["key", "密钥", "pyqdKey", "qdAuthKey"].contains(name),
           let client = session.client, !value.isEmpty {
            do {
                _ = try await client.setSourceKey(
                    url: source.bookSourceUrl, key: value)
            } catch {
                self.error = error.localizedDescription
            }
        }
        OfflineSourceStore.shared.resetRuntime(source.bookSourceUrl)
        if value.isEmpty {
            values.removeValue(forKey: name)
        } else {
            values[name] = value
        }
    }
}

/// 书源线路：测速 + 一键切换当前线路。
struct SourceLinesView: View {
    @EnvironmentObject private var session: Session
    let source: BookSourceRow

    @State private var lines: [SourceLine] = []
    @State private var current = ""
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        List {
            if loading {
                ProgressView()
            } else if lines.isEmpty {
                Text("这个书源没有配置多线路").foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(lines, id: \.self) { (line: SourceLine) in
                        Button {
                            Task { await select(line) }
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(line.name.isEmpty ? line.url : line.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(line.url)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 3) {
                                    Text(line.ok ? "\(line.latency) ms" : "不可用")
                                        .font(.caption2)
                                        .foregroundStyle(line.ok ? Color.secondary : Color.red)
                                    if line.url == current {
                                        Text("当前").font(.caption2.weight(.semibold))
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("线路来自书源的 @line 分组；切换后取正文、段评都会走这条线路。")
                }
            }
            if let error {
                Section { Text(error).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("书源线路")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await load() }
    }

    /// 线路本地探测测速、本地选线，不经后端 getSourceLines/
    /// setSourceLine 转发。
    private func load() async {
        loading = true
        if let client = session.client {
            await BackendSourceSync.shared.ensureSource(
                client: client, url: source.bookSourceUrl)
        }
        guard let local = OfflineSourceStore.shared.sources
            .first(where: { $0.bookSourceUrl == source.bookSourceUrl }) else {
            error = "书源还没同步到本地，请检查后端连接后重试"
            loading = false
            return
        }
        let candidates = LocalSourceLineProbe.lines(for: local)
        current = LocalSourceLineProbe.currentLine(for: local)
        let key = OfflineSourceVars.key(for: source.bookSourceUrl)
        var measured: [SourceLine] = []
        for candidate in candidates {
            let result = await LocalSourceLineProbe.measure(
                candidate.url, key: key)
            measured.append(SourceLine(
                name: candidate.name, url: candidate.url,
                latency: result.ms ?? 0, ok: result.ms != nil))
        }
        lines = measured
        error = nil
        loading = false
    }

    private func select(_ line: SourceLine) async {
        OfflineSourceVars.setCacheValue(
            line.url, forKey: "qdBaseOverride",
            sourceURL: source.bookSourceUrl)
        OfflineSourceStore.shared.resetRuntime(source.bookSourceUrl)
        current = line.url
    }
}
