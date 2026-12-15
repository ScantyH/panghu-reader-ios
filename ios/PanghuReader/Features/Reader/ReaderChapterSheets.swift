import SwiftUI
import UIKit

// MARK: - 阅读器附属面板（自 ReaderView 拆出）
//
// 目录 / 正文查找 / 换源 / 段落图卡列表 / 竖排标签样式：
// 只收值与回调，不持有阅读器状态；调用点在 ReaderView 与
// ReaderSheets，签名与拆分前一致。

// 1.9.141：原 private，拆阅读器后 ReaderSheets/ReaderChromeViews 跨文件引用，放宽为 internal。
struct ChapterListView: View {
    let chapters: [Chapter]
    let current: Int
    /// 1.9.135（面板统一）：当前阅读背景的调色板，面板底色 sheetFill 用，
    /// 与外观/设置面板同一口径，随阅读主题自适应。
    let palette: ReaderPalette
    /// CT-B05：目录页下拉刷新回调（由阅读器接 refreshTOCUserInitiated）。
    let onRefresh: (() async -> Void)?
    let select: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var jump: Double = 0
    /// 菜单落位：正倒序（持久化；只改显示序，选章仍传原始 index）。
    @AppStorage("reader.toc.reversed") private var reversed = ReaderSettingsDefaults.tocReversed
    /// 已折叠的分卷（卷行 chapter.index 集合），默认全展开。
    @State private var collapsedVolumes: Set<Int> = []
    /// PF-34：目录搜索索引。filteredChapters 是按 query 缓存的结果，
    /// 只在 query/章节变化时重算，不再每次 body 求值全量过滤；
    /// titleCharIndex 是标题字符倒排索引（每章标题的不同字符 →
    /// 含该字符的章），搜索时取查询串里最稀有字符的桶做候选集再过滤，
    /// 与全量 contains 语义完全一致（命中必然含查询串的每个字符）。
    @State private var filteredChapters: [Chapter]?
    @State private var titleCharIndex: [Character: [Chapter]] = [:]

    private var filtered: [Chapter] { filteredChapters ?? chapters }
    private var hasVolumes: Bool { chapters.contains(where: \.isVolume) }

    /// 章 → 所属卷名（卷行之后、下一卷之前的章归该卷；卷前章为 nil）。
    private var volumeTitleByIndex: [Int: String] {
        var result: [Int: String] = [:]
        var currentVolume: String?
        for chapter in chapters {
            if chapter.isVolume {
                currentVolume = chapter.title
                result[chapter.index] = chapter.title
            } else if let currentVolume {
                result[chapter.index] = currentVolume
            }
        }
        return result
    }

