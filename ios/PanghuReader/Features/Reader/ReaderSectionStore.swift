import SwiftUI
import UIKit

// MARK: - 二期 无缝接章·滚动：多章驻留模型 + 复合坐标
//
// 照孤岛 reader.seamless / reader.keepReadSections 的开关语义与可见行为
// 仿制（内部驻留/淘汰策略文档未明示，自定）：滚动模式同一流里章节首尾
// 相接、已读章保留回看。内部实现要点：
// - 不合并多章文本：每 section 仍是独立一章，排版产物 key 原样命中，
//   分页缓存版本不动（现 v20）。
// - 坐标系升级为 ChapterAnchor（章+段+段内字偏移），ScrollView id、
//   偏移偏好、气泡回调全部带章号，跨章不撞 key。
// - section 视图/段行全部独立 struct，ReaderView body 只做 ForEach 组装，
//   防类型嵌套栈溢出复发（1.9.140 根因）。

/// 复合锚点：章 + 段 + 段内字偏移（进度/书签/段评/TTS/搜索共用）。
/// charOffset 单位定版：段内 UTF-16 偏移（与排版 body/page.start
/// 同系）；进度 position 是字素数口径，存取边界互转并钳到段长。
struct ChapterAnchor: Hashable {
    var chapter: Int
    var paragraph: Int
    var charOffset: Int = 0
    /// 四级锚点第四级：保存时所在页（0 起，-1=未知）与总页数。
    /// 恢复以段+段内偏移找页为准（评论卡入流改变分页时页号
    /// 会漂，段锚点不漂）；页/总页数作章末哨兵距末定位与核对。
    var page: Int = -1
    var pageCount: Int = 0

    /// ScrollView 定位 id（段行）。
    var id: String { "sec-\(chapter)-p-\(paragraph)" }
    static func titleID(chapter: Int) -> String { "sec-\(chapter)-title" }
    static func endID(chapter: Int) -> String { "sec-\(chapter)-end" }

    static func < (lhs: ChapterAnchor, rhs: ChapterAnchor) -> Bool {
        if lhs.chapter != rhs.chapter { return lhs.chapter < rhs.chapter }
        if lhs.paragraph != rhs.paragraph { return lhs.paragraph < rhs.paragraph }
        return lhs.charOffset < rhs.charOffset
    }
}

/// 章作用域落点意图（唯一落点轨，问题4）：下一章落第一
/// 页、往回翻落本章说最后一页、续读落锚点页。整章包
/// 定型分页后 syncCurlPage 落点并一次性消费，用户手动
/// 翻页/滚动也清除；评论回填重排按页首锚点对齐不跳页，
/// 不再靠意图重演/wantsLastPage 双轨。
struct ReaderLandingIntent: Equatable {
    enum Kind: Equatable {
        case first
        case last
        case anchor(ChapterAnchor)
    }
    var chapter: Int
    var kind: Kind
}

enum ReaderSectionState: Equatable {
    case loading
    case ready
    case failed(String)
}

/// 一章驻留段的材料快照。当前章渲染时由 ReaderView 用 live 态覆盖，
/// 其余章用这里的快照（ChapterPack 种子 + 后台回填）。
struct ReaderSection: Identifiable {
    var chapterIndex: Int
    var title: String
    var paragraphs: [String] = []
    var markers: [DpMarker] = []
    var cards: [DpCard] = []
    var discussions: [ParagraphDiscussion] = []
    var discussionsComplete: Bool = false
    var failedParagraphs: [Int] = []
    /// 作者说组材料随 section 驻留（与 bundle 同一份，不再只靠
    /// ReaderView bundle 单一真相）；后端无接口恒空。
    var authorNote: AuthorNote?
    var authorNoteComments: [DpComment] = []
    var state: ReaderSectionState = .loading

    var id: Int { chapterIndex }
    var charCount: Int { paragraphs.reduce(0) { $0 + ($1 as NSString).length } }
    var sortedMarkers: [DpMarker] { DpMarker.normalized(markers) }

    /// 本章评论材料 bundle 视图（单一真相的读出口）。
    var bundle: ChapterCommentBundle {
        ChapterCommentBundle(
            chapter: chapterIndex, markers: markers, cards: cards,
            discussions: discussions,
            discussionsComplete: discussionsComplete,
            failedParagraphs: failedParagraphs,
            authorNote: authorNote,
            authorNoteComments: authorNoteComments)
    }

