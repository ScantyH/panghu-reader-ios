import SwiftUI

/// 1.9.141 拆阅读器阶段 1：原 ReaderView.body 外层 12 个 .sheet + 1 个 .alert
/// 摘到独立 ViewModifier，body 只挂一层 .modifier，sheet 链不再逐层包进
/// body 的类型（36 层嵌套主嫌疑）。逻辑零改动：sheet 顺序、detents、
/// onDismiss、内容构造与原 body 内完全一致；状态仍归 ReaderView 所有，
/// 这里只收 Binding / 值 / 回调。外观与屏幕面板的设置项是 @AppStorage，
/// 同 key 在这里自声明，读写同一份 defaults，不必传 30 多个 Binding。
@MainActor
struct ReaderSheetsModifier: ViewModifier {
    @Binding var showTOC: Bool
    @Binding var showTTS: Bool
    @Binding var showSettings: Bool
    @Binding var showAppearance: Bool
    @Binding var showSearch: Bool
    @Binding var showSourceSwitch: Bool
    @Binding var showDiscussSheet: Bool
    @Binding var showDpSheet: Bool
    @Binding var showAllCommentsSheet: Bool
    @Binding var dpPanelTarget: DpMarker?
    @Binding var showNotes: Bool
    @Binding var showQuickNote: Bool
    @Binding var notice: String?

    let chapters: [Chapter]
    let index: Int
    let palette: ReaderPalette
    let tts: TTSController
    let paragraphs: [String]
    let sourceCandidates: [SwitchCandidate]
    let sourceLoading: Bool
    let provider: (any ReaderDataProvider)?
    let book: Book
    let sortedMarkers: [DpMarker]
    let chapterTitle: String
    let dpCards: [DpCard]
    let discussions: [ParagraphDiscussion]
    let theme: ReaderTheme
    let discussionsCompleteChapter: Int
    let discussionsFailedParagraphs: [Int]
    /// 三期 作者说/作者说评论（四组预留结果，空不占位）。
    var authorNote: AuthorNote? = nil
    var authorNoteComments: [DpComment] = []
    let dpFocus: Int?
    let dpPanelQuote: String
    let topParagraph: Int
    let quickQuote: String

    let onRefreshTOC: () async -> Void
    let onSelectChapter: (Int) -> Void
    let onApplyScreenSettings: () -> Void
    let onApplyAppearance: () -> Void
    let onSearchSelect: (Int) -> Void
    let onSelectSource: (SwitchCandidate) -> Void
    let onRetryDiscuss: () -> Void

    // 屏幕设置面板（与 ReaderView 同 key）
    @AppStorage("reader.screen.orientation") private var screenOrientation = ReaderOrientation.system.rawValue
    @AppStorage("reader.screen.keepAwake") private var keepScreenAwake = false
    @AppStorage("reader.screen.hideHomeIndicator") private var hideReaderHomeIndicator = false
    @AppStorage("reader.screen.hideStatusBar") private var hideReaderStatusBar = false
    @AppStorage("reader.screen.showBrightness") private var showBrightnessControl = true
    @AppStorage("reader.screen.followSystemBrightness") private var followSystemBrightness = true
    @AppStorage("reader.screen.brightness") private var readerBrightness = 0.65