    /// 搜索：标题命中 / 所属卷名命中（整卷章都出）/ 章序命中
    ///（纯数字或「第N章」按原始序号 index+1 匹配）。卷名与章序命中
    /// 不在标题倒排索引里，单独扫卷行与数字解析后并入。
    private func filterChapters(_ query: String, index: [Character: [Chapter]]) -> [Chapter] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return chapters }
        var matched = Set<Int>()
        var candidates: [Chapter]?
        for ch in Set(key) {
            guard let bucket = index[ch] else { candidates = []; break }
            if candidates == nil || bucket.count < candidates!.count { candidates = bucket }
        }
        for chapter in (candidates ?? chapters)
        where chapter.title.lowercased().contains(key) {
            matched.insert(chapter.index)
        }
        // 卷名搜索：卷名命中则该卷全部章（含卷行）都出。
        let volumeTitles = volumeTitleByIndex
        for chapter in chapters where chapter.isVolume
            && chapter.title.lowercased().contains(key) {
            for member in chapters where volumeTitles[member.index] == chapter.title {
                matched.insert(member.index)
            }
        }
        // 章序搜索：提取数字（「128」「第128章」），按原始序号匹配。
        let digits = key.filter(\.isNumber)
        if !digits.isEmpty, digits.count == key.count || key.hasPrefix("第"),
           let number = Int(digits), number >= 1 {
            if let chapter = chapters.first(where: { $0.index + 1 == number }) {
                matched.insert(chapter.index)
            }
        }
        return chapters.filter { matched.contains($0.index) }
    }

    private var targetIndex: Int {
        guard chapters.count > 1 else { return 0 }
        return min(chapters.count - 1, max(0, Int((jump * Double(chapters.count - 1)).rounded())))
    }

    /// 显示行：分卷头（含卷内章数/折叠态）或章节行。倒序时卷序与
    /// 卷内章序都反过来，行内 chapter.index 始终是原始序号。
    private enum Row: Identifiable {
        case volume(Chapter, count: Int, collapsed: Bool, containsCurrent: Bool)
        case chapter(Chapter)
        var id: String {
            switch self {
            case .volume(let chapter, _, _, _): return "v-\(chapter.index)"
            case .chapter(let chapter): return "c-\(chapter.index)"
            }
        }
    }

    private var rows: [Row] {
        // 先按原始序分组：(卷行?, [章])；卷前章归无卷组。
        var groups: [(volume: Chapter?, chapters: [Chapter])] = []
        for chapter in filtered {
            if chapter.isVolume {
                groups.append((chapter, []))
            } else if groups.isEmpty {
                groups.append((nil, [chapter]))
            } else {
                groups[groups.count - 1].chapters.append(chapter)
            }
        }
        // 搜索时只剩章行、无卷行：直接平铺，不硬造卷头。
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        var result: [Row] = []
        let orderedGroups = reversed ? Array(groups.reversed()) : groups
        for group in orderedGroups {
            let orderedChapters = reversed ? Array(group.chapters.reversed()) : group.chapters
            if let volume = group.volume {
                let collapsed = !searching && collapsedVolumes.contains(volume.index)
                result.append(.volume(
                    volume, count: group.chapters.count, collapsed: collapsed,
                    containsCurrent: group.chapters.contains(where: { $0.index == current })))
                if !collapsed {
                    result += orderedChapters.map(Row.chapter)
                }
            } else {
                result += orderedChapters.map(Row.chapter)
            }
        }
        return result
    }

    var body: some View {
        // 六期布局容器 readerDirectory：有自定义文档时插槽放原生目录，
        // 无文档回退原生逐字不变；解析失败回退不白屏。
        LayoutAreaHost(
            area: .readerDirectory,
            slots: [LayoutSlot("directory") { nativeBody }],
            nightOverride: palette.isDark
        ) { nativeBody }
    }

    private var nativeBody: some View {
        // 1.9.144 A：目录进 scaffold 同皮——自绘标题栏（标题+accent
        // 胶囊完成）、sheetFill 实底撤玻璃、自绘搜索胶囊、进度区进
        // artFill 卡、行 palette 色、当前章卡片式高亮（不再通栏色块）。
        // 菜单落位：工具栏加正倒序/分卷展开收起/当前章定位，皮不变。
        VStack(spacing: 14) {
            ZStack {
                Text("目录 · \(chapters.count) 章")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.text)
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Text("完成")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.onAccent)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(palette.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 18)
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(palette.secondaryText)
                    TextField("搜索章节 / 卷名 / 章序", text: $query)
                        .foregroundStyle(palette.text)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(palette.secondaryText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(palette.artFill, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        palette.text.opacity(palette.isDark ? 0.14 : 0.08), lineWidth: 1
                    )
                }
                toolbarButton(
                    icon: reversed ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle",
                    label: reversed ? "倒序" : "正序"
                ) { reversed.toggle() }
            }
            if hasVolumes {
                HStack(spacing: 8) {
                    toolbarButton(icon: "rectangle.expand.vertical", label: "全部展开") {
                        collapsedVolumes = []
                    }
                    toolbarButton(icon: "rectangle.compress.vertical", label: "全部收起") {
                        collapsedVolumes = Set(chapters.filter(\.isVolume).map(\.index))
                    }
                    Spacer()
                    Text(reversed ? "倒序显示，选章仍按原序号" : "正序显示")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
            }
            jumpHeader
            ScrollViewReader { proxy in
                Group {
                    if chapters.isEmpty {
                        emptyState(
                            icon: "list.bullet.rectangle",
                            title: "目录为空",
                            message: "下拉刷新目录，或稍后再试。")
                    } else if filtered.isEmpty {
                        emptyState(
                            icon: "text.magnifyingglass",
                            title: "没有匹配的章节",
                            message: "换个关键词，或按卷名/章序搜（如 128）。",
                            actionTitle: "清除搜索") { query = "" }
                    } else {
                        List(rows) { row in
                            rowView(row)
                                .listRowBackground(Color.clear)
                                .listRowSeparatorTint(palette.text.opacity(0.08))
                                .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .refreshable {
                            if let onRefresh { await onRefresh() }
                        }
                    }
                }
                .onAppear {
                    locateCurrent(proxy: proxy)
                }
                .onChange(of: reversed) { _, _ in
                    locateCurrent(proxy: proxy)
                }
                .overlay(alignment: .bottomTrailing) {
                    Button {
                        locateCurrent(proxy: proxy)
                    } label: {
                        Label("定位当前章", systemImage: "scope")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.onAccent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(palette.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                    .padding(.bottom, 8)
                }
            }
            .task(id: chapters) {
                var index: [Character: [Chapter]] = [:]
                for chapter in chapters {
                    for ch in Set(chapter.title.lowercased()) {
                        index[ch, default: []].append(chapter)
                    }
                }
                titleCharIndex = index
                filteredChapters = filterChapters(query, index: index)
            }
            .task(id: query) {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                filteredChapters = filterChapters(query, index: titleCharIndex)
            }
        }
        .padding(.horizontal, 18)
        .background { palette.sheetFill.ignoresSafeArea() }
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .onAppear {
            jump = chapters.count > 1 ? Double(current) / Double(chapters.count - 1) : 0
        }
    }

    /// 当前章定位：先展开它所在的分卷（折叠时行不存在滚不到），再滚动。
    private func locateCurrent(proxy: ScrollViewProxy) {
        var volumeIndex: Int?
        for chapter in chapters {
            if chapter.isVolume { volumeIndex = chapter.index }
            if chapter.index == current { break }
        }
        if let volumeIndex {
            collapsedVolumes.remove(volumeIndex)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            proxy.scrollTo("c-\(current)", anchor: .center)
        }
    }

    private func toolbarButton(icon: String, label: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(palette.artFill, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        palette.text.opacity(palette.isDark ? 0.14 : 0.08), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private func emptyState(icon: String, title: String, message: String,
                            actionTitle: String? = nil,
                            action: (() -> Void)? = nil) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(palette.secondaryText)
            Text(title)
                .font(.headline)
                .foregroundStyle(palette.text)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        switch row {
        case .volume(let volume, let count, let collapsed, let containsCurrent):
            LayoutAreaHost(
                area: .readerVolume,
                slots: [
                    LayoutSlot("row") { volumeRow(volume, count: count, collapsed: collapsed, containsCurrent: containsCurrent) },
                    LayoutSlot("title") { Text(volume.title) },
                ],
                nightOverride: palette.isDark
            ) { volumeRow(volume, count: count, collapsed: collapsed, containsCurrent: containsCurrent) }
        case .chapter(let chapter):
            LayoutAreaHost(
                area: .readerChapter,
                slots: [
                    LayoutSlot("row") { chapterRow(chapter) },
                    LayoutSlot("title") { Text(chapter.title) },
                    LayoutSlot.empty("download"),
                ],
                nightOverride: palette.isDark
            ) { chapterRow(chapter) }
        }
    }

    private func volumeRow(_ volume: Chapter, count: Int, collapsed: Bool, containsCurrent: Bool) -> some View {
            Button {
                if collapsed {
                    collapsedVolumes.remove(volume.index)
                } else {
                    collapsedVolumes.insert(volume.index)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    Text(volume.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                    Spacer()
                    if containsCurrent {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    Text("\(count) 章")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(palette.artFill,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id("v-\(volume.index)")
    }

    private func chapterRow(_ chapter: Chapter) -> some View {
            Button {
                select(chapter.index)
            } label: {
                HStack {
                    Text(chapter.title)
                        .font(.subheadline)
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                    Spacer()
                    if chapter.index == current {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    chapter.index == current
                        ? palette.accent.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id("c-\(chapter.index)")
    }

    private var jumpHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("阅读进度").font(.caption).foregroundStyle(palette.secondaryText)
                Spacer()
                Text("第 \(targetIndex + 1) 章").font(.caption).foregroundStyle(palette.secondaryText)
            }
            Slider(value: $jump, in: 0...1) { editing in
                if !editing {
                    select(targetIndex)
                }
            }
            .tint(palette.accent)
        }
        // 1.9.144 A：进度区进 artFill 卡；滑杆水平 inset 28，
        // iOS 26 大拇指左缘不再被切（1.9.143 真机仍切，加大）。
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .background(palette.artFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(palette.text.opacity(palette.isDark ? 0.14 : 0.08), lineWidth: 1)
        }
    }
}

// ReaderChromeViews 共用，放宽为 internal（1.9.142 编译修）
extension LabelStyle where Self == VerticalLabelStyle {
    static var vstack: VerticalLabelStyle { VerticalLabelStyle() }
}

struct VerticalLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 4) {
            configuration.icon.font(.system(size: 20, weight: .medium))
            configuration.title.font(.system(size: 11.5, weight: .medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// 1.9.141：原 private，拆阅读器后 ReaderSheets/ReaderChromeViews 跨文件引用，放宽为 internal。
struct ReaderSearchSheet: View {
    let paragraphs: [String]
    /// 1.9.144 A：与目录/外观/设置同皮。
    let palette: ReaderPalette
    let select: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// PF-34：章内搜索增量索引。lowercasedParagraphs 是段落小写副本，
    /// 只在 paragraphs 变化时重建一次，不再每击键逐段做大小写不敏感
    /// 匹配；matches 按 query 缓存并 150ms 防抖重算。
    @State private var matches: [Match] = []
    @State private var lowercasedParagraphs: [String] = []

    private struct Match: Identifiable {
        let index: Int
        let text: String
        var id: Int { index }
    }

    private func refreshMatches(query: String) {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { matches = []; return }
        matches = Array(lowercasedParagraphs.enumerated().compactMap { index, text -> Match? in
            guard text.contains(key) else { return nil }
            return Match(index: index, text: paragraphs[index])
        }.prefix(100))
    }

    var body: some View {
        NavigationStack {
            Group {
                if query.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: "正文查找", message: "输入关键词，匹配当前章节的段落。")
                } else if matches.isEmpty {
                    EmptyStateView(icon: "text.magnifyingglass", title: "没有匹配", message: "换个关键词试试。")
                } else {
                    List(matches) { match in
                        Button {
                            select(match.index)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(match.text)
                                    .font(.subheadline)
                                    .lineLimit(2)
                                    .foregroundStyle(palette.text)
                                Text("第 \(match.index + 1) 段")
                                    .font(.caption2)
                                    .foregroundStyle(palette.secondaryText)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("正文查找")
            .navigationBarTitleDisplayMode(.inline)
            .background { palette.sheetFill.ignoresSafeArea() }
            .tint(palette.accent)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索本章内容")
            .task(id: paragraphs) {
                lowercasedParagraphs = paragraphs.map { $0.lowercased() }
                refreshMatches(query: query)
            }
            .task(id: query) {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                refreshMatches(query: query)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// 1.9.141：原 private，拆阅读器后 ReaderSheets/ReaderChromeViews 跨文件引用，放宽为 internal。
struct SourceSwitchSheet: View {
    let candidates: [SwitchCandidate]
    let loading: Bool
    /// 1.9.144 A：与目录/外观/设置同皮。
    let palette: ReaderPalette
    let onSelect: (SwitchCandidate) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView()
                } else if candidates.isEmpty {
                    EmptyStateView(icon: "arrow.left.arrow.right", title: "没有找到其它来源",
                                   message: "其它书源里没有搜到同名书。")
                } else {
                    List(candidates) { candidate in
                        Button {
                            onSelect(candidate)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(candidate.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(palette.text)
                                Text(candidate.originName)
                                    .font(.caption2)
                                    .foregroundStyle(palette.secondaryText)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("换源")
            .navigationBarTitleDisplayMode(.inline)
            .background { palette.sheetFill.ignoresSafeArea() }
            .tint(palette.accent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

/// 段落图卡列表（独立 struct）：从正文大表达式里摘出来，
/// 避免编译器对 content 整体类型检查超时。
struct ParagraphCardList: View {
    let cards: [DpCard]
    let theme: ReaderTheme
    let provider: (any ReaderDataProvider)?
    let tint: Color
    let palette: ReaderPalette
    let revealed: Bool
    let onRetry: () -> Void

    var body: some View {
        ForEach(cards) { card in
            DpCardView(card: card, theme: theme, provider: provider,
                       tint: tint, palette: palette, onRetry: onRetry)
                .opacity(revealed ? 1 : 0)
                .scaleEffect(revealed ? 1 : 0.98)
                .animation(.easeOut(duration: 0.25), value: revealed)
        }
    }
}