    /// bundle 只增不减写回 section。
    mutating func applyBundle(_ bundle: ChapterCommentBundle) {
        var merged = self.bundle
        merged.merge(bundle)
        markers = merged.markers
        cards = merged.cards
        discussions = merged.discussions
        discussionsComplete = merged.discussionsComplete
        failedParagraphs = merged.failedParagraphs
        authorNote = merged.authorNote
        authorNoteComments = merged.authorNoteComments
    }
}

/// 评论材料单一 bundle 真相：正文之外的四组材料只用这一份表达。
/// markers=段评气泡组入参（关气泡开热评/本章说时仍需其段号/url
/// 做热评最小入参，但 cards/气泡展示数据不进 bundle 展示路）；
/// discussions 同时供神评组与本章说组，top3Items 为本章说独立组
/// 派生（不另存一份）；authorNote* 为作者说组（后端无接口恒空）。
struct ChapterCommentBundle {
    var chapter: Int
    var markers: [DpMarker] = []
    var cards: [DpCard] = []
    var discussions: [ParagraphDiscussion] = []
    var discussionsComplete = false
    var failedParagraphs: [Int] = []
    var authorNote: AuthorNote?
    var authorNoteComments: [DpComment] = []

    /// 本章说独立组：拍平全部 discussions 按 agree 倒序取前 3，
    /// 与 ChapterCommentsSection / ReaderView.top3Items 同一口径。
    var top3Items: [(marker: DpMarker, comment: DpComment)] {
        var seen = Set<String>()
        var list: [(marker: DpMarker, comment: DpComment)] = []
        for discussion in ParagraphDiscussion.normalized(discussions) {
            for comment in discussion.comments {
                let key = "\(discussion.marker.paragraph)|\(comment.id)"
                guard seen.insert(key).inserted else { continue }
                list.append((discussion.marker, comment))
            }
        }
        return list.sorted {
            if $0.comment.agree != $1.comment.agree { return $0.comment.agree > $1.comment.agree }
            if $0.comment.time != $1.comment.time { return $0.comment.time > $1.comment.time }
            if $0.marker.paragraph != $1.marker.paragraph {
                return $0.marker.paragraph < $1.marker.paragraph
            }
            return $0.comment.id < $1.comment.id
        }.prefix(3).map { $0 }
    }

    /// 四组完整性一处表达（孤岛结算口径）：关掉的组恒齐
    /// （不拉/不显示/不等待）；markers 未知空不算齐（真空
    /// settled 才算）；神评/本章说任一组开，discussions 须
    /// complete 且每段或已覆盖或已记 failedParagraphs——
    /// 单段失败留空即算该段结算，complete 不要求全覆盖，
    /// 不因一段失败永久未齐反复等待；作者说以结算登记为准。
    struct Completeness {
        var bubble: Bool
        var hot: Bool
        var chapter: Bool
        var author: Bool
        var all: Bool { bubble && hot && chapter && author }
    }

    func completeness(bubbleOn: Bool, hotOn: Bool, chapterOn: Bool,
                      authorOn: Bool, markersSettled: Bool,
                      authorSettled: Bool = true) -> Completeness {
        let markersKnown = !(bubbleOn || hotOn || chapterOn)
            || !markers.isEmpty || markersSettled
        let covered = ParagraphDiscussion.hotCoveredParagraphs(discussions)
        let settled = covered.union(failedParagraphs)
        let discussionsDone = markers.isEmpty
            ? markersKnown
            : (discussionsComplete
               && markers.allSatisfy { settled.contains($0.paragraph) })
        return Completeness(
            bubble: !bubbleOn || markersKnown,
            hot: !hotOn || discussionsDone,
            chapter: !chapterOn || discussionsDone,
            author: !authorOn || authorSettled)
    }

    /// 只增不减并集：空永不覆盖非空，卡片永不因迟到空结果消失。
    mutating func merge(_ other: ChapterCommentBundle) {
        markers = DpMarker.normalized(markers + other.markers)
        cards = DpCard.normalized(cards + other.cards)
        // 并集合并：空条目永不挤掉已有非空热评。
        discussions = ParagraphDiscussion.normalized(discussions + other.discussions)
        discussionsComplete = discussionsComplete || other.discussionsComplete
        // 失败登记并集后减已覆盖段：补齐段不残留失败记录。
        let coveredNow = ParagraphDiscussion.hotCoveredParagraphs(discussions)
        failedParagraphs = Array(Set(
            failedParagraphs + other.failedParagraphs)
            .subtracting(coveredNow)).sorted()
        if authorNote == nil { authorNote = other.authorNote }
        if authorNoteComments.isEmpty {
            authorNoteComments = other.authorNoteComments
        }
    }
}

