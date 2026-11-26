import SwiftUI

struct BookDetailView: View {
    @EnvironmentObject private var session: Session
    private let book: Book

    @State private var detail: Book
    @State private var groups: [BookGroup] = []
    @State private var inShelf = false
    @State private var busy = false
    @State private var error: String?
    @State private var showEdit = false
    @State private var reparseMessage: String?
    @State private var showReader = false

    init(book: Book) {
        self.book = book
        _detail = State(initialValue: book)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                actions
                meta
                if !detail.intro.isEmpty { intro }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(detail.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        showEdit = true
                    } label: {
                        Label("编辑信息与封面", systemImage: "square.and.pencil")
                    }
                    if inShelf, detail.origin.hasPrefix("local://") {
                        Button {
                            Task { await reparseTOC() }
                        } label: {
                            Label("重新识别目录", systemImage: "list.bullet.rectangle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(!inShelf)
            }
        }
        .sheet(isPresented: $showEdit) {
            EditBookView(book: detail, groups: groups) { saved in
                detail = saved
                inShelf = true
            }
        }
        .alert("目录识别", isPresented: Binding(
            get: { reparseMessage != nil },
            set: { if !$0 { reparseMessage = nil } }
        )) {
            Button("好") { reparseMessage = nil }
        } message: {
            Text(reparseMessage ?? "")
        }
        .task { await load() }
    }

    private func reparseTOC() async {
        guard let client = session.client else { return }
        do {
            let result = try await client.reparseBookToc(bookUrl: detail.bookUrl)
            ReaderCache.clearTOC(bookUrl: detail.bookUrl)
            reparseMessage = "识别完成：\(result.oldCount) 章 → \(result.newCount) 章；下次打开会从后端重新拉取目录。"
            await load()
        } catch {
            reparseMessage = error.localizedDescription
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            CoverImage(url: session.client?.coverURL(for: detail), name: detail.name)
                .frame(width: 112, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
            VStack(alignment: .leading, spacing: 8) {
                Text(detail.name).font(.title3.weight(.semibold)).lineLimit(2)
                Text(detail.author).font(.subheadline).foregroundStyle(.secondary)
                if detail.totalChapterNum > 0 {
                    Text("共 \(detail.totalChapterNum) 章").font(.caption).foregroundStyle(.secondary)
                }
                if detail.durChapterTime > 0 {
                    HStack(spacing: 8) {
                        ReadingProgressBar(value: detail.progressFraction).frame(width: 100)
                        Text("已读 \(Int(detail.progressFraction * 100))%").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("分组：\(groupName)").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var groupName: String {
        groups.first(where: { $0.groupId == detail.group })?.groupName ?? "未分组"
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("简介").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            Text(detail.intro)
                .font(.callout)
                .lineSpacing(3)
                .foregroundStyle(.primary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                showReader = true
            } label: {
                Text(detail.durChapterTime > 0 ? "继续阅读" : "开始阅读")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Color.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .fullScreenCover(isPresented: $showReader) {
                BookOpeningView(
                    coverURL: session.client?.coverURL(for: detail),
                    title: detail.name
                ) {
                    ReaderView(book: detail)
                }
            }

            HStack(spacing: 12) {
                if !inShelf {
                    Button {
                        Task { await addToShelf() }
                    } label: {
                        Label("加入书架", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                }
                Menu {
                    ForEach(groups) { group in
                        Button {
                            Task { await changeGroup(group.groupId) }
                        } label: {
                            if group.groupId == detail.group {
                                Label(group.groupName, systemImage: "checkmark")
                            } else {
                                Text(group.groupName)
                            }
                        }
                    }
                } label: {
                    Label(groupName, systemImage: "folder")
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }
                .buttonStyle(.bordered)
                .disabled(groups.isEmpty)
            }
        }
    }

    private var meta: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !detail.latestChapterTitle.isEmpty {
                row("最新章节", detail.latestChapterTitle)
            }
            if !detail.durChapterTitle.isEmpty {
                row("上次读到", detail.durChapterTitle)
            }
            if !detail.originName.isEmpty {
                row("书源", detail.originName)
            } else if !detail.origin.isEmpty {
                row("书源", detail.origin)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).font(.footnote).multilineTextAlignment(.trailing).lineLimit(2)
        }
    }

    // MARK: - 数据

    private func load() async {
        guard let client = session.client else { return }
        groups = (try? await client.groups()) ?? []
        if let shelf = try? await client.bookshelf() {
            if let existing = shelf.first(where: { $0.bookUrl == detail.bookUrl }) {
                detail = existing
                inShelf = true
            }
        }
        if detail.totalChapterNum == 0, !detail.origin.isEmpty {
            if let info = try? await client.bookInfo(url: detail.bookUrl, origin: detail.origin) {
                var merged = info
                merged.bookUrl = detail.bookUrl
                if merged.origin.isEmpty { merged.origin = detail.origin }
                detail = merged
            }
        }
    }

    private func addToShelf() async {
        guard let client = session.client else { return }
        busy = true
        do {
            detail = try await client.saveBook(detail)
            inShelf = true
        } catch {
            self.error = error.localizedDescription
        }
        busy = false
    }

    private func changeGroup(_ groupId: Int) async {
        guard let client = session.client else { return }
        do {
            try await client.saveBookGroupId(bookUrl: detail.bookUrl, groupId: groupId)
            detail.group = groupId
        } catch {
            self.error = error.localizedDescription
        }
    }
}
