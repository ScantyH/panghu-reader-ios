import SwiftUI

struct BookshelfView: View {
    @EnvironmentObject private var session: Session
    @State private var books: [Book] = []
    @State private var groups: [BookGroup] = []
    @AppStorage("shelf.activeGroup") private var activeGroup = 0
    @State private var loading = false
    @State private var displayLimit = 60
    @State private var shelfQuery = ""
    @State private var showShelfSearch = false
    @State private var error: String?
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var updateChecking = false
    @State private var updateMessage: String?
    @State private var showGroupManager = false
    @AppStorage("shelf.viewMode") private var viewMode = 0
    @AppStorage("shelf.sortMode") private var sortMode = 0
    private var isList: Bool { viewMode == 1 }

    private let columns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
    ]

    private let compactColumns = [
        GridItem(.flexible(), spacing: 10, alignment: .top),
        GridItem(.flexible(), spacing: 10, alignment: .top),
        GridItem(.flexible(), spacing: 10, alignment: .top),
        GridItem(.flexible(), spacing: 10, alignment: .top),
    ]

    var body: some View {
        NavigationStack {
            Group {
                if let error, books.isEmpty {
                    ErrorState(message: error) { Task { await load() } }
                } else if books.isEmpty {
                    if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else {
                        EmptyStateView(icon: "books.vertical", title: "书架还是空的",
                                       message: "去「发现」搜索书籍，或在「我的 → 数据 → 本地书与分组」导入 TXT / EPUB。")
                    }
                } else {
                    shelf
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) {
                if selecting && !books.isEmpty {
                    selectionBar
                }
            }
            .refreshable { await load() }
            .task {
                if books.isEmpty, let cached = ShelfSnapshotCache.load(key: cacheKey) {
                    books = cached.books
                    groups = cached.groups
                }
                await load()
            }
            .onChange(of: activeGroup) { _, _ in displayLimit = 60 }
            .onChange(of: sortMode) { _, _ in displayLimit = 60 }
            .onChange(of: shelfQuery) { _, _ in displayLimit = 60 }
            .onAppear {
                // 从阅读器返回时刷新进度；首次出现交给 task
                if !books.isEmpty {
                    Task { await load() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .phShelfChanged)) { _ in
                // 在详情页改完书名/作者/分类/分组/封面后，返回书架前就把列表刷新好
                Task { await load() }
            }
            .task {
                // 书架常驻前台时每 30 秒静默同步一次：在网页/另一台设备改完信息，
                // 这里不用下拉也会自动出现（不显示加载态，不打断滚动）。
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if Task.isCancelled { break }
                    if !books.isEmpty { await load() }
                }
            }
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
            .sheet(isPresented: $showGroupManager) {
                ShelfGroupManagerView(
                    groups: $groups,
                    count: { group in books.filter { $0.group == group.groupId }.count },
                    onChanged: { await load() }
                )
            }
            .alert("提示", isPresented: Binding(
                get: { updateMessage != nil },
                set: { if !$0 { updateMessage = nil } }
            )) {
                Button("好") { updateMessage = nil }
            } message: {
                Text(updateMessage ?? "")
            }
        }
    }

    // MARK: - 内容

    private var shelf: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center) {
                    Text("书架")
                        .font(.system(size: 34, weight: .bold))
                    Spacer(minLength: 12)
                    viewModeBar
                }
                .padding(.top, 2)
                if showShelfSearch {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索书架中的书名或作者", text: $shelfQuery)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !shelfQuery.isEmpty {
                            Button { shelfQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if activeGroup == 0, let continueBook, !showShelfSearch {
                    ContinueReadingCard(book: continueBook, coverURL: session.client?.coverURL(for: continueBook))
                }
                if groups.contains(where: { $0.groupId != 0 }) {
                    groupChips
                }
                if showShelfSearch, shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                        Text("输入书名或作者搜索书架").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 80)
                } else if viewMode == 1 {
                    LazyVStack(spacing: 0) {
                        ForEach(pagedBooks) { book in
                            bookItem(book, asRow: true)
                                .onAppear { loadMoreIfNeeded(book) }
                            Divider().padding(.leading, 86)
                        }
                    }
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    LazyVGrid(columns: viewMode == 2 ? compactColumns : columns, alignment: .leading, spacing: viewMode == 2 ? 14 : 22) {
                        ForEach(pagedBooks) { book in
                            bookItem(book, asRow: false)
                                .onAppear { loadMoreIfNeeded(book) }
                        }
                    }
                }
                if pagedBooks.count < visibleBooks.count {
                    Button {
                        displayLimit += 60
                    } label: {
                        Label("加载更多（已显示 \(pagedBooks.count)/\(visibleBooks.count)）", systemImage: "arrow.down.circle")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 28)
        }
    }

    private var viewModeBar: some View {
        HStack(spacing: 6) {
            viewModeButton(0, icon: "square.grid.2x2", title: "网格")
            viewModeButton(1, icon: "list.bullet", title: "列表")
            viewModeButton(2, icon: "rectangle.grid.1x2", title: "紧凑")
        }
        .padding(4)
        .panghuGlass(cornerRadius: 16)
    }

    private func viewModeButton(_ mode: Int, icon: String, title: String) -> some View {
        Button {
            // 大书架切换布局时不要给几百本书一起做动画，否则会卡死主线程。
            viewMode = mode
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium))
                if viewMode == mode { Text(title).font(.caption2.weight(.medium)) }
            }
            .foregroundStyle(viewMode == mode ? Color.accentColor : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(viewMode == mode ? Color.accentColor.opacity(0.14) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var groupChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("全部", 0).id(0)
                    ForEach(groups.filter { $0.groupId != 0 }) { group in
                        chip(group.groupName, group.groupId).id(group.groupId)
                    }
                }
            }
            .onAppear {
                if activeGroup != 0 { proxy.scrollTo(activeGroup, anchor: .leading) }
            }
            .onChange(of: activeGroup) { _, value in
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(value, anchor: .leading) }
            }
        }
    }

    private func chip(_ title: String, _ id: Int) -> some View {
        let active = activeGroup == id
        return Button {
            withAnimation(.snappy(duration: 0.18)) { activeGroup = id }
        } label: {
            Text(title)
                .font(.subheadline.weight(active ? .semibold : .regular))
                .padding(.horizontal, 15)
                .padding(.vertical, 8)
                .background(active ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .foregroundStyle(active ? Color(uiColor: .systemBackground) : Color.secondary)
        }
        .buttonStyle(PressableCardStyle())
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            if !books.isEmpty {
                Button(selecting ? "完成" : "选择") {
                    selecting.toggle()
                    if !selecting { selected.removeAll() }
                }
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                showShelfSearch.toggle()
                if !showShelfSearch { shelfQuery = "" }
            } label: {
                Image(systemName: "magnifyingglass")
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Button {
                    Task { await checkUpdates() }
                } label: {
                    Label(updateChecking ? "更新中…" : "更新目录", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(updateChecking)
                NavigationLink {
                    LocalBooksView()
                } label: {
                    Label("本地书", systemImage: "plus")
                }
                Button {
                    showGroupManager = true
                } label: {
                    Label("书架分组", systemImage: "square.grid.2x2")
                }
                Menu {
                    Button {
                        viewMode = 0
                    } label: {
                        Label("网格", systemImage: "square.grid.2x2")
                    }
                    Button {
                        viewMode = 1
                    } label: {
                        Label("列表", systemImage: "list.bullet")
                    }
                    Button {
                        viewMode = 2
                    } label: {
                        Label("紧凑", systemImage: "rectangle.grid.1x2")
                    }
                } label: {
                    Label("书架布局", systemImage: "square.grid.3x3")
                }
                NavigationLink {
                    LocalBooksView()
                } label: {
                    Label("文件管理", systemImage: "folder")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    @ViewBuilder
    private func sortButton(_ title: String, mode: Int) -> some View {
        Button {
            sortMode = mode
        } label: {
            if sortMode == mode {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    // MARK: - 单个书籍（正常进详情 / 选择模式多选）

    @ViewBuilder
    private func bookItem(_ book: Book, asRow: Bool) -> some View {
        let content = Group {
            if asRow {
                BookRow(book: book, coverURL: session.client?.coverURL(for: book))
            } else {
                BookCard(book: book, coverURL: session.client?.coverURL(for: book))
            }
        }

        if selecting {
            Button {
                toggleSelection(book)
            } label: {
                content.overlay(alignment: .topTrailing) {
                    Image(systemName: selected.contains(book.bookUrl) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected.contains(book.bookUrl) ? Color.accentColor : Color.secondary)
                        .background(Circle().fill(Color(uiColor: .systemBackground)).padding(3))
                        .padding(6)
                }
            }
            .buttonStyle(PressableCardStyle())
        } else {
            NavigationLink(value: book) {
                content.overlay(alignment: .topLeading) {
                    if book.hasUpdate, book.newChapterCount > 0 {
                        Text("更新 \(book.newChapterCount)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.85, green: 0.26, blue: 0.22), in: Capsule())
                            .padding(6)
                    }
                }
            }
            .buttonStyle(PressableCardStyle())
            .contextMenu {
                Menu("移到分组") {
                    Button("未分组") { Task { await move(book, to: 0) } }
                    ForEach(groups.filter { $0.groupId != 0 }) { group in
                        Button(group.groupName) { Task { await move(book, to: group.groupId) } }
                    }
                    if book.group != 0 {
                        Divider()
                        Button("移出分组") { Task { await move(book, to: 0) } }
                    }
                }
                Button(role: .destructive) {
                    Task { await remove(book) }
                } label: {
                    Label("从书架移除", systemImage: "trash")
                }
            }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 16) {
            Text("已选 \(selected.count)")
                .font(.subheadline.weight(.medium))
            Spacer()
            Menu {
                Button("未分组") { Task { await moveSelected(to: 0) } }
                ForEach(groups.filter { $0.groupId != 0 }) { group in
                    Button(group.groupName) { Task { await moveSelected(to: group.groupId) } }
                }
            } label: {
                Label("移动分组", systemImage: "folder")
            }
            .disabled(selected.isEmpty)
            Button(role: .destructive) {
                Task { await deleteSelected() }
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(selected.isEmpty)
        }
        .font(.subheadline)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .panghuGlass(cornerRadius: 26)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    private func toggleSelection(_ book: Book) {
        Haptics.select()
        if selected.contains(book.bookUrl) {
            selected.remove(book.bookUrl)
        } else {
            selected.insert(book.bookUrl)
        }
    }

    private func move(_ book: Book, to groupId: Int) async {
        guard let client = session.client else { return }
        try? await client.saveBookGroupId(bookUrl: book.bookUrl, groupId: groupId)
        await load()
    }

    private func moveSelected(to groupId: Int) async {
        guard let client = session.client else { return }
        for url in selected {
            try? await client.saveBookGroupId(bookUrl: url, groupId: groupId)
        }
        selected.removeAll()
        selecting = false
        await load()
    }

    private func deleteSelected() async {
        guard let client = session.client else { return }
        let targets = books.filter { selected.contains($0.bookUrl) }
        try? await client.deleteBooks(targets)
        selected.removeAll()
        selecting = false
        await load()
    }

    // MARK: - 数据

    private func checkUpdates() async {
        guard let client = session.client else { return }
        updateChecking = true
        updateMessage = nil
        do {
            let started = try await client.startChapterUpdateCheck()
            guard started.started else {
                updateChecking = false
                updateMessage = started.reason == "already-running"
                    ? "已经在检查了，稍等一下"
                    : "书架里没有可检查更新的连载书"
                return
            }
            for _ in 0..<120 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let status = try await client.chapterUpdateStatus()
                if status.running { continue }
                updateChecking = false
                var lines: [String] = []
                if status.updatedBooks.isEmpty {
                    lines.append("没有发现新章节")
                } else {
                    lines.append("\(status.updatedBooks.count) 本有更新：")
                    for book in status.updatedBooks.prefix(6) {
                        lines.append("· \(book.name) +\(book.added) 章")
                    }
                }
                if !status.failedBooks.isEmpty {
                    lines.append("\(status.failedBooks.count) 本检查失败")
                }
                updateMessage = lines.joined(separator: "\n")
                await load()
                return
            }
            updateChecking = false
            updateMessage = "检查超时，稍后下拉刷新书架看结果"
        } catch {
            updateChecking = false
            updateMessage = error.localizedDescription
        }
    }

    private var visibleBooks: [Book] {
        let key = shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let grouped = activeGroup == 0 ? books : books.filter { $0.group == activeGroup }
        let filtered = key.isEmpty ? grouped : grouped.filter {
            $0.name.localizedCaseInsensitiveContains(key) || $0.author.localizedCaseInsensitiveContains(key)
        }
        return filtered.sorted {
            switch sortMode {
            case 1:
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            case 2:
                return $0.author.localizedStandardCompare($1.author) == .orderedAscending
            case 3:
                if $0.hasUpdate != $1.hasUpdate { return $0.hasUpdate }
                if $0.newChapterCount != $1.newChapterCount { return $0.newChapterCount > $1.newChapterCount }
                return $0.durChapterTime > $1.durChapterTime
            default:
                if $0.durChapterTime != $1.durChapterTime { return $0.durChapterTime > $1.durChapterTime }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    private var pagedBooks: [Book] {
        Array(visibleBooks.prefix(displayLimit))
    }

    private func loadMoreIfNeeded(_ book: Book) {
        guard book.id == pagedBooks.last?.id, pagedBooks.count < visibleBooks.count else { return }
        displayLimit += 60
    }

    private var cacheKey: String {
        let base = session.client?.baseURL.absoluteString ?? "local"
        return base + "|" + session.username
    }

    private var continueBook: Book? {
        visibleBooks.first { $0.durChapterTime > 0 } ?? visibleBooks.first
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        error = nil
        do {
            async let shelfBooks = client.bookshelf()
            async let groupList = client.groups()
            books = try await shelfBooks
            groups = try await groupList
            ShelfSnapshotCache.save(books: books, groups: groups, key: cacheKey)
            if activeGroup != 0, !groups.contains(where: { $0.groupId == activeGroup }) {
                activeGroup = 0
            }
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func remove(_ book: Book) async {
        guard let client = session.client else { return }
        do {
            try await client.deleteBooks([book])
            books.removeAll { $0.bookUrl == book.bookUrl }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - 卡片

private struct ContinueReadingCard: View {
    let book: Book
    let coverURL: URL?
    @State private var showReader = false

    var body: some View {
        Button { showReader = true } label: {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(book.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(book.kind.isEmpty ? book.author : "\(book.author) · \(book.kind)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("第 \(book.durChapterIndex + 1) 章 · 共 \(book.totalChapterNum) 章")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                    HStack(spacing: 8) {
                        ReadingProgressBar(value: book.progressFraction).frame(width: 110)
                        Text("\(Int(book.progressFraction * 100))%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                    Text("继续阅读")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Color.primary, in: Capsule())
                        .padding(.top, 10)
                }
                Spacer(minLength: 0)
                CoverImage(url: coverURL, name: book.name)
                    .frame(width: 94, height: 126)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 6)
            }
            .padding(20)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(PressableCardStyle())
        .fullScreenCover(isPresented: $showReader) {
            ReaderView(book: book)
        }
    }
}

private struct BookCard: View {
    let book: Book
    let coverURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 固定 3:4 容器：不管封面原图是什么比例都只做等比裁切，绝不拉伸，
            // 卡片高度也保持一致（1600×2678 这类长图不会把网格撑歪）。
            Color.clear
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .overlay {
                    CoverImage(url: coverURL, name: book.name)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if book.unreadCount > 0 {
                        Text(book.unreadCount > 99 ? "99+" : "\(book.unreadCount)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.red, in: Capsule())
                            .padding(5)
                    }
                }
                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
            Text(book.name)
                .font(.footnote.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
            Text(book.kind.isEmpty ? book.author : "\(book.author) · \(book.kind)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            ReadingProgressBar(value: book.progressFraction)
            Text("已读 \(Int(book.progressFraction * 100))%")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

private struct BookRow: View {
    let book: Book
    let coverURL: URL?

    var body: some View {
        HStack(spacing: 12) {
            CoverImage(url: coverURL, name: book.name)
                .frame(width: 56, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(book.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(book.kind.isEmpty ? book.author : "\(book.author) · \(book.kind)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(book.durChapterTime > 0
                     ? "已读：\(book.durChapterTitle.isEmpty ? "第 \(book.durChapterIndex + 1) 章" : book.durChapterTitle)"
                     : "共 \(book.totalChapterNum) 章")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ReadingProgressBar(value: book.progressFraction).padding(.top, 2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}
