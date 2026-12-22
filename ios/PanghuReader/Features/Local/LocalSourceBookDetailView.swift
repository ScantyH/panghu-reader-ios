import SwiftUI
import UIKit

/// 本地模式下「书源网络书」的详情页：从书架 / 书籍与分组点进来。
struct LocalSourceBookDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var shelf = LocalSourceShelf.shared
    @ObservedObject private var moduleStore = SourceModuleStore.shared
    @State private var book: LocalSourceBook
    @State private var showReader = false
    @State private var showDelete = false
    @State private var message: String?
    /// 1.9.92：封面放大从点按的封面起跳——封面屏幕坐标 + 内存缓存封面图，
    /// 与书架/详情页同一套（见 BookOpeningView）。
    @State private var coverFrame: CGRect?
    @State private var zoomImage: UIImage?
    /// PF-15：本机缓存章节数，只在出现/缓存变化时刷新一次，不再每次 body 求值全量扫盘。
    @State private var cachedChapters = 0
    /// 五期模块：详情板块（静态+脚本生成）与模块页面导航。
    @State private var moduleSections: [ResolvedSourceModuleSection] = []
    @State private var openedModulePage: SourceModulePageRef?

    init(book: LocalSourceBook) {
        _book = State(initialValue: book)
    }

    private var coverURL: URL? { LocalSourceShelf.shared.coverURL(for: book) }

    private var progress: Double {
        guard book.chapterCount > 0 else { return 0 }
        return min(1, Double(book.progressIndex + 1) / Double(book.chapterCount))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                actions
                if !book.intro.isEmpty { introCard }
                infoCard
                moduleEntries
                ForEach(moduleSections) { resolved in
                    SourceModuleSectionCard(resolved: resolved, book: book.searchBook)
                }
            }
            .padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(book.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        refreshInfo()
                    } label: {
                        Label("刷新书籍信息", systemImage: "arrow.clockwise")
                    }
                    Menu("移到分组") {
                        Button("未分组") { move(to: nil) }
                        ForEach(library.groups, id: \.self) { group in
                            Button(group) { move(to: group) }
                        }
                    }
                    Divider()
                    Button(role: .destructive) {
                        showDelete = true
                    } label: {
                        Label("从书架移除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("从书架移除《\(book.name)》？", isPresented: $showDelete, titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                shelf.remove(book)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只从书架移除，已缓存的章节会保留在「章节缓存」里。")
        }
        .fullScreenCover(isPresented: $showReader) {
            BookOpeningView(
                coverURL: coverURL, title: book.name, key: book.bookUrl,
                sourceFrame: coverFrame, coverImage: zoomImage, cornerRadius: 8
            ) {
                if book.mediaType != 0 {
                    LocalMediaBrowserView(book: book.searchBook)
                } else {
                    AdaptiveLocalReader(localBook: book.searchBook)
                }
            }
        }
        // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
        .transaction { $0.disablesAnimations = true }
        .onAppear { refresh() }
        .onChange(of: shelf.books) { _, _ in refresh() }
        .task(id: moduleTaskID) { await loadModuleSections() }
        .navigationDestination(for: SourceModulePageRef.self) { ref in
            SourceModulePageView(ref: ref)
        }
        .navigationDestination(item: $openedModulePage) { ref in
            SourceModulePageView(ref: ref)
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

    /// 1.9.142：封面放大打开——点封面/点按钮同一条路。
    private func openReader() {
        zoomImage = coverURL.flatMap { CoverCache.shared.cached($0) }
        CoverZoomOverlay.shared.open(CoverZoomRequest(
            key: book.bookUrl, title: book.name, coverURL: coverURL,
            image: zoomImage, sourceFrame: coverFrame, cornerRadius: 8
        )) { showReader = true }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            CoverImage(url: coverURL, name: book.name)
                .frame(width: 112, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                    coverFrame = $0
                    CoverFrameRegistry.shared.register(key: book.bookUrl, frame: $0, cornerRadius: 8)
                }
                // 1.9.142：点封面与点「继续阅读」按钮同一打开动作。
                .onTapGesture { openReader() }

            VStack(alignment: .leading, spacing: 8) {
                Text(book.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                Text(book.author.isEmpty ? book.sourceName : book.author)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("来源：\(book.sourceName)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if book.chapterCount > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("已读 \(book.progressIndex + 1) / \(book.chapterCount) 章")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ReadingProgressBar(value: progress)
                    }
                    .padding(.top, 4)
                } else {
                    Text("章节数会在第一次打开后自动补全")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                openReader()
            } label: {
                Label(book.progressIndex > 0 ? "继续阅读" : "开始阅读", systemImage: "book")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(.primary)

            Menu {
                Button("未分组") { move(to: nil) }
                ForEach(library.groups, id: \.self) { group in
                    Button(group) { move(to: group) }
                }
            } label: {
                Image(systemName: "folder")
                    .font(.headline)
                    .frame(width: 46, height: 46)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移到分组")
        }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("简介").font(.headline)
            Text(displayIntro)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var displayIntro: String {
        var text = book.intro
        if text.hasPrefix("@html:") { text = String(text.dropFirst(6)) }
        text = text.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            row("分组", book.groupName)
            Divider().padding(.leading, 16)
            row("分类", book.kind.isEmpty ? "—" : book.kind)
            Divider().padding(.leading, 16)
            row("章节", book.chapterCount > 0 ? "\(book.chapterCount) 章" : "未知")
            Divider().padding(.leading, 16)
            row("本机缓存", "\(cachedChapters) 章")
            Divider().padding(.leading, 16)
            row("最新章", book.lastChapter.isEmpty ? "—" : book.lastChapter)
        }
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline).lineLimit(1)
        }
        .padding(.vertical, 12)
    }

    /// 模块启停/排序/编辑后板块跟着变：task id 带上适用模块的身份与 revision。
    private var moduleTaskID: String {
        let applicable = moduleStore.applicableModules(sourceID: book.sourceID)
        return book.bookUrl + "|" + applicable
            .map { "\($0.scopeKey)#\($0.revision)" }.joined(separator: ",")
    }

    @ViewBuilder
    private var moduleEntries: some View {
        let modules = moduleStore.applicableModules(sourceID: book.sourceID)
        let pages: [(module: SourceModule, page: SourceModulePage)] = modules.flatMap {
            module in module.pages.map { (module: module, page: $0) }
        }
        let actions: [(module: SourceModule, action: SourceModuleAction)] = modules.flatMap {
            module in module.actions.map { (module: module, action: $0) }
        }
        if !pages.isEmpty || !actions.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("模块").font(.headline)
                if !pages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Array(pages.enumerated()), id: \.offset) { _, entry in
                                NavigationLink(value: SourceModulePageRef(
                                    moduleID: entry.module.id,
                                    pageID: entry.page.id,
                                    book: book.searchBook
                                )) {
                                    Label(entry.page.title,
                                          systemImage: entry.page.icon.isEmpty
                                            ? "doc.text" : entry.page.icon)
                                        .font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 9)
                                        .background(
                                            Color(uiColor: .secondarySystemGroupedBackground),
                                            in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                if !actions.isEmpty {
                    SourceModuleActionsBar(entries: actions, book: book.searchBook) { outcome in
                        if let page = outcome.openedPage { openedModulePage = page }
                        if let text = outcome.message { message = text }
                        if outcome.refresh {
                            refresh()
                            Task { await loadModuleSections() }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func loadModuleSections() async {
        moduleSections = await SourceModuleEngine.detailSections(
            sourceID: book.sourceID, book: book.searchBook)
    }

    private func refreshInfo() {
        Task {
            guard let source = OfflineSourceStore.shared.sources.first(where: { $0.id == book.sourceID }),
                  let runtime = try? await OfflineSourceStore.shared.runtime(for: source),
                  let info = try? await runtime.info(book.bookUrl),
                  let rawDict = info as? [String: Any] else {
                message = "书源没有返回书籍信息"
                return
            }
            // 五期模块：detail 后处理（部分字段合并，空串/null 清除；失败回退原信息）。
            let dict = await SourceModuleEngine.transformDetail(
                info: rawDict, sourceID: book.sourceID, book: book.searchBook)
            func text(_ keys: [String]) -> String {
                for key in keys {
                    if let value = dict[key] as? String, !value.isEmpty { return value }
                }
                return ""
            }
            LocalSourceShelf.shared.updateInfo(
                bookUrl: book.bookUrl,
                name: text(["name", "bookName"]),
                author: text(["author"]),
                intro: text(["intro", "desc"]),
                kind: text(["kind", "category"]),
                coverUrl: text(["coverUrl", "cover"]),
                lastChapter: text(["lastChapter", "latestChapterTitle"])
            )
            refresh()
            await loadModuleSections()
            message = SourceModuleStore.shared.lastTransformError ?? "已刷新书籍信息"
        }
    }

    private func move(to group: String?) {
        shelf.setGroup(group, for: book)
        // 手动移组：记下来，自动分组以后不再动这本书。
        ShelfGroupRuleStore.shared.markManual(bookUrl: book.bookUrl, scope: "local")
        refresh()
        message = "已移到「\(group ?? "未分组")」"
    }

    private func refresh() {
        if let updated = shelf.book(byUrl: book.bookUrl) {
            book = updated
        }
        cachedChapters = ReaderCache.chapterCounts()[book.bookUrl] ?? 0
    }
}