/// 驻留窗口策略（纯逻辑，可单测口径）：上限 7 章 + 总字数软顶，
/// 超出优先卸载距当前章最远的 section；当前章永不卸载。
enum ReaderSectionStore {
    static let maxResidentSections = 7
    /// 总字数软顶（约 7 章长章量级）；超顶同样按距离卸载。
    static let maxResidentChars = 420_000

    /// 按章号有序插入/替换，返回新数组（不做淘汰）。
    static func upsert(_ section: ReaderSection, into sections: [ReaderSection]) -> [ReaderSection] {
        var result = sections.filter { $0.chapterIndex != section.chapterIndex }
        result.append(section)
        return result.sorted { $0.chapterIndex < $1.chapterIndex }
    }

    /// 淘汰：keepRead 关时留上一章+当前章+下一章（1.9.168 回翻高频，
    /// 上一章排版常驻、切章只换页面；滚动流已读长窗仍由 keepRead 管）；
    /// 开时按上限/软顶卸载距当前最远者。
    static func evict(_ sections: [ReaderSection], current: Int, keepRead: Bool) -> [ReaderSection] {
        var result = sections.sorted { $0.chapterIndex < $1.chapterIndex }
        if !keepRead {
            result = result.filter { abs($0.chapterIndex - current) <= 1 }
        }
        while result.count > maxResidentSections
                || result.reduce(0, { $0 + $1.charCount }) > maxResidentChars {
            let candidates = result.filter { $0.chapterIndex != current }
            guard let victim = candidates.max(by: {
                abs($0.chapterIndex - current) < abs($1.chapterIndex - current)
            }) else { break }
            result.removeAll { $0.chapterIndex == victim.chapterIndex }
        }
        return result
    }

    /// 视口锚点是否接近流尾（触发 append 下一章）：锚点在最后一章
    /// 的最后 6 段内，或最后一章本身还没装配好。
    static func shouldAppend(sections: [ReaderSection], anchor: ChapterAnchor, chapterCount: Int) -> Bool {
        guard let last = sections.last, last.chapterIndex + 1 < chapterCount else { return false }
        if anchor.chapter < last.chapterIndex { return false }
        if last.state != .ready { return anchor.chapter >= last.chapterIndex - 1 }
        return anchor.paragraph >= max(0, last.paragraphs.count - 6)
    }

    /// 视口锚点是否接近流首（触发 prepend 上一章）：锚点在第一章
    /// 前 6 段内。keepRead 关时不向后接（已读不保留）。
    static func shouldPrepend(sections: [ReaderSection], anchor: ChapterAnchor, keepRead: Bool) -> Bool {
        guard keepRead, let first = sections.first, first.chapterIndex > 0 else { return false }
        return anchor.chapter == first.chapterIndex && anchor.paragraph <= 6
    }
}

