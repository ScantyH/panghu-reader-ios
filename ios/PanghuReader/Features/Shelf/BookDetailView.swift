import SwiftUI
import UIKit

struct BookDetailView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.colorScheme) private var colorScheme
    /// 五期详情区域 CSS（空 = 现有行为）；远程到数经 store bump 重绘。
    @ObservedObject private var themeOverlays = ReaderThemeOverlayStore.shared
    private let book: Book

    @State private var detail: Book
    @State private var groups: [BookGroup] = []
    @State private var inShelf = false
    @State private var busy = false
    @State private var error: String?
    @State private var showEdit = false
    @State private var infoMessage: String?
    @State private var showReader = false
    @State private var coverFrame: CGRect?
    @State private var zoomImage: UIImage?
    @State private var exportFile: ExportFile?
    @State private var directoryChapters: [Chapter] = []
    @State private var directoryExpanded = false

    init(book: Book) {
        self.book = book
        _detail = State(initialValue: book)
    }

    var body: some View {
        ScrollView {
            // 六期 detail 区域：无自定义文档时 fallback 原生逐字不变。
            LayoutAreaHost(
                area: .detail,
                slots: [
                    LayoutSlot("header") { header },
                    LayoutSlot("actions") { detailActionsHost },
                    LayoutSlot("meta") { meta },
                    LayoutSlot.when(!detail.intro.isEmpty, "summary") {
                        detailSummaryHost
                    },
                    LayoutSlot("directory") { detailDirectoryHost },
                ],
                context: detailLayoutContext
            ) {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    detailActionsHost
                    meta
                    if !detail.intro.isEmpty { detailSummaryHost }
                    detailDirectoryHost
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            .padding(20)
        }
        .background {
            ZStack {
                Color(uiColor: .systemGroupedBackground)
                ReaderCSSBackgroundView(style: detailOverallStyle)
            }
            .ignoresSafeArea()
        }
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
                    if inShelf {
                        Menu("导出已缓存内容") {
                            Button("导出 TXT") { Task { await exportBook("txt") } }
                            Button("导出 EPUB") { Task { await exportBook("epub") } }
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
        .sheet(item: $exportFile) { file in
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("导出文件已生成").font(.headline)
                Text(file.url.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                ShareLink(item: file.url) {
                    Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(28)
            .presentationDetents([.medium])
        }
        .alert("提示", isPresented: Binding(
            get: { infoMessage != nil },
            set: { if !$0 { infoMessage = nil } }
        )) {
            Button("好") { infoMessage = nil }
        } message: {
            Text(infoMessage ?? "")
        }
        .task { await load() }
    }

    // MARK: - 六期布局容器

    private var detailLayoutContext: LayoutContext {
        var context = LayoutContext(area: .detail)
        context.book = LayoutContext.bookObject(detail)
        context.source = [
            "id": .string(detail.origin),
            "name": .string(detail.originName),
        ]
        return context
    }

    /// detailActions 区域包裹操作区（开始阅读/加入书架/分组）。
    private var detailActionsHost: some View {
        LayoutAreaHost(
            area: .detailActions,
            slots: [LayoutSlot("actions") { actions }],
            context: detailLayoutContext
        ) {
            actions
        }
    }

    /// detailSummary 区域包裹简介卡。
    private var detailSummaryHost: some View {
        LayoutAreaHost(
            area: .detailSummary,
            slots: [LayoutSlot("summary") { intro }],
            context: detailLayoutContext
        ) {
            intro
        }
    }

    /// detailDirectory 区域：原生目录列表（进页拉目录，预览前 30 行、
    /// 可展开全部；LazyVStack 承千章）。行级区域 detailChapter 包
    /// 章节行、directoryVolume 包分卷行，插槽与编辑器声明一致
    ///（row/title/download），自定义文档真实生效。
    private var detailDirectoryHost: some View {
        LayoutAreaHost(
            area: .detailDirectory,
            slots: [LayoutSlot("list") { directoryList }],
            context: detailLayoutContext
        ) {
            directoryList
        }
    }

    @ViewBuilder
    private var directoryList: some View {
        if !directoryChapters.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("目录").font(.headline)
                    Text("共 \(directoryChapters.count) 章")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if directoryChapters.count > 30 {
                        Button(directoryExpanded ? "收起" : "展开全部") {
                            directoryExpanded.toggle()
                        }
                        .font(.caption)
                    }
                }
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(directoryExpanded ? directoryChapters
                            : Array(directoryChapters.prefix(30))) { chapter in
                        directoryRow(chapter)
                        Divider()
                    }
                }
            }
            .padding(16)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    @ViewBuilder
    private func directoryRow(_ chapter: Chapter) -> some View {
        if chapter.isVolume {
            LayoutAreaHost(
                area: .directoryVolume,
                slots: [
                    LayoutSlot("row") { directoryVolumeRow(chapter) },
                    LayoutSlot("title") { Text(chapter.title) },
                ],
                context: detailLayoutContext
            ) { directoryVolumeRow(chapter) }
        } else {
            LayoutAreaHost(
                area: .detailChapter,
                slots: [
                    LayoutSlot("row") { directoryChapterRow(chapter) },
                    LayoutSlot("title") { Text(chapter.title) },
                    LayoutSlot.empty("download"),
                ],
                context: detailLayoutContext
            ) { directoryChapterRow(chapter) }
        }
    }

    private func directoryVolumeRow(_ chapter: Chapter) -> some View {
        Text(chapter.title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .padding(.vertical, 8)
    }

    private func directoryChapterRow(_ chapter: Chapter) -> some View {
        HStack(spacing: 8) {
            Text(chapter.title)
                .font(.subheadline)
                .lineLimit(1)
            if chapter.index == detail.durChapterIndex {
                Text("读到这里")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func exportBook(_ format: String) async {
        busy = true
        defer { busy = false }
        do {
            let data: Data
            if detail.isLocalUpload {
                // 导入后端的 TXT 书：书籍内容在后端，导出仍走后端。
                guard let client = session.client else { return }
                data = try await client.exportBookData(
                    bookUrl: detail.bookUrl, format: format)
            } else {
                // 网络书源书：只拼 App 本机已缓存章节，不拉后端缓存。
                let chapters = LocalBookExport.cachedChapters(
                    bookUrl: detail.bookUrl)
                guard !chapters.isEmpty else {
                    infoMessage = "本机还没有缓存章节，先在阅读器里缓存后再导出"
                    return
                }
                data = format == "epub"
                    ? LocalBookExport.epub(book: detail, chapters: chapters)
                    : LocalBookExport.txt(book: detail, chapters: chapters)
            }
            let safe = detail.name.replacingOccurrences(of: "/", with: "_")
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(safe).\(format)")
            try data.write(to: url, options: .atomic)
            exportFile = ExportFile(url: url)
        } catch {
            infoMessage = error.localizedDescription
        }
    }

    private func reparseTOC() async {
        guard let client = session.client else { return }
        do {
            let result = try await client.reparseBookToc(bookUrl: detail.bookUrl)
            // 目录结构变了，按 index 保存的正文/段评缓存必须一起清掉，避免串章。
            ReaderCache.clear(bookUrl: detail.bookUrl)
            infoMessage = "识别完成：\(result.oldCount) 章 → \(result.newCount) 章；下次打开会从后端重新拉取目录。"
            await load(useCache: false)
        } catch {
            infoMessage = error.localizedDescription
        }
    }

    /// 1.9.142：封面放大打开——点封面/点按钮同一条路。
    private func openReader() {
        let url = session.client?.coverURL(for: detail)
        zoomImage = url.flatMap { CoverCache.shared.cached($0) }
        CoverZoomOverlay.shared.open(CoverZoomRequest(
            key: detail.bookUrl, title: detail.name, coverURL: url,
            image: zoomImage, sourceFrame: coverFrame, cornerRadius: 8
        )) { showReader = true }
    }

    // MARK: - 五期详情区域 CSS（基础颜色/背景/content，空表不变）

    private var detailSheet: ReaderCSSSheet {
        ReaderCSSRegionResolver.sheet(region: .detail,
                                      dark: colorScheme == .dark)
    }
    private var detailContext: ReaderCSSContext {
        ReaderCSSContext(
            text: detail.name, count: detail.unreadCount,
            dark: colorScheme == .dark,
            width: Double(UIScreen.main.bounds.width),
            height: Double(UIScreen.main.bounds.height),
            extra: ["name": detail.name, "author": detail.author,
                    "kind": detail.kind])
    }
    private var detailOverallStyle: ReaderCSSStyle {
        // part=body 只取页级规则（body/*），不混入 .title 等部分。
        detailSheet.resolve(part: "body", context: detailContext,
                            baseFontSize: 16)
    }
    private func detailPart(_ part: String) -> ReaderCSSStyle {
        detailSheet.resolve(part: part, context: detailContext,
                            baseFontSize: 16)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            CoverImage(url: session.client?.coverURL(for: detail), name: detail.name)
                .frame(width: 112, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                    coverFrame = $0
                    CoverFrameRegistry.shared.register(key: detail.bookUrl, frame: $0, cornerRadius: 8)
                }
                // 1.9.142：点封面与点「继续阅读」按钮同一打开动作。
                .onTapGesture { openReader() }
            VStack(alignment: .leading, spacing: 8) {
                Text(detailPart("title").contentText ?? detail.name)
                    .font(ReaderCSSRegionValues(style: detailPart("title"), baseFontSize: 20).font ?? .title3.weight(.semibold))
                    .foregroundStyle(detailPart("title").swiftUIColor("color")
                                     ?? detailOverallStyle.swiftUIColor("color")
                                     ?? .primary)
                    .lineLimit(2)
                Text(detailPart("author").contentText ?? detail.author)
                    .font(ReaderCSSRegionValues(style: detailPart("author"), baseFontSize: 15).font ?? .subheadline)
                    .foregroundStyle(detailPart("author").swiftUIColor("color")
                                     ?? .secondary)
                if detail.totalChapterNum > 0 {
                    Text("共 \(detail.totalChapterNum) 章").font(.caption).foregroundStyle(.secondary)
                }
                if detail.durChapterTime > 0 {
                    HStack(spacing: 8) {
                        ReadingProgressBar(value: detail.progressFraction).frame(width: 100)
                        Text("已读 \(Int(detail.progressFraction * 100))%").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("分类：\(detail.kind.isEmpty ? "未分类" : detail.kind)").font(.caption2).foregroundStyle(.secondary)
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
            Text(detailPart("intro").contentText ?? detail.intro)
                .font(ReaderCSSRegionValues(style: detailPart("intro"), baseFontSize: 16).font ?? .callout)
                .lineLimit(ReaderCSSRegionValues(style: detailPart("intro"), baseFontSize: 16).lineLimit)
                .lineSpacing(ReaderCSSRegionValues(style: detailPart("intro"), baseFontSize: 16).lineSpacing ?? 3)
                .foregroundStyle(detailPart("intro").swiftUIColor("color")
                                 ?? .primary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                openReader()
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
                    title: detail.name,
                    key: detail.bookUrl,
                    sourceFrame: coverFrame,
                    coverImage: zoomImage,
                    cornerRadius: 8
                ) {
                    ReaderView(book: detail)
                }
            }
            // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
            .transaction { $0.disablesAnimations = true }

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

    /// PF-16：groups() 与 bookshelf() 并行；命中书架快照时零请求打开。
    /// 快照就是书架页每次 load() 后写的同一份（ShelfSnapshotCache，
    /// key 与 BookshelfView 一致）；reparseTOC 后数据变了，强制走网络。
    /// 失效策略：快照无时间戳，时效以书架页上次 load() 为准；详情页
    /// 内的编辑/分组/加书架都直接更新本地 detail，不依赖快照刷新。
    private func load(useCache: Bool = true) async {
        guard let client = session.client else { return }
        if useCache, !session.localMode, let snapshot = shelfSnapshot() {
            groups = snapshot.groups
            if let existing = snapshot.books.first(where: { $0.bookUrl == detail.bookUrl }) {
                detail = existing
                inShelf = true
            }
        } else {
            async let groupList = client.groups()
            // 按 bookUrl 只查这一本（新端点 getBookByUrl），不用拉全量书架。
            // 老后端没有这个端点会返回 404：回退到全量 bookshelf() 再过滤；
            // 其他失败（断网等）不再全量拉取，inShelf 保持 false。
            async let single = client.bookByUrl(detail.bookUrl)
            groups = (try? await groupList) ?? []
            do {
                detail = try await single
                inShelf = true
            } catch let error as APIError where error.isNotFound {
                if let shelfBooks = try? await client.bookshelf(),
                   let existing = shelfBooks.first(where: { $0.bookUrl == detail.bookUrl }) {
                    detail = existing
                    inShelf = true
                }
            } catch {
                // 单本查询失败：保持 inShelf = false，不再全量拉取。
            }
        }
        if detail.totalChapterNum == 0, !detail.origin.isEmpty,
           !detail.isLocalUpload {
            // 详情只补全 APP 本地已导入书源的 info；不从后端拉书源，
            // 只补空字段，书架已有信息（书籍信息）不被覆盖。
            if let source = OfflineSourceStore.shared.sources
                .first(where: { $0.bookSourceUrl == detail.origin }),
               let runtime = try? await OfflineSourceStore.shared
                .runtime(for: source),
               let info = try? await runtime.info(detail.bookUrl),
               let dict = info as? [String: Any] {
                func text(_ keys: [String]) -> String {
                    for key in keys {
                        if let value = dict[key] as? String,
                           !value.isEmpty { return value }
                    }
                    return ""
                }
                if detail.author.isEmpty {
                    detail.author = text(["author", "authorName"])
                }
                if detail.intro.isEmpty {
                    detail.intro = text(["intro", "desc", "description"])
                }
                if detail.kind.isEmpty {
                    detail.kind = text(["kind", "category", "class"])
                }
                if detail.coverUrl.isEmpty {
                    detail.coverUrl = OfflineSourceStore.shared.resolve(
                        text(["coverUrl", "cover", "img"]),
                        base: source.bookSourceUrl)
                }
                if detail.tocUrl.isEmpty {
                    detail.tocUrl = OfflineSourceStore.shared.resolve(
                        text(["tocUrl", "toc"]), base: source.bookSourceUrl)
                }
                if detail.latestChapterTitle.isEmpty {
                    detail.latestChapterTitle = text(
                        ["lastChapter", "latestChapter",
                         "latestChapterTitle", "lastChapterName"])
                }
                if let total = dict["totalChapterNum"] as? NSNumber {
                    detail.totalChapterNum = total.intValue
                }
            }
        }
        // 目录区数据（detailChapter/directoryVolume 真宿主）：
        // 拉不到就保持空、目录区不显示，不报错打扰详情页。
        if directoryChapters.isEmpty {
            if detail.isLocalUpload {
                directoryChapters = (try? await client.chapters(book: detail)) ?? []
            } else {
                // 网络书的目录与阅读器同源：都经本地书源，Cay 走原生引擎。
                let provider = BackendReaderDataProvider(book: detail, client: client)
                directoryChapters = (try? await provider.chapters()) ?? []
            }
        }
    }

    private func shelfSnapshot() -> (books: [Book], groups: [BookGroup])? {
        let key = (session.client?.baseURL.absoluteString ?? "local") + "|" + session.username
        return ShelfSnapshotCache.load(key: key)
    }

    private func addToShelf() async {
        guard let client = session.client else { return }
        busy = true
        do {
            detail = try await client.saveBook(detail)
            inShelf = true
            // 自动分组：新书按规则归组（只对未分组的新书；手动移组不受影响）。
            if detail.group == 0 {
                let store = ShelfGroupRuleStore.shared
                let scope = ShelfBridge.orderScope(session: session)
                if let name = store.targetGroupName(for: detail.ruleSubject,
                                                    groups: groups.map(\.groupName), scope: scope),
                   let target = groups.first(where: { $0.groupName == name }) {
                    try? await client.saveBookGroupId(bookUrl: detail.bookUrl, groupId: target.groupId)
                    detail.group = target.groupId
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
        busy = false
    }

    private func changeGroup(_ groupId: Int) async {
        guard let client = session.client else { return }
        do {
            try await client.saveBookGroupId(bookUrl: detail.bookUrl, groupId: groupId)
            // 手动移组：记下来，自动分组以后不再动这本书。
            ShelfGroupRuleStore.shared.markManual(
                bookUrl: detail.bookUrl, scope: ShelfBridge.orderScope(session: session))
            detail.group = groupId
        } catch {
            self.error = error.localizedDescription
        }
    }
}


private struct ExportFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
