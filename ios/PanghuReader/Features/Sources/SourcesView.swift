import SwiftUI
import UIKit

struct SourcesView: View {
    @EnvironmentObject private var session: Session
    @State private var sources: [BookSourceRow] = []
    @State private var loading = true
    @State private var error: String?
    @State private var message: String?
    @State private var showURLImport = false
    @State private var showJSONImport = false
    @State private var showBatchTest = false
    @State private var exportURL: URL?
    @State private var urlText = ""
    @State private var jsonText = ""
    @State private var busy = false

    private var grouped: [(String, [BookSourceRow])] {
        Dictionary(grouping: sources, by: { $0.displayGroup })
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value.sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }) }
    }

    private var enabledCount: Int { sources.filter(\.enabled).count }

    var body: some View {
        Group {
            if loading && sources.isEmpty {
                ProgressView()
            } else if let error, sources.isEmpty {
                ErrorState(message: error) { Task { await load() } }
            } else {
                list
            }
        }
        .navigationTitle("书源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $showURLImport) { urlImportSheet }
        .sheet(isPresented: $showJSONImport) { jsonImportSheet }
        .sheet(isPresented: $showBatchTest) {
            BatchTestView(sources: sources)
        }
        .sheet(isPresented: Binding(
            get: { exportURL != nil },
            set: { if !$0 { exportURL = nil } }
        )) {
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.secondary)
                Text("书源文件已生成").font(.headline)
                if let exportURL {
                    Text(exportURL.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ShareLink(item: exportURL) {
                        Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.primary)
                }
            }
            .padding(28)
            .presentationDetents([.medium])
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

    private var list: some View {
        List {
            Section {
                HStack {
                    Text("\(sources.count) 个书源")
                    Spacer()
                    Text("已启用 \(enabledCount)")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
            }

            ForEach(grouped, id: \.0) { group, items in
                Section {
                    ForEach(items) { source in
                        row(source)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    Task { await delete(source) }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    HStack {
                        Text(group)
                        Spacer()
                        if isBundle(group, items: items) {
                            Button(allEnabled(items) ? "停用整批" : "启用整批") {
                                Task { await setBundle(group, enabled: !allEnabled(items)) }
                            }
                            .font(.caption)
                            .textCase(nil)
                        }
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    Task { await purgeInvalid() }
                } label: {
                    Label("清理已标记失效的书源", systemImage: "trash.slash")
                }
                .disabled(sources.allSatisfy { !$0.invalid })
            } footer: {
                Text("在书源详情里「检测可用性」后，失效的源会带红色标记，可在这里一次清掉。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationDestination(for: BookSourceRow.self) { source in
            SourceDetailView(source: source)
        }
        .overlay {
            if busy {
                ProgressView().padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func row(_ source: BookSourceRow) -> some View {
        HStack(alignment: .center, spacing: 12) {
            NavigationLink(value: source) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(source.bookSourceName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if source.invalid {
                            Text("失效")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.red)
                        }
                        Text(source.type == "webview" ? "WebView" : "规则")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Text(source.bookSourceUrl)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { source.enabled },
                set: { value in toggle(source, value) }
            ))
            .labelsHidden()
        }
        .padding(.vertical, 2)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Button {
                    urlText = ""
                    showURLImport = true
                } label: {
                    Label("从订阅链接导入", systemImage: "link.badge.plus")
                }
                Button {
                    jsonText = ""
                    showJSONImport = true
                } label: {
                    Label("粘贴书源 JSON", systemImage: "doc.on.clipboard")
                }
                Button {
                    UIPasteboard.general.string = session.client?.subscribeURL ?? ""
                    message = "订阅地址已复制，可粘贴到「阅读 3」客户端。"
                } label: {
                    Label("复制订阅地址", systemImage: "doc.on.doc")
                }
                Button {
                    Task { await exportSources() }
                } label: {
                    Label("导出书源文件", systemImage: "square.and.arrow.up")
                }
                Divider()
                Button {
                    showBatchTest = true
                } label: {
                    Label("批量检测全部书源", systemImage: "checkmark.seal")
                }
                Button {
                    Task { await load() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    private var urlImportSheet: some View {
        NavigationStack {
            Form {
                Section("书源订阅链接") {
                    TextField("https://…/book-sources.json", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section {
                    Text("支持阅读 3 的书源 JSON 地址；导入后会追加到现有书源。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showURLImport = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        Task { await importFromURL() }
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var jsonImportSheet: some View {
        NavigationStack {
            Form {
                Section("书源 JSON") {
                    TextEditor(text: $jsonText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 220)
                }
            }
            .navigationTitle("粘贴导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showJSONImport = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        Task { await importFromJSON() }
                    }
                    .disabled(jsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    // MARK: - 行为

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        error = nil
        do {
            sources = try await client.sourceList()
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func toggle(_ source: BookSourceRow, _ value: Bool) {
        guard let client = session.client else { return }
        if let index = sources.firstIndex(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
            sources[index].enabled = value
        }
        Task {
            do {
                try await client.setSourceEnabled(url: source.bookSourceUrl, enabled: value)
            } catch {
                self.message = error.localizedDescription
                await load()
            }
        }
    }

    private func allEnabled(_ items: [BookSourceRow]) -> Bool {
        items.allSatisfy(\.enabled)
    }

    private func isBundle(_ group: String, items: [BookSourceRow]) -> Bool {
        items.contains { !$0.bundle.isEmpty && $0.bundle == group }
    }

    private func setBundle(_ name: String, enabled: Bool) async {
        guard let client = session.client else { return }
        do {
            try await client.setBundleEnabled(bundle: name, enabled: enabled)
            await load()
            message = enabled ? "已启用「\(name)」" : "已停用「\(name)」"
        } catch {
            message = error.localizedDescription
        }
    }

    private func delete(_ source: BookSourceRow) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteSource(url: source.bookSourceUrl)
            sources.removeAll { $0.bookSourceUrl == source.bookSourceUrl }
        } catch {
            message = error.localizedDescription
        }
    }

    private func purgeInvalid() async {
        guard let client = session.client else { return }
        do {
            try await client.deleteInvalidSources()
            await load()
            message = "已清理失效书源"
        } catch {
            message = error.localizedDescription
        }
    }

    private func exportSources() async {
        guard let client = session.client else { return }
        busy = true
        do {
            let data = try await client.exportBookSourcesData()
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmm"
            let name = "胖虎阅读书源-\(formatter.string(from: Date())).json"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func importFromURL() async {
        guard let client = session.client else { return }
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, URL(string: text) != nil else {
            message = "链接不合法"
            return
        }
        busy = true
        do {
            let items = try await client.readRemoteSources(url: text)
            guard !items.isEmpty else {
                busy = false
                message = "链接里没有解析到书源"
                return
            }
            try await client.importSources(json: items)
            showURLImport = false
            await load()
            message = "已导入 \(items.count) 个书源"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func importFromJSON() async {
        guard let client = session.client else { return }
        let text = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let data = text.data(using: .utf8) else {
            message = "内容为空"
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            message = "不是合法的 JSON"
            return
        }
        let items = object as? [Any] ?? [object]
        busy = true
        do {
            try await client.importSources(json: items)
            showJSONImport = false
            await load()
            message = "已导入 \(items.count) 个书源"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }
}