/// 段落屏内偏移偏好（复合锚点版）：minY 为视口相对坐标。
struct SectionParagraphOffsetKey: PreferenceKey {
    static var defaultValue: [ChapterAnchor: CGFloat] = [:]
    static func reduce(value: inout [ChapterAnchor: CGFloat],
                       nextValue: () -> [ChapterAnchor: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

/// 偏移盒子（引用类型，不参与渲染）：与单章 OffsetsBox 同口径。
final class SectionOffsetsBox {
    var values: [ChapterAnchor: CGFloat] = [:]
}

/// section 渲染样式包：全部来自 ReaderView 现有排版/主题体系，
/// UI 统一走胖虎皮，不引入第二套 token。
struct ReaderSectionStyle {
    var fontName: String
    var fontSize: Double
    var lineHeight: Double
    var letterSpacing: Double
    var textAlignment: String
    var firstLineIndent: Double
    var paragraphSpacing: Double
    var titleScale: Double
    var theme: ReaderTheme
    var palette: ReaderPalette
    var glassTint: Color
    var bubbleConfig: BubbleStyleConfig
    var hotTemplate: HotCardTemplate
    var css: ReaderCSSResolved = .empty
    var cssDark: Bool = false

    func indented(_ paragraph: String) -> String {
        let count = max(0, min(2, Int(firstLineIndent.rounded())))
        return String(repeating: "　", count: count) + paragraph
    }

    var titleFont: Font {
        let size = fontSize * titleScale
        return fontName.isEmpty ? .system(size: size, weight: .bold)
            : .custom(fontName, size: size).weight(.bold)
    }
}

/// 一章 section 视图（独立 struct）：大标题进流 + 段行 + 章末本章说
/// + 章间分隔；加载中/失败占位带重试（胖虎 palette + accent 胶囊）。
@MainActor
struct ReaderSectionView: View {
    let section: ReaderSection
    let isCurrent: Bool
    let style: ReaderSectionStyle
    let provider: (any ReaderDataProvider)?
    /// 当前章评论揭示动画口径；非当前章恒 true（已读回看不重播）。
    let revealed: (Int) -> Bool
    /// TTS 跟读高亮段（仅当前章有值）。
    let ttsHighlightParagraph: Int?
    let visibleCards: (Int, [DpCard]) -> [DpCard]
    let shouldShowHot: (Int, [DpCard], DpComment?) -> Bool
    let onBubble: (ChapterAnchor, DpMarker, String) -> Void
    let onHot: (ChapterAnchor, DpMarker) -> Void
    let onOpenAll: (Int) -> Void
    let onRetrySection: (Int) -> Void
    let onRetryComments: (Int) -> Void
    let onQuote: (String) -> Void
    /// 本章说独立开关（孤岛 chapter 组）：关=章末区不显示，
    /// 与段评气泡开关互不影响。默认开兼容旧调用。
    var showChapterComments: Bool = true
    /// 气泡独立开关：关气泡开本章说时 markers 仍保留供章末组，
    /// 只隐藏气泡按钮，不连带清掉本章说。默认开兼容旧调用。
    var showBubbles: Bool = true
    /// 加载/失败占位常驻出口（问题4）：返回书架恒显；
    /// 上一章/先看正文由调用方按章号与正文就绪态传 nil
    /// 隐藏。先看正文只在正文已到手、评论未齐时出现，
    /// 点按发布正文先上、评论后台补齐。
    var onBack: (() -> Void)? = nil
    var onPrevChapter: (() -> Void)? = nil
    var onShowTextEarly: (() -> Void)? = nil

    private var markerMap: [Int: DpMarker] {
        Dictionary(DpMarker.normalized(section.markers).map { ($0.paragraph, $0) },
                   uniquingKeysWith: { first, _ in first })
    }
    private var cardMap: [Int: [DpCard]] {
        Dictionary(grouping: DpCard.normalized(section.cards), by: \.paragraph)
    }
    private var discussionMap: [Int: ParagraphDiscussion] {
        Dictionary(ParagraphDiscussion.normalized(section.discussions).map { ($0.marker.paragraph, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    private func bubbleCSSContext(count: Int, index: Int) -> ReaderCSSContext {
        ReaderCSSContext(count: count, index: index, dark: style.cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height),
                         pageMode: "scroll", region: "content", part: "bubble")
    }
    private func bubbleCSSStyle(count: Int, index: Int) -> ReaderCSSStyle {
        style.css.content.resolve(part: "bubble",
                                  context: bubbleCSSContext(count: count, index: index),
                                  baseFontSize: style.fontSize)
    }
    private func bubbleCSSOverall(count: Int, index: Int) -> ReaderCSSStyle {
        style.css.content.resolve(part: nil,
                                  context: bubbleCSSContext(count: count, index: index),
                                  baseFontSize: style.fontSize)
    }

    /// 占位出口按钮行：重试（失败态）/先看正文（正文就绪）
    /// 为主按钮，返回书架/上一章恒显为次按钮。
    @ViewBuilder
    private func placeholderButtons(showRetry: Bool) -> some View {
        HStack(spacing: 12) {
            if showRetry {
                Button("重试本章") { onRetrySection(section.chapterIndex) }
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(style.palette.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(style.palette.accent.opacity(0.14), in: Capsule())
            }
            if let onShowTextEarly {
                Button("先看正文", action: onShowTextEarly)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(style.palette.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(style.palette.accent.opacity(0.14), in: Capsule())
            }
            if let onBack {
                Button("返回书架", action: onBack)
                    .font(.callout)
                    .foregroundStyle(style.palette.secondaryText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(style.palette.secondaryText.opacity(0.12), in: Capsule())
            }
            if let onPrevChapter {
                Button("上一章", action: onPrevChapter)
                    .font(.callout)
                    .foregroundStyle(style.palette.secondaryText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(style.palette.secondaryText.opacity(0.12), in: Capsule())
            }
        }
    }

    var body: some View {
        let markers = markerMap
        let cards = cardMap
        let discussions = discussionMap
        VStack(alignment: .leading, spacing: max(0, style.fontSize * style.paragraphSpacing)) {
            if !section.title.isEmpty {
                HStack(alignment: .bottom, spacing: 8) {
                    Text(section.title)
                        .font(style.titleFont)
                        .foregroundStyle(style.palette.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if showBubbles, let titleMarker = markers[-1] {
                        Button {
                            onBubble(ChapterAnchor(chapter: section.chapterIndex, paragraph: -1),
                                     titleMarker, section.title)
                        } label: {
                            DpBubbleLabel(count: titleMarker.count, palette: style.palette,
                                          config: style.bubbleConfig,
                                          cssStyle: bubbleCSSStyle(count: titleMarker.count, index: -1),
                                          cssOverall: bubbleCSSOverall(count: titleMarker.count, index: -1))
                                .opacity(revealed(-1) ? 1 : 0)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .id(ChapterAnchor.titleID(chapter: section.chapterIndex))
                .padding(.top, 18)
                .padding(.bottom, 2)
            }
            switch section.state {
            case .loading:
                // 加载占位常驻出口（问题3/4）：整章总预算
                // 8 秒到点正文先上/失败留空，等待期也可
                // 返回书架/上一章，正文到手可先看正文，
                // 不再只有一行「正在加载本章…」干等。
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        ProgressView().tint(style.palette.accent)
                        Text("正在加载本章…")
                            .font(.callout)
                            .foregroundStyle(style.palette.secondaryText)
                    }
                    Text("超过 \(Int(ReaderSettingsDefaults.chapterLoadBudgetSeconds)) 秒将先显示正文，评论后台补齐")
                        .font(.footnote)
                        .foregroundStyle(style.palette.secondaryText)
                    placeholderButtons(showRetry: false)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 28)
            case .failed(let message):
                VStack(alignment: .leading, spacing: 12) {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(style.palette.secondaryText)
                    placeholderButtons(showRetry: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 24)
            case .ready:
                if section.paragraphs.isEmpty {
                    Text("本章内容为空，可能是书源没有返回正文")
                        .font(.callout)
                        .foregroundStyle(style.palette.secondaryText)
                        .padding(.vertical, 24)
                }
                ForEach(Array(section.paragraphs.enumerated()), id: \.offset) { offset, paragraph in
                    ReaderSectionParagraphRow(
                        anchor: ChapterAnchor(chapter: section.chapterIndex, paragraph: offset),
                        paragraph: paragraph,
                        marker: markers[offset],
                        cards: visibleCards(offset, cards[offset] ?? []),
                        discussion: discussions[offset],
                        style: style,
                        provider: provider,
                        revealed: revealed(offset),
                        highlighted: isCurrent && ttsHighlightParagraph == offset,
                        shouldShowHot: shouldShowHot,
                        showBubble: showBubbles,
                        onBubble: onBubble,
                        onHot: onHot,
                        onRetryComments: { onRetryComments(section.chapterIndex) },
                        onQuote: onQuote
                    )
                }
                // 问题5+7：不支持且无材料不显示本章说卡；
                // 本章确有标记材料即按支持显示，静态误判
                // 不支持不压卡。
                if showChapterComments, !section.sortedMarkers.isEmpty {
                    ChapterCommentsSection(
                        discussions: section.discussions,
                        markers: section.sortedMarkers,
                        theme: style.theme,
                        provider: provider,
                        onOpen: { marker in
                            onHot(ChapterAnchor(chapter: section.chapterIndex,
                                                paragraph: marker.paragraph), marker)
                        },
                        onOpenAll: { onOpenAll(section.chapterIndex) },
                        chapterIndex: section.chapterIndex,
                        tint: style.glassTint,
                        palette: style.palette,
                        incomplete: !section.discussionsComplete && !section.failedParagraphs.isEmpty,
                        css: style.css, cssDark: style.cssDark,
                        discussionsComplete: section.discussionsComplete,
                        onRetry: { onRetryComments(section.chapterIndex) },
                        template: style.hotTemplate
                    )
                    .id(ChapterAnchor.endID(chapter: section.chapterIndex))
                    .padding(.top, 10)
                    .opacity(revealed(section.paragraphs.count) ? 1 : 0)
                }
            }
            // 章间分隔：胖虎 palette 弱化线，不用孤岛皮。
            Rectangle()
                .fill(style.palette.secondaryText.opacity(0.18))
                .frame(height: 1)
                .padding(.vertical, 14)
        }
    }
}

/// 段行（独立 struct）：正文 + 气泡 + 图卡/热评卡，与单章滚动行同口径。
@MainActor
struct ReaderSectionParagraphRow: View {
    let anchor: ChapterAnchor
    let paragraph: String
    let marker: DpMarker?
    let cards: [DpCard]
    let discussion: ParagraphDiscussion?
    let style: ReaderSectionStyle
    let provider: (any ReaderDataProvider)?
    let revealed: Bool
    let highlighted: Bool
    let shouldShowHot: (Int, [DpCard], DpComment?) -> Bool
    var showBubble: Bool = true
    let onBubble: (ChapterAnchor, DpMarker, String) -> Void
    let onHot: (ChapterAnchor, DpMarker) -> Void
    let onRetryComments: () -> Void
    let onQuote: (String) -> Void

    private func bubbleCSSContext(count: Int, index: Int) -> ReaderCSSContext {
        ReaderCSSContext(count: count, index: index, dark: style.cssDark,
                         width: Double(UIScreen.main.bounds.width),
                         height: Double(UIScreen.main.bounds.height),
                         pageMode: "scroll", region: "content", part: "bubble")
    }
    private func bubbleCSSStyle(count: Int, index: Int) -> ReaderCSSStyle {
        style.css.content.resolve(part: "bubble",
                                  context: bubbleCSSContext(count: count, index: index),
                                  baseFontSize: style.fontSize)
    }
    private func bubbleCSSOverall(count: Int, index: Int) -> ReaderCSSStyle {
        style.css.content.resolve(part: nil,
                                  context: bubbleCSSContext(count: count, index: index),
                                  baseFontSize: style.fontSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            JustifiedParagraphView(
                text: style.indented(paragraph),
                fontName: style.fontName,
                fontSize: CGFloat(style.fontSize),
                lineHeight: CGFloat(style.lineHeight),
                letterSpacing: CGFloat(style.letterSpacing),
                alignment: style.textAlignment == "center" ? .center
                    : (style.textAlignment == "justify" ? .justified : .left),
                color: UIColor(style.palette.text),
                cssStyle: style.css.content.resolve(
                    part: nil,
                    context: ReaderCSSContext(
                        text: paragraph, count: marker?.count ?? 0,
                        index: anchor.paragraph, dark: style.cssDark,
                        width: Double(UIScreen.main.bounds.width),
                        height: Double(UIScreen.main.bounds.height),
                        pageMode: "scroll"),
                    baseFontSize: style.fontSize)
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            if showBubble, let marker {
                Button {
                    onBubble(anchor, marker, paragraph)
                } label: {
                    DpBubbleLabel(count: marker.count, palette: style.palette,
                                  config: style.bubbleConfig,
                                  cssStyle: bubbleCSSStyle(count: marker.count, index: anchor.paragraph),
                                  cssOverall: bubbleCSSOverall(count: marker.count, index: anchor.paragraph))
                        .opacity(revealed ? 1 : 0)
                        .scaleEffect(revealed ? 1 : 0.6)
                        .animation(.easeOut(duration: 0.25), value: revealed)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if discussion?.hot == nil {
                ForEach(cards) { card in
                    DpCardView(card: card, theme: style.theme, provider: provider,
                               tint: style.glassTint, palette: style.palette,
                               onRetry: onRetryComments)
                        .opacity(revealed ? 1 : 0)
                }
            }
            if shouldShowHot(anchor.paragraph, cards, discussion?.hot),
               let discussion, let hot = discussion.hot {
                GodCommentCard(comment: hot, theme: style.theme, tint: style.glassTint,
                               palette: style.palette, template: style.hotTemplate,
                               css: style.css, cssDark: style.cssDark,
                               provider: provider) {
                    onHot(anchor, discussion.marker)
                }
                .padding(.top, 2)
                .opacity(revealed ? 1 : 0)
            }
        }
        .id(anchor.id)
        .background(
            highlighted ? style.palette.accent.opacity(0.13) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .background(
            GeometryReader { geometry in
                Color.clear.preference(
                    key: SectionParagraphOffsetKey.self,
                    value: [anchor: geometry.frame(in: .named("reader")).minY]
                )
            }
        )
        .contextMenu {
            Button {
                onQuote(paragraph)
            } label: {
                Label("以此段做笔记", systemImage: "note.text")
            }
            Button {
                UIPasteboard.general.string = paragraph
            } label: {
                Label("复制本段", systemImage: "doc.on.doc")
            }
        }
    }
}
