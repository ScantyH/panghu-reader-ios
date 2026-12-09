import SwiftUI
import UniformTypeIdentifiers

struct EditBookView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss

    let book: Book
    let groups: [BookGroup]
    let onSaved: (Book) -> Void

    @State private var name = ""
    @State private var author = ""
    @State private var kind = ""
    @State private var intro = ""
    @State private var group = 0
    @State private var customCoverUrl = ""
    @State private var busy = false
    @State private var message: String?
    @State private var showPicker = false

    var body: some View {
        NavigationStack {
            Form {
                Section("封面") {
                    HStack(spacing: 16) {
                        CoverImage(url: coverURL, name: name)
                            .frame(width: 72, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 8) {
                            Button("更换封面") { showPicker = true }
                            if !customCoverUrl.isEmpty {
                                Button("恢复默认封面", role: .destructive) {
                                    Task { await resetCover() }
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.footnote)
                    }
                }

                Section("信息") {
                    TextField("书名", text: $name)
                    TextField("作者", text: $author)
                    TextField("分类（如 玄幻 / 都市）", text: $kind)
                    Picker("分组", selection: $group) {
                        Text("未分组").tag(0)
                        ForEach(groups.filter { $0.groupId != 0 }) { item in
                            Text(item.groupName).tag(item.groupId)
                        }
                    }
                }

                Section("简介") {
                    TextEditor(text: $intro)
                        .frame(minHeight: 120)
                }

                if let message {
                    Text(message).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("编辑书籍")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "保存中…" : "保存") { Task { await save() } }
                        .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.image], allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        await changeCover(url)
                    }
                case .failure(let error):
                    message = error.localizedDescription
                }
            }
            .onAppear {
                name = book.name
                author = book.author
                kind = book.kind
                intro = book.intro
                group = book.group
                customCoverUrl = book.customCoverUrl
            }
        }
    }

    private var coverURL: URL? {
        var draft = book
        draft.customCoverUrl = customCoverUrl
        draft.name = name
        return session.client?.coverURL(for: draft)
    }

    private func changeCover(_ url: URL) async {
        guard let client = session.client else { return }
        busy = true
        do {
            let saved = try await client.uploadCover(bookUrl: book.bookUrl, fileURL: url)
            customCoverUrl = saved.customCoverUrl
            onSaved(saved)
            NotificationCenter.default.post(name: .phShelfChanged, object: nil)
            message = "封面已更新"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func resetCover() async {
        guard let client = session.client else { return }
        do {
            let saved = try await client.resetCover(bookUrl: book.bookUrl)
            customCoverUrl = ""
            onSaved(saved)
            NotificationCenter.default.post(name: .phShelfChanged, object: nil)
        } catch {
            message = error.localizedDescription
        }
    }

    private func save() async {
        guard let client = session.client else { return }
        busy = true
        var updated = book
        updated.name = name.trimmingCharacters(in: .whitespaces)
        updated.author = author.trimmingCharacters(in: .whitespaces)
        updated.kind = kind.trimmingCharacters(in: .whitespaces)
        updated.intro = intro
        updated.group = group
        do {
            let saved = try await client.saveBook(updated)
            if group != book.group {
                // 手动改了分组：记下来，自动分组以后不再动这本书。
                ShelfGroupRuleStore.shared.markManual(
                    bookUrl: book.bookUrl, scope: ShelfBridge.orderScope(session: session))
            }
            onSaved(saved)
            NotificationCenter.default.post(name: .phShelfChanged, object: nil)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }
}

extension Notification.Name {
    /// 书架信息被修改（书名/作者/分类/分组/封面）后广播，书架页据此自动刷新，无需下拉。
    static let phShelfChanged = Notification.Name("phShelfChanged")
}