    // 外观面板（与 ReaderView 同 key）
    @AppStorage("reader.fontSize") private var fontSize = 19.0
    @AppStorage("reader.lineHeight") private var lineHeight = 1.9
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = 0.85
    @AppStorage("reader.letterSpacing") private var letterSpacing = 0.0
    @AppStorage("reader.firstLineIndent") private var firstLineIndent = 2.0
    @AppStorage("reader.textAlignment") private var textAlignment = "leading"
    @AppStorage("reader.theme") private var themeRaw = ReaderTheme.lilac.rawValue
    @AppStorage("reader.turnMode") private var turnMode = "curl"
    @AppStorage("reader.leftPadding") private var leftPadding = 8.0
    @AppStorage("reader.rightPadding") private var rightPadding = 8.0
    @AppStorage("reader.topPadding") private var topPadding = 0.0
    @AppStorage("reader.bottomPadding") private var bottomPadding = 0.0
    @AppStorage("reader.titleScale") private var titleScale = 1.3
    @AppStorage("reader.fontName") private var fontName = "Songti SC"
    @AppStorage("reader.convert") private var convertMode = ""
    @AppStorage("reader.showPageHUD") private var showPageHUD = true
    @AppStorage("reader.pageHUDAlign") private var pageHUDAlign = "leading"
    @AppStorage("reader.showPercentHUD") private var showPercentHUD = true
    @AppStorage("reader.percentHUDAlign") private var percentHUDAlign = "trailing"
    @AppStorage("reader.showChapterHUD") private var showChapterHUD = true
    @AppStorage("reader.chapterHUDAlign") private var chapterHUDAlign = "leading"
    @AppStorage("reader.loadingStyle") private var loadingStyle = "pulse"
    @AppStorage("reader.loadingSize") private var loadingSize = 1.0
    @AppStorage("reader.loadingSpeed") private var loadingSpeed = 1.0

