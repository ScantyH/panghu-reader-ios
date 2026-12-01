import SwiftUI

struct LocalBackupPayload: Codable {
    var version: Int = 1
    var createdAt: Double
    var books: [LocalBook]
    var groups: [String]
    var covers: [String: Data]
    var sources: [LocalSourceBackup]
    var bookmarks: [LocalBookmark]
    var replaceRules: [LocalReplaceRule]? = nil
    var rssFeeds: [String]? = nil
    /// 书源网络书（本地模式搜索后加入书架的书）。
    var sourceBooks: [LocalSourceBook]? = nil
}

enum LocalWebDAVClient {
    static func upload(_ data: Data, to urlString: String, username: String, password: String) async throws {
        let request = try makeRequest(urlString: urlString, method: "PUT", username: username, password: password)
        var mutable = request
        mutable.httpBody = data
        mutable.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await URLSession.shared.data(for: mutable)
        try validate(response)
    }

    static func download(from urlString: String, username: String, password: String) async throws -> Data {
        let request = try makeRequest(urlString: urlString, method: "GET", username: username, password: password)
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response)
        return data
    }

    private static func makeRequest(urlString: String, method: String, username: String, password: String) throws -> URLRequest {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw LocalLibraryError.message("WebDAV 地址不合法")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 90
        if !username.isEmpty {
            let credential = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LocalLibraryError.message("WebDAV 没有返回有效响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LocalLibraryError.message("WebDAV 返回 HTTP \(http.statusCode)")
        }
    }
}

struct LocalBackupView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var sources = LocalSourcesStore.shared
    @ObservedObject private var bookmarks = LocalBookmarksStore.shared
    @ObservedObject private var replaceRules = LocalReplaceRulesStore.shared
    @ObservedObject private var rss = LocalRssStore.shared
    @ObservedObject private var sourceShelf = LocalSourceShelf.shared

    @AppStorage("webdav.url") private var url = ""
    @AppStorage("webdav.username") private var username = ""
    @AppStorage("webdav.password") private var password = ""

    @State private var busy = false
    @State private var message: String?
    @State private var confirmingRestore = false

    var body: some View {
        Form {
            Section {
                TextField("WebDAV 文件地址", text: $url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("用户名", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码", text: $password)
            } header: {
                Text("WebDAV")
            } footer: {
                Text("填到具体文件，例如 https://dav.example.com/panghu/local-backup.json。目录需要提前存在。")
            }

            Section {
                Button {
                    Task { await backup() }
                } label: {
                    Label(busy ? "处理中…" : "备份到 WebDAV", systemImage: "arrow.up.doc")
                }
                .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty)

                Button {
                    confirmingRestore = true
                } label: {
                    Label("从 WebDAV 恢复", systemImage: "arrow.down.doc")
                }
                .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                Text("备份包含本地书（正文、进度、封面）、书源网络书书架、分组、书源文件和书签；恢复会覆盖当前本地数据。")
            }
        }
        .navigationTitle("本地备份")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("从 WebDAV 恢复？", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("恢复并覆盖本地数据", role: .destructive) {
                Task { await restore() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("恢复后当前本地书、分组、书源和书签会被覆盖。")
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

    private func backup() async {
        busy = true
        defer { busy = false }
        do {
            let payload = LocalBackupPayload(
                createdAt: Date().timeIntervalSince1970,
                books: library.books,
                groups: library.groups,
                covers: library.backupCovers(),
                sources: sources.backup(),
                bookmarks: bookmarks.bookmarks,
                replaceRules: replaceRules.rules,
                rssFeeds: rss.feedURLs,
                sourceBooks: sourceShelf.books
            )
            let data = try JSONEncoder().encode(payload)
            try await LocalWebDAVClient.upload(
                data,
                to: url,
                username: username,
                password: password
            )
            message = "已备份 \(library.books.count + sourceShelf.books.count) 本书、\(sources.files.count) 个书源文件，共 \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))"
        } catch {
            message = error.localizedDescription
        }
    }

    private func restore() async {
        busy = true
        defer { busy = false }
        do {
            let data = try await LocalWebDAVClient.download(
                from: url,
                username: username,
                password: password
            )
            let payload = try JSONDecoder().decode(LocalBackupPayload.self, from: data)
            library.restore(books: payload.books, groups: payload.groups, covers: payload.covers)
            sources.restore(payload.sources)
            bookmarks.replaceAll(payload.bookmarks)
            replaceRules.replaceAll(payload.replaceRules ?? [])
            rss.replaceFeedURLs(payload.rssFeeds ?? [])
            sourceShelf.restore(payload.sourceBooks ?? [])
            OfflineSourceStore.shared.reload()
            message = "已恢复 \(payload.books.count + (payload.sourceBooks?.count ?? 0)) 本书、\(payload.sources.count) 个书源文件"
        } catch {
            message = error.localizedDescription
        }
    }
}