    func body(content: Content) -> some View {
        content
        .sheet(isPresented: $showTOC) {
            ChapterListView(chapters: chapters, current: index, palette: palette, onRefresh: {
                await onRefreshTOC()
            }) { target in
                showTOC = false
                onSelectChapter(target)
            }
            .readerPanelDetents(id: "toc")
            .presentationDragIndicator(.visible)
            // 1.9.135（面板统一）：sheet 层底色直接用 palette.sheetFill，
            // 上拉到大尺寸、导航栏区也不再露白；面板体内另有 sheetFill
            // 实色打底 + 玻璃在上（见 ChapterListView）。
            .presentationBackground(palette.sheetFill)
            .preferredColorScheme(palette.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showTTS) {
            TTSPlayerView(tts: tts)
                .preferredColorScheme(palette.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            onApplyScreenSettings()
        }) {
            ReaderScreenPanel(
                screenOrientation: $screenOrientation,
                keepScreenAwake: $keepScreenAwake,
                hideHomeIndicator: $hideReaderHomeIndicator,
                hideStatusBar: $hideReaderStatusBar,
                showBrightnessControl: $showBrightnessControl,
                followSystemBrightness: $followSystemBrightness,
                brightness: $readerBrightness,
                onApply: {
                    onApplyScreenSettings()
                }
            )
            .readerPanelDetents(id: "settings")
            .presentationDragIndicator(.visible)
            // 1.9.135（面板统一）：sheet 层底色直接用 palette.sheetFill，
            // 上拉到大尺寸也不再露白；面板体内已有 sheetFill 实色打底 +
            // 玻璃在上（见 ReaderScreenPanel）。
            .presentationBackground(palette.sheetFill)
            .preferredColorScheme(palette.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showAppearance, onDismiss: {
            onApplyAppearance()
        }) {
            ReaderDisplayPanel(
                fontSize: $fontSize,
                lineHeight: $lineHeight,
                paragraphSpacing: $paragraphSpacing,
                letterSpacing: $letterSpacing,
                firstLineIndent: $firstLineIndent,
                textAlignment: $textAlignment,
                themeRaw: $themeRaw,
                turnMode: $turnMode,
                leftPadding: $leftPadding,
                rightPadding: $rightPadding,
                topPadding: $topPadding,
                bottomPadding: $bottomPadding,
                titleScale: $titleScale,
                fontName: $fontName,
                convertMode: $convertMode,
                showPageHUD: $showPageHUD,
                pageHUDAlign: $pageHUDAlign,
                showPercentHUD: $showPercentHUD,
                percentHUDAlign: $percentHUDAlign,
                showChapterHUD: $showChapterHUD,
                chapterHUDAlign: $chapterHUDAlign,
                loadingStyle: $loadingStyle,
                loadingSize: $loadingSize,
                loadingSpeed: $loadingSpeed,
                onApply: {
                    onApplyAppearance()
                }
            )
                .readerPanelDetents(id: "appearance")
                .presentationDragIndicator(.visible)
                // 1.9.135（面板统一）：sheet 层底色直接用 palette.sheetFill，
                // 上拉到大尺寸也不再露白；面板体内已有 sheetFill 实色打底 +
                // 玻璃在上（见 ReaderDisplayPanel）。
                .presentationBackground(palette.sheetFill)
                .preferredColorScheme(palette.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showSearch) {
            ReaderSearchSheet(paragraphs: paragraphs, palette: palette) { index in
                showSearch = false
                onSearchSelect(index)
            }
            .readerPanelDetents(id: "search")
            .preferredColorScheme(palette.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showSourceSwitch) {
            SourceSwitchSheet(
                candidates: sourceCandidates,
                loading: sourceLoading,
                palette: palette,
                onSelect: { candidate in
                    onSelectSource(candidate)
                }
            )
            .readerPanelDetents(id: "sourceSwitch")
            .preferredColorScheme(palette.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showDiscussSheet) {
            if let provider {
                ChapterDiscussSheet(
                    book: book,
                    index: index,
                    markers: sortedMarkers,
                    paragraphs: paragraphs,
                    chapterTitle: chapterTitle,
                    cards: dpCards,
                    discussions: discussions,
                    theme: theme,
                    provider: provider,
                    onShowAll: {
                        showDiscussSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            showAllCommentsSheet = true
                        }
                    },
                    palette: palette,
                    incomplete: discussionsCompleteChapter != index && !discussionsFailedParagraphs.isEmpty,
                    discussionsComplete: discussionsCompleteChapter == index,
                    onRetry: { onRetryDiscuss() },
                    authorNote: authorNote,
                    authorNoteComments: authorNoteComments
                )
                .readerPanelDetents(id: "discuss")
                .presentationDragIndicator(.visible)
                .readerSheet(palette: palette)
                .swipeLeftCloseComments { showDiscussSheet = false }
            }
        }
        .sheet(isPresented: $showDpSheet) {
            if let provider {
                DpSheet(
                    book: book,
                    index: index,
                    markers: sortedMarkers,
                    paragraphs: paragraphs,
                    chapterTitle: chapterTitle,
                    focus: dpFocus,
                    theme: theme,
                    provider: provider,
                    palette: palette
                )
                .readerPanelDetents(id: "dp")
                .readerSheet(palette: palette)
                .swipeLeftCloseComments { showDpSheet = false }
            }
        }
        .sheet(isPresented: $showAllCommentsSheet) {
            // 需求 3：本章说「查看全部」进全章扁平列表（AllChapterCommentsSheet），
            // 不再是段落列表 DpSheet；菜单“段评”仍走 DpSheet。
            if let provider {
                AllChapterCommentsSheet(
                    provider: provider,
                    index: index,
                    markers: sortedMarkers,
                    theme: theme,
                    palette: palette,
                    chapterTitle: chapterTitle,
                    authorNote: authorNote,
                    authorNoteComments: authorNoteComments
                )
                .readerPanelDetents(id: "allComments")
                .readerSheet(palette: palette)
                .swipeLeftCloseComments { showAllCommentsSheet = false }
            }
        }
        .sheet(item: $dpPanelTarget) { marker in
            if let provider {
                DpPanelView(
                    provider: provider,
                    book: book,
                    index: index,
                    marker: marker,
                    quote: dpPanelQuote,
                    theme: theme,
                    palette: palette,
                    cards: dpCards
                )
                .readerPanelDetents(id: "dpPanel")
                .readerSheet(palette: palette)
                .swipeLeftCloseComments { dpPanelTarget = nil }
            }
        }
        .sheet(isPresented: $showNotes) {
            if let provider {
                NotesSheet(
                    provider: provider,
                    book: book,
                    currentIndex: index,
                    currentQuote: paragraphs.indices.contains(topParagraph) ? paragraphs[topParagraph] : ""
                )
                .readerPanelDetents(id: "notes")
                .preferredColorScheme(palette.isDark ? .dark : .light)
            }
        }
        .sheet(isPresented: $showQuickNote) {
            if let provider {
                NavigationStack {
                    AddNoteView(provider: provider, book: book, chapterIndex: index, quote: quickQuote) {}
                }
                .readerPanelDetents(id: "quickNote")
                .preferredColorScheme(palette.isDark ? .dark : .light)
            }
        }
        .alert("提示", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("好") { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }
}
