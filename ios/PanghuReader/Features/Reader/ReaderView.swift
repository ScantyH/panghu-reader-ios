import SwiftUI
import PhotosUI
import AVFoundation
import UIKit

struct ReaderView: View {
    @State private var book: Book
    private let startChapter: Int?

    init(book: Book, startChapter: Int? = nil) {
        _book = State(initialValue: book)
        self.startChapter = startChapter
    }

    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    @State private var chapters: [Chapter] = []
    @State private var index = 0
    @State private var paragraphs: [String] = []
    @State private var loading = true
    @State private var error: String?
    @State private var showTOC = false
    @State private var showSettings = false
    @State private var showAppearance = false
    @State private var styleRevision = 0
    @ObservedObject private var customBackgrounds = ReaderBackgroundStore.shared
    @AppStorage("reader.customBackground") private var customBackground = false
    @State private var sourceLines: [SourceLine] = []
    @State private var currentLineURL = ""
    @State private var lineNotice: String?
    @State private var lastDPTap = Date.distantPast
    @State private var showSearch = false
    @State private var showSourceSwitch = false
    @State private var sourceCandidates: [SwitchCandidate] = []
    @State private var sourceLoading = false
    @State private var showDpSheet = false
    @State private var showDiscussSheet = false
    @State private var showNotes = false
    @State private var showQuickNote = false
    @State private var quickQuote = ""
    @State private var syncBanner: String?
    @State private var bannerTask: Task<Void, Never>?
    @State private var dpMarkers: [DpMarker] = []
    @State private var dpCards: [DpCard] = []
    @State private var dpBubbleFrames: [Int: CGRect] = [:]
    @State private var dpFocus: Int?
    @State private var dpPanelTarget: DpMarker?
    @State private var dpPanelQuote = ""
    @State private var notice: String?
    @State private var showChrome = false
    @State private var topParagraph = 0
    @State private var restoreTarget: Int?
    @State private var saveTask: Task<Void, Never>?
    @State private var preloadTask: Task<Void, Never>?
    @State private var pollTask: Task<Void, Never>?
    @State private var speaking = false
    @State private var synthesizer = AVSpeechSynthesizer()
    @State private var stream = ProgressStream()
    @State private var readSeconds = 0
    @State private var pendingChapters = 0
    @State private var offsetsBox = OffsetsBox()
    @State private var lastScrollY: CGFloat = 0
    @State private var scrollDownAccum: CGFloat = 0
    @State private var scrollUpAccum: CGFloat = 0
    @State private var lastScrollAt = Date.distantPast
    @State private var loadingChapter = false
    @State private var turnSnapshot: UIImage?
    @State private var turnOffset: CGFloat = 0
    @State private var turnRotation: Double = 0
    @State private var turnOpacity: Double = 1
    @State private var turnForward = true
    @State private var curlPageIndex = 0
    @State private var curlViewSize: CGSize = .zero
    @State private var discussionsLoadedChapter = -1
    @State private var chapterTurnSnapshot: UIImage?
    @State private var chapterTurnOffset: CGFloat = 0
    @State private var chapterTurnRotation: Double = 0
    @State private var chapterTurnOpacity: Double = 1
    @State private var chapterTurnForward = true
    @State private var curlTargetOffset = 0
    @State private var lastCurlChapter = -1
    @State private var chapterPage = 1
    @State private var chapterPageCount = 1
    @State private var pageStarts: [Int] = []
    @AppStorage("reader.showChapterHUD") private var showChapterHUD = true
    @AppStorage("reader.chapterHUDAlign") private var chapterHUDAlign = "leading"
    @AppStorage("reader.showPageHUD") private var showPageHUD = true
    @AppStorage("reader.pageHUDAlign") private var pageHUDAlign = "leading"
    @AppStorage("reader.showPercentHUD") private var showPercentHUD = true
    @AppStorage("reader.percentHUDAlign") private var percentHUDAlign = "trailing"
    @State private var showingCache = false
    @State private var titleScrolledOut = false
    @State private var discussions: [ParagraphDiscussion] = []
    @State private var discussionsFetchedChapter = -1

    @AppStorage("reader.fontSize") private var fontSize = 19.0
    @AppStorage("reader.lineHeight") private var lineHeight = 1.9
    @AppStorage("reader.theme") private var themeRaw = ReaderTheme.paper.rawValue
    @AppStorage("reader.turnMode") private var turnMode = "curl"
    @AppStorage("reader.turnModeVersion") private var turnModeVersion = 0
    @AppStorage("reader.firstLineIndent") private var firstLineIndent = 2.0
    @AppStorage("reader.textAlignment") private var textAlignment = "leading"
    @AppStorage("reader.titleScale") private var titleScale = 1.3
    @AppStorage("reader.fontName") private var fontName = ""

    private var pageMode: Bool { turnMode != "scroll" }
    @AppStorage("reader.convert") private var convertMode = ""
    @AppStorage("reader.paragraphSpacing") private var paragraphSpacing = 0.85
    @AppStorage("reader.letterSpacing") private var letterSpacing = 0.0
    @AppStorage("reader.horizontalPadding") private var horizontalPadding = 8.0
    @AppStorage("reader.leftPadding") private var leftPadding = 8.0
    @AppStorage("reader.rightPadding") private var rightPadding = 8.0
    @AppStorage("reader.topPadding") private var topPadding = 0.0
    @AppStorage("reader.bottomPadding") private var bottomPadding = 0.0

    // MARK: - 屏幕设置（对应设置 → 屏幕）
    @AppStorage("reader.screen.orientation") private var screenOrientation = ReaderOrientation.system.rawValue
    @AppStorage("reader.screen.keepAwake") private var keepScreenAwake = false
    @AppStorage("reader.screen.hideHomeIndicator") private var hideReaderHomeIndicator = false
    @AppStorage("reader.screen.hideStatusBar") private var hideReaderStatusBar = false
    @AppStorage("reader.screen.showBrightness") private var showBrightnessControl = true
    @AppStorage("reader.screen.followSystemBrightness") private var followSystemBrightness = true
    @AppStorage("reader.screen.brightness") private var readerBrightness = 0.65
    @State private var systemBrightness: Double?

    private var theme: ReaderTheme {
        if themeRaw == "auto" {
            return colorScheme == .dark ? .dark : .paper
        }
        return ReaderTheme(rawValue: themeRaw) ?? .paper
    }
    private var chapterTitle: String {
        chapters.indices.contains(index) ? chapters[index].title : book.durChapterTitle
    }

    /// 段评标记去重并按段落顺序排好，气泡/章末/全部段评都用它，避免重复段落导致顺序乱。
    private var sortedMarkers: [DpMarker] {
        var counts: [Int: Int] = [:]
        for marker in dpMarkers {
            counts[marker.paragraph, default: 0] += marker.count
        }
        return counts
            .map { DpMarker(paragraph: $0.key, count: $0.value) }
            .sorted { $0.paragraph < $1.paragraph }
    }
    private var progressFraction: Double {
        guard !chapters.isEmpty else { return 0 }
        let chars = paragraphs.reduce(0) { $0 + $1.count }
        let read = paragraphs.prefix(topParagraph).reduce(0) { $0 + $1.count }
        let chapterRatio = chars > 0 ? Double(read) / Double(chars) : 0
        return min(1, (Double(index) + chapterRatio) / Double(chapters.count))
    }

    var body: some View {
        ZStack(alignment: .top) {
            themeBackground
            Group {
                if turnMode != "scroll" {
                    curlPager.id(styleRevision)
                } else {
                    content
                }
            }
                .opacity(loading ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.18), value: loading)
                .overlay(alignment: .top) {
                    if let syncBanner {
                        Text(syncBanner)
                            .font(.caption)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                            .padding(.top, 8)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: syncBanner)

            if showBrightnessControl, !followSystemBrightness {
                brightnessStrip
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.leading, 2)
                    .zIndex(1)
            }

            if showChrome {
                topBar
                    .frame(maxWidth: .infinity, alignment: .top)
                    .safeAreaPadding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(3)
            }

            if showChrome {
                VStack {
                    Spacer()
                    bottomBar
                }
                .safeAreaPadding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(3)
            }

            if !showChrome {
                if showChapterHUD && smallChapterTitleVisible {
                    chapterHUD
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hudAlignment(chapterHUDAlign))
                        .safeAreaPadding(.top, 2)
                        .zIndex(2)
                }
                if showPageHUD {
                    pageHUD
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hudBottomAlignment(pageHUDAlign))
                        .safeAreaPadding(.bottom, 2)
                        .allowsHitTesting(false)
                        .zIndex(2)
                }
                if !showChrome {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.text.opacity(0.8))
                            .frame(width: 22, height: 22)
                            .background(theme.text.opacity(0.06), in: Circle())
                            .overlay(Circle().strokeBorder(theme.text.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .safeAreaPadding(.top, 2)
                    .padding(.leading, leftPadding)
                    .zIndex(3)
                }
                if showPercentHUD {
                    percentHUD
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hudBottomAlignment(percentHUDAlign))
                        .safeAreaPadding(.bottom, 2)
                        .allowsHitTesting(false)
                        .zIndex(2)
                }
            }

            if let turnSnapshot {
                Image(uiImage: turnSnapshot)
                    .resizable()
                    .scaledToFill()
                    .frame(width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.height)
                    .offset(x: turnOffset)
                    .rotation3DEffect(
                        .degrees(turnRotation),
                        axis: (x: 0, y: 1, z: 0),
                        anchor: turnForward ? .leading : .trailing,
                        perspective: 0.8
                    )
                    .opacity(turnOpacity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            // 跨章节翻页：先把当前页盖住，等新章节就绪后再做卷页动画
            if let chapterTurnSnapshot {
                Image(uiImage: chapterTurnSnapshot)
                    .resizable()
                    .scaledToFill()
                    .frame(width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.height)
                    .offset(x: chapterTurnOffset)
                    .rotation3DEffect(
                        .degrees(chapterTurnRotation),
                        axis: (x: 0, y: 1, z: 0),
                        anchor: chapterTurnForward ? .leading : .trailing,
                        perspective: 0.8
                    )
                    .opacity(chapterTurnOpacity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .zIndex(6)
            }
            if loading { ProgressView().tint(theme.text.opacity(0.5)) }
            if let error, paragraphs.isEmpty {
                ErrorState(message: error) { Task { await loadChapters() } }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showChrome)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(hideReaderStatusBar && !showChrome)
        .task {
            await refreshSourceLines()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3600_000_000_000)
                guard !Task.isCancelled else { return }
                await refreshSourceLines()
            }
        }
        .onChange(of: lineNotice) { value in
            guard let value else { return }
            notice = value
            lineNotice = nil
        }
        .onAppear {
            // 1.2.1 曾把翻页方式强制成滚动；这里只迁移一次，恢复卷页动画。
            if turnModeVersion < 2 {
                turnMode = "curl"
                turnModeVersion = 2
            }
            applyScreenSettings()
        }
        .onChange(of: readerBrightness) { _ in applyScreenBrightness() }
        .onChange(of: followSystemBrightness) { _ in applyScreenBrightness() }
        .onChange(of: showBrightnessControl) { _ in applyScreenBrightness() }
        .task {
            await loadChapters()
            startProgressStream()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { return }
                if scenePhase == .active {
                    readSeconds += 30
                    if readSeconds >= 60 { flushReadingTime() }
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                saveProgress(force: true)
                flushReadingTime()
            } else if !stream.isRunning {
                startProgressStream()
            }
        }
        .onDisappear {
            saveProgress(force: true)
            flushReadingTime()
            stream.stop()
            pollTask?.cancel()
            preloadTask?.cancel()
            synthesizer.stopSpeaking(at: .immediate)
            restoreScreenSettings()
        }
        .sheet(isPresented: $showTOC) {
            ChapterListView(chapters: chapters, current: index) { target in
                showTOC = false
                Task { await loadChapter(target) }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(.clear)
        }
        .sheet(isPresented: $showSettings, onDismiss: { applyScreenSettings() }) {
            ReaderSettingsView(
                fontSize: $fontSize,
                lineHeight: $lineHeight,
                themeRaw: $themeRaw,
                turnMode: $turnMode,
                firstLineIndent: $firstLineIndent,
                textAlignment: $textAlignment,
                convertMode: $convertMode,
                titleScale: $titleScale,
                fontName: $fontName,
                showChapterHUD: $showChapterHUD,
                chapterHUDAlign: $chapterHUDAlign,
                showPageHUD: $showPageHUD,
                pageHUDAlign: $pageHUDAlign,
                showPercentHUD: $showPercentHUD,
                percentHUDAlign: $percentHUDAlign,
                paragraphSpacing: $paragraphSpacing,
                letterSpacing: $letterSpacing,
                horizontalPadding: $horizontalPadding,
                screenOrientation: $screenOrientation,
                keepScreenAwake: $keepScreenAwake,
                hideHomeIndicator: $hideReaderHomeIndicator,
                hideStatusBar: $hideReaderStatusBar,
                showBrightnessControl: $showBrightnessControl,
                followSystemBrightness: $followSystemBrightness,
                brightness: $readerBrightness,
                onApply: { styleRevision += 1; refreshPageStats() }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(.clear)
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showAppearance) {
            ReaderAppearanceView(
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
                onApply: { styleRevision += 1; refreshPageStats() }
            )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.clear)
                .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showSearch) {
            ReaderSearchSheet(paragraphs: paragraphs) { index in
                showSearch = false
                restoreTarget = index
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showSourceSwitch) {
            SourceSwitchSheet(
                candidates: sourceCandidates,
                loading: sourceLoading,
                onSelect: { candidate in
                    Task { await switchTo(candidate) }
                }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showDiscussSheet) {
            ChapterDiscussSheet(
                book: book,
                index: index,
                markers: sortedMarkers,
                paragraphs: paragraphs,
                chapterTitle: chapterTitle,
                cards: dpCards,
                discussions: discussions,
                theme: theme,
                client: session.client,
                onShowAll: {
                    showDiscussSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        showDpSheet = true
                    }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showDpSheet) {
            DpSheet(
                book: book,
                index: index,
                markers: sortedMarkers,
                paragraphs: paragraphs,
                chapterTitle: chapterTitle,
                focus: dpFocus,
                theme: theme
            )
            .presentationDetents([.medium, .large])
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(item: $dpPanelTarget) { marker in
            DpPanelView(book: book, index: index, marker: marker, quote: dpPanelQuote, theme: theme, cards: dpCards)
                .presentationDetents([.medium, .large])
                .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showNotes) {
            NotesSheet(
                book: book,
                currentIndex: index,
                currentQuote: paragraphs.indices.contains(topParagraph) ? paragraphs[topParagraph] : ""
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showQuickNote) {
            NavigationStack {
                AddNoteView(book: book, chapterIndex: index, quote: quickQuote) {}
            }
            .presentationDetents([.medium, .large])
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

    @ViewBuilder
    private var themeBackground: some View {
        Group {
        if customBackground, let image = customBackgrounds.image {
            GeometryReader { geometry in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .overlay(Color.black.opacity(0.16))
            }
            .ignoresSafeArea()
        } else if let name = theme.backgroundImage {
            GeometryReader { geometry in
                Image(name)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            }
            .ignoresSafeArea()
        } else {
            theme.background.ignoresSafeArea()
        }
        }
        .id("\(themeRaw)-\(customBackground)-\(customBackgrounds.image?.hashValue ?? 0)")
    }

    // MARK: - 屏幕设置

    private func applyScreenSettings() {
        ReaderScreenController.shared.applyOrientation(screenOrientation)
        ReaderScreenController.shared.setHomeIndicator(hidden: hideReaderHomeIndicator)
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        applyScreenBrightness()
    }

    private func applyScreenBrightness() {
        if showBrightnessControl, !followSystemBrightness {
            if systemBrightness == nil { systemBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = CGFloat(min(1, max(0.01, readerBrightness)))
        } else if let original = systemBrightness {
            UIScreen.main.brightness = original
            systemBrightness = nil
        }
    }

    private func restoreScreenSettings() {
        ReaderScreenController.shared.restoreOrientation()
        ReaderScreenController.shared.setHomeIndicator(hidden: false)
        UIApplication.shared.isIdleTimerDisabled = false
        if let original = systemBrightness {
            UIScreen.main.brightness = original
        }
        systemBrightness = nil
    }

    /// 左侧竖直亮度条：打开「显示亮度调节」且不跟随系统亮度时出现。
    private var brightnessStrip: some View {
        let height: CGFloat = 168
        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                Capsule()
                    .fill(theme.text.opacity(0.10))
                    .frame(width: 4, height: height)
                Capsule()
                    .fill(theme.text.opacity(0.45))
                    .frame(width: 4, height: max(8, height * CGFloat(readerBrightness)))
                Circle()
                    .fill(theme.text.opacity(0.8))
                    .frame(width: 13, height: 13)
                    .offset(y: -max(8, height * CGFloat(readerBrightness)) + 6)
            }
            .frame(width: 30, height: height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    let ratio = Double(1 - min(max(0, value.location.y / height), 1))
                    readerBrightness = ratio
                    UIScreen.main.brightness = CGFloat(min(1, max(0.01, ratio)))
                }
            )
            Image(systemName: "sun.max.fill")
                .font(.system(size: 11))
                .foregroundStyle(theme.text.opacity(0.5))
                .padding(.top, 8)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 3)
        .frame(width: 34)
    }

    // MARK: - 仿真卷页
    private var curlPager: some View {
        let screen = UIScreen.main.bounds.size
        let safe = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?.safeAreaInsets ?? UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        var config = CurlPageConfig(
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphSpacing: paragraphSpacing,
            firstLineIndent: firstLineIndent,
            alignment: textAlignment,
            fontName: fontName,
            theme: theme,
            textInsets: UIEdgeInsets(top: safe.top + 2 + topPadding, left: leftPadding, bottom: safe.bottom + 8 + bottomPadding, right: rightPadding),
            title: chapterTitle.isEmpty ? "" : "　" + chapterTitle,
            titleFontSize: fontSize * titleScale
        )
        let size = CGSize(
            width: max(120, (curlViewSize.width > 1 ? curlViewSize.width : screen.width) - config.textInsets.left - config.textInsets.right),
            // 用分页控制器实际量到的页高来分页，和 UITextView 的可见高度保持一致。
            // 之前用 UIScreen 高度，页面容器比屏幕矮一截时，底部会吞掉一行。
            height: max(160, (curlViewSize.height > 1 ? curlViewSize.height : screen.height) - config.textInsets.top - config.textInsets.bottom - 8)
        )

        var bodyText = ""
        var paragraphMap: [Int] = []
        var cardImages: [Int: UIImage] = [:]
        // 神评论卡片单独占一行，左右铺满正文宽度
        let cardWidth = max(140, size.width)

        func appendText(_ value: String, paragraph: Int) {
            bodyText += value
            let length = (value as NSString).length
            if length > 0 {
                paragraphMap.append(contentsOf: Array(repeating: paragraph, count: length))
            }
        }

        var titlePrefix = ""
        if !chapterTitle.isEmpty {
            titlePrefix = "　" + chapterTitle
            if let marker = sortedMarkers.first(where: { $0.paragraph == -1 }) {
                titlePrefix += " 💬\(marker.count)"
            }
            titlePrefix += "\n\n"
        }
        appendText(titlePrefix, paragraph: 0)

        for (offset, paragraph) in paragraphs.enumerated() {
            appendText(paragraph, paragraph: offset)
            if let marker = sortedMarkers.first(where: { $0.paragraph == offset }) {
                appendText(" 💬\(marker.count)", paragraph: offset)
            }
            if let discussion = discussions.first(where: { $0.marker.paragraph == offset }),
               let hot = discussion.hot,
               let image = godCommentImage(hot, width: cardWidth) {
                cardImages[offset] = image
                appendText("\n\u{0003}CARD\(offset)\u{0003}", paragraph: offset)
            }
            if offset + 1 < paragraphs.count { appendText("\n", paragraph: offset) }
        }
        config.inlineCardImages = cardImages
        config.inlineCardWidth = cardWidth
        let text = bodyText
        let textLength = (text as NSString).length
        let layout = CurlPaginator.layout(text: text, size: size, config: config, paragraphMap: paragraphMap)
        var pages = layout.pages
        if !sortedMarkers.isEmpty, !pages.isEmpty {
            pages.append(.comments(start: textLength, paragraph: max(0, paragraphs.count - 1)))
        }
        let displayPages = pages
        return Group {
            if displayPages.isEmpty {
                ProgressView().tint(theme.text.opacity(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CurlPagerView(
                    layout: layout,
                    pages: displayPages,
                    currentIndex: $curlPageIndex,
                    onPageChanged: { page, _ in
                        chapterPage = page + 1
                        chapterPageCount = displayPages.count
                        titleScrolledOut = page > 0
                        let paragraph = displayPages.indices.contains(page) ? displayPages[page].paragraph : 0
                        topParagraph = min(max(0, paragraph), max(0, paragraphs.count - 1))
                        scheduleSave()
                    },
                    onBoundary: { forward in
                        turnToChapter(forward: forward)
                    },
                    onCenterTap: {
                        if Date().timeIntervalSince(lastDPTap) < 0.45 { return }
                        withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
                    },
                    onDpTap: { count in
                        lastDPTap = Date()
                        if let marker = sortedMarkers.first(where: { $0.count == count }) {
                            openDpPanel(marker)
                        }
                    },
                    onCardTap: { paragraph in
                        if let marker = sortedMarkers.first(where: { $0.paragraph == paragraph }) {
                            openDpPanel(marker)
                        }
                    },
                    commentsContent: sortedMarkers.isEmpty ? nil : AnyView(
                        ChapterCommentsPage(
                            discussions: discussions,
                            markers: sortedMarkers,
                            paragraphs: paragraphs,
                            theme: theme,
                            client: session.client,
                            hasNext: index + 1 < chapters.count,
                            onOpen: { marker in openDpPanel(marker) },
                            onOpenAll: { showDpSheet = true },
                            onNextChapter: {
                                turnToChapter(forward: true)
                            },
                            onZoneTap: { x, width in
                                // 和卡片/按钮的点击错开：卡片会先设置 lastDPTap，这里就不再翻页
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                                    guard Date().timeIntervalSince(lastDPTap) >= 0.6 else { return }
                                    if x > width * 0.7 {
                                        turnToChapter(forward: true)
                                    } else if x < width * 0.3 {
                                        curlPageIndex = max(0, curlPageIndex - 1)
                                    } else {
                                        withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
                                    }
                                }
                            }
                        )
                    ),
                    onSizeChange: { size in
                        guard size.width > 1, size.height > 1 else { return }
                        if abs(size.width - curlViewSize.width) > 1 || abs(size.height - curlViewSize.height) > 1 {
                            curlViewSize = size
                        }
                    }
                )
                .task(id: "\(index)-\(displayPages.count)") {
                    syncCurlPage(displayPages)
                }
                .id("curl-\(index)-\(displayPages.count)-\(discussions.count)-\(dpMarkers.count)")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
        .ignoresSafeArea()
    }

    private func godCommentImage(_ comment: DpComment, width: CGFloat) -> UIImage? {
        guard width > 0 else { return nil }
        let renderer = ImageRenderer(content: GodCommentArtCard(comment: comment, theme: theme, width: width))
        renderer.scale = UIScreen.main.scale
        return renderer.uiImage
    }

    private func syncCurlPage(_ pages: [CurlPage]) {
        guard lastCurlChapter != index, !pages.isEmpty else { return }
        lastCurlChapter = index
        let titlePrefix = chapterTitle.isEmpty ? 0 : chapterTitle.count + 3
        let target = curlTargetOffset + titlePrefix
        let textPages = pages.enumerated().filter { $0.element.kind == .text }
        guard let match = textPages.last(where: { $0.element.start <= target }) ?? textPages.first else { return }
        let page = match.offset
        curlPageIndex = page
        chapterPage = page + 1
        chapterPageCount = pages.count
        titleScrolledOut = page > 0
        topParagraph = min(max(0, pages[page].paragraph), max(0, paragraphs.count - 1))
    }

    // MARK: - 正文

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: max(0, fontSize * paragraphSpacing)) {
                    Color.clear
                        .frame(height: 0)
                        .background(
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ScrollOffsetKey.self,
                                    value: geometry.frame(in: .named("reader")).minY
                                )
                            }
                        )
                    if !chapterTitle.isEmpty {
                        HStack(alignment: .center, spacing: 10) {
                            Text(chapterTitle)
                                .font(bodyFont(size: fontSize * titleScale).weight(.bold))
                                .foregroundStyle(theme.text)
                            if let titleMarker = dpMarkers.first(where: { $0.paragraph == -1 }) {
                                Button {
                                    lastDPTap = Date()
                                    dpPanelQuote = chapterTitle
                                    dpPanelTarget = titleMarker
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "text.bubble")
                                        Text("\(titleMarker.count)")
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(theme.text.opacity(0.65))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(theme.text.opacity(0.08), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .background(
                                    GeometryReader { geometry in
                                        Color.clear.preference(
                                            key: DPBubbleFrameKey.self,
                                            value: [-1: geometry.frame(in: .named("reader"))]
                                        )
                                    }
                                )
                                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in lastDPTap = Date() })
                            }
                        }
                        .padding(.leading, 30)
                        .padding(.top, 2)
                        .padding(.bottom, 4)
                        .id("title")
                    }
                    // 在正文第一行之前的神评论 / 本章说卡片，后端把段落序号标记成 -1
                    ForEach(dpCards.filter { $0.paragraph < 0 }) { card in
                        DpCardView(card: card, theme: theme, client: session.client, onRetry: { refreshParagraphComments() })
                    }
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { offset, paragraph in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(indented(paragraph))
                                .font(bodyFont(size: fontSize))
                                .lineSpacing(max(0, fontSize * (lineHeight - 1)))
                                .multilineTextAlignment(textAlignment == "center" ? .center : .leading)
                                .tracking(letterSpacing)
                                .foregroundStyle(theme.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let marker = dpMarkers.first(where: { $0.paragraph == offset }) {
                                Button {
                                    lastDPTap = Date()
                                    dpPanelQuote = paragraph
                                    dpPanelTarget = marker
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "text.bubble")
                                        Text("\(marker.count)")
                                    }
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(theme.text.opacity(0.8))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(theme.text.opacity(0.08), in: Capsule())
                                    .overlay(Capsule().strokeBorder(theme.text.opacity(0.10)))
                                }
                                .buttonStyle(.plain)
                                .background(
                                    GeometryReader { geometry in
                                        Color.clear.preference(
                                            key: DPBubbleFrameKey.self,
                                            value: [offset: geometry.frame(in: .named("reader"))]
                                        )
                                    }
                                )
                                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in lastDPTap = Date() })
                            }
                            ForEach(dpCards.filter { $0.paragraph == offset }) { card in
                                DpCardView(card: card, theme: theme, client: session.client, onRetry: { refreshParagraphComments() })
                            }
                            if let discussion = discussions.first(where: { $0.marker.paragraph == offset }),
                               let hot = discussion.hot {
                                GodCommentCard(comment: hot, theme: theme) {
                                    openDpPanel(discussion.marker)
                                }
                                .padding(.top, 2)
                            }
                        }
                        .id(offset)
                        .background(
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ParagraphOffsetKey.self,
                                    value: [offset: geometry.frame(in: .named("reader")).minY]
                                )
                            }
                        )
                        .contextMenu {
                            Button {
                                quickQuote = paragraph
                                showQuickNote = true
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
                    ForEach(dpCards.filter { $0.paragraph >= paragraphs.count }) { card in
                        DpCardView(card: card, theme: theme, client: session.client, onRetry: { refreshParagraphComments() })
                    }
                    if !sortedMarkers.isEmpty {
                        ChapterCommentsSection(
                            discussions: discussions,
                            markers: sortedMarkers,
                            paragraphs: paragraphs,
                            theme: theme,
                            client: session.client,
                            onOpen: { marker in openDpPanel(marker) },
                            onOpenAll: { showDpSheet = true }
                        )
                        .padding(.top, 10)
                    }
                    Button {
                        lastDPTap = Date()
                        Task { await loadChapter(index + 1) }
                    } label: {
                        Text(index + 1 < chapters.count ? "下一章 →" : "已是最后一章")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(theme.text.opacity(0.7))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 34)
                    }
                    .disabled(index + 1 >= chapters.count)
                }
                .id("chapter-\(index)")
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.18), value: index)
                .padding(.leading, leftPadding)
                .padding(.trailing, rightPadding)
                .padding(.top, topPadding)
                .padding(.bottom, 8 + bottomPadding)
            }
            .coordinateSpace(name: "reader")
            .onPreferenceChange(ParagraphOffsetKey.self) { values in
                updateTopParagraph(values)
            }
            .onPreferenceChange(ScrollOffsetKey.self) { y in
                handleScroll(y)
            }
            .onPreferenceChange(DPBubbleFrameKey.self) { frames in
                dpBubbleFrames = frames
            }
            .gesture(
                SpatialTapGesture().onEnded { value in
                    handleTap(at: value.location)
                }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 40)
                    .onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        guard abs(dx) > 60, abs(dx) > abs(dy) * 1.5 else { return }
                        if dx < 0 {
                            if pageMode {
                                pageForward()
                            } else if index + 1 < chapters.count {
                                Haptics.tap()
                                Task { await loadChapter(index + 1) }
                            }
                        } else {
                            if pageMode {
                                pageBackward()
                            } else if index > 0 {
                                Haptics.tap()
                                Task { await loadChapter(index - 1) }
                            }
                        }
                    }
            )
            .onChange(of: restoreTarget) { target in
                guard let target else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    if target < 0 {
                        proxy.scrollTo("title", anchor: .top)
                    } else {
                        proxy.scrollTo(target, anchor: .top)
                    }
                    restoreTarget = nil
                }
            }
        }
    }

    // MARK: - 覆盖控制条

    private var chrome: some View {
        VStack {
            if showChrome {
                topBar.transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
            if showChrome {
                bottomBar.transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showChrome)
    }

    private var smallChapterTitleVisible: Bool {
        if turnMode != "scroll" { return chapterPage > 1 }
        return titleScrolledOut
    }

    private var chapterHUD: some View {
        Button { dismiss() } label: {
            Text(chapterTitle)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(theme.text.opacity(0.62))
                .padding(.leading, leftPadding + 30)
            .padding(.trailing, 10)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .shadow(color: theme.background.opacity(0.6), radius: 2)
        }
        .buttonStyle(.plain)
    }

    private var pageHUD: some View {
        Text("\(displayedPage)/\(max(1, chapterPageCount))")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(theme.text.opacity(0.55))
            .padding(.horizontal, 16)
    }

    private var percentHUD: some View {
        Text("\(Int(progressFraction * 100))%")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(theme.text.opacity(0.55))
            .padding(.horizontal, 16)
    }

    private func hudAlignment(_ value: String) -> Alignment {
        switch value {
        case "center": return .top
        case "trailing": return .topTrailing
        default: return .topLeading
        }
    }

    private func hudBottomAlignment(_ value: String) -> Alignment {
        switch value {
        case "center": return .bottom
        case "trailing": return .bottomTrailing
        default: return .bottomLeading
        }
    }

    private var displayedPage: Int {
        if turnMode != "scroll" { return min(max(1, chapterPage), max(1, chapterPageCount)) }
        guard !pageStarts.isEmpty else { return 1 }
        let offset = joinedOffset(ofParagraph: topParagraph)
        let page = pageStarts.lastIndex(where: { $0 <= offset }) ?? 0
        return min(pageStarts.count, page + 1)
    }

    private func joinedOffset(ofParagraph paragraph: Int) -> Int {
        let count = max(0, min(paragraph, paragraphs.count))
        return paragraphs.prefix(count).reduce(0) { $0 + $1.count } + max(0, count - 1)
    }

    private func refreshPageStats() {
        guard !paragraphs.isEmpty else {
            pageStarts = []
            chapterPageCount = 1
            return
        }
        let config = CurlPageConfig(
            fontSize: fontSize,
            lineHeight: lineHeight,
            paragraphSpacing: paragraphSpacing,
            firstLineIndent: firstLineIndent,
            alignment: textAlignment,
            fontName: fontName,
            theme: theme
        )
        let width = max(160, UIScreen.main.bounds.width - leftPadding - rightPadding - 8)
        let height = max(200, UIScreen.main.bounds.height - 250)
        let layout = CurlPaginator.layout(
            text: paragraphs.joined(separator: "\n"),
            size: CGSize(width: width, height: height),
            config: config
        )
        pageStarts = layout.pages.map(\.start)
        chapterPageCount = max(1, layout.pages.count)
        chapterPage = min(chapterPage, chapterPageCount)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(book.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(chapters.isEmpty ? chapterTitle : "\(showingCache ? "离线 · " : "")\(chapterTitle) · \(index + 1)/\(chapters.count)")
                    .font(.caption)
                    .opacity(0.6)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                Task { await addBookmark() }
            } label: {
                Image(systemName: "bookmark")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            Menu {
                Button {
                    showSearch = true
                } label: {
                    Label("正文查找", systemImage: "magnifyingglass")
                }
                Button {
                    showDpSheet = true
                } label: {
                    Label("段评", systemImage: "text.bubble")
                }
                if !dpMarkers.isEmpty || !dpCards.isEmpty {
                    Button {
                        showDiscussSheet = true
                    } label: {
                        Label("神评论 / 本章说", systemImage: "text.bubble")
                    }
                }
                Button {
                    showNotes = true
                } label: {
                    Label("笔记", systemImage: "note.text")
                }
                Button {
                    Task { await cacheNextChapters(count: 20) }
                } label: {
                    Label("缓存后 20 章", systemImage: "arrow.down.circle")
                }
                Button {
                    Task { await findSources() }
                } label: {
                    Label("换源", systemImage: "arrow.left.arrow.right")
                }
                Button {
                    toggleConvert()
                } label: {
                    Label(convertMode == "tw" ? "转回简体" : "繁体转换", systemImage: "character.book.closed")
                }
                Menu {
                    if sourceLines.isEmpty {
                        Button("检测书源线路") { Task { await refreshSourceLines(announce: true) } }
                    } else {
                        ForEach(sourceLines) { line in
                            Button(lineTitle(line)) {
                                Task { await switchLine(line) }
                            }
                        }
                        Divider()
                        Button("重新检测延迟") { Task { await refreshSourceLines(announce: true) } }
                    }
                } label: {
                    Label(
                        sourceLines.isEmpty
                            ? "检测书源线路"
                            : "线路检测 · \(sourceLines.count) 条",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                }
                Divider()
                Button {
                    openWebReader()
                } label: {
                    Label("在浏览器打开（换源等高级功能）", systemImage: "safari")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
        }
        .foregroundStyle(theme.text)
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .panghuGlass(cornerRadius: 24)
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(theme.text.opacity(0.08)))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Text("\(displayedPage)/\(max(1, chapterPageCount))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(theme.text.opacity(0.6))
                ReadingProgressBar(value: progressFraction)
                    .frame(maxWidth: .infinity)
                Text("\(Int(progressFraction * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(theme.text.opacity(0.6))
            }
            HStack {
                Button { Task { await loadChapter(index - 1) } } label: {
                    Label("上一章", systemImage: "chevron.left")
                }
                .disabled(index <= 0)
                Spacer()
                Button { showTOC = true } label: {
                    Label("目录", systemImage: "list.bullet")
                }
                Spacer()
                Button { showAppearance = true } label: {
                    Label("外观", systemImage: "circle.lefthalf.filled")
                }
                Spacer()
                Button { showSettings = true } label: {
                    Label("设置", systemImage: "textformat.size")
                }
                Spacer()
                Button { Task { await loadChapter(index + 1) } } label: {
                    Label("下一章", systemImage: "chevron.right")
                }
                .disabled(index + 1 >= chapters.count)
            }
            .font(.system(size: 13, weight: .medium))
            .labelStyle(.vstack)
            .foregroundStyle(theme.text)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .panghuGlass(cornerRadius: 26)
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(theme.text.opacity(0.08)))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }

    private func refreshSourceLines(announce: Bool = false) async {
        guard let client = session.client else { return }
        if book.origin.isEmpty || book.origin.hasPrefix("local://") {
            if announce { notice = "本地书籍没有书源线路" }
            return
        }
        guard let result = try? await client.sourceLines(url: book.origin) else {
            if announce { notice = "检测失败：书源线路接口没有返回数据" }
            return
        }
        sourceLines = result.lines
        currentLineURL = result.current
        guard !result.lines.isEmpty else {
            if announce { notice = "这个书源没有内置线路，只能走默认地址" }
            return
        }
        if announce {
            let detail = result.lines
                .map { $0.ok ? "\($0.name) \($0.latency)ms" : "\($0.name) 超时" }
                .joined(separator: "、")
            notice = "共 \(result.lines.count) 条线路：\(detail)"
        }
        let usable = result.lines.filter { $0.ok && $0.latency > 0 }.sorted { $0.latency < $1.latency }
        if let best = usable.first, best.url != result.current {
            try? await client.setSourceLine(url: book.origin, lineURL: best.url)
            currentLineURL = best.url
            lineNotice = "已切到低延迟线路：\(best.name)（\(best.latency)ms）"
            refreshParagraphComments()
        }
    }

    private func lineTitle(_ line: SourceLine) -> String {
        let latency = line.ok ? "\(line.latency)ms" : "超时"
        let mark = line.url == currentLineURL ? " ✓" : ""
        return "\(line.name) · \(latency)\(mark)"
    }

    private func switchLine(_ line: SourceLine) async {
        guard let client = session.client else { return }
        do {
            try await client.setSourceLine(url: book.origin, lineURL: line.url)
            currentLineURL = line.url
            lineNotice = "已切换线路：\(line.name)"
            refreshParagraphComments()
        } catch {
            lineNotice = error.localizedDescription
        }
    }

    // MARK: - 行为

    private func handleTap(at point: CGPoint) {
        // 气泡、神评论卡片、「下一章」都是正文里的按钮，和 ScrollView 的同步手势
        // 谁先响应并不确定。延后一小会儿再判断：按钮动作会先设置 lastDPTap，
        // 命中就直接放弃翻页/呼出菜单。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard Date().timeIntervalSince(lastDPTap) >= 0.6 else { return }
            // 坐标兜底：气泡可能出现在任何位置，命中气泡只开段评。
            for rect in dpBubbleFrames.values where rect.insetBy(dx: -10, dy: -10).contains(point) {
                return
            }
            let x = point.x
            let width = UIScreen.main.bounds.width
            if x < width * 0.3 {
                if pageMode {
                    pageBackward()
                } else if index > 0 {
                    Task { await loadChapter(index - 1) }
                }
            } else if x > width * 0.7 {
                if pageMode {
                    pageForward()
                } else if index + 1 < chapters.count {
                    Task { await loadChapter(index + 1) }
                }
            } else {
                showChrome.toggle()
            }
        }
    }

    /// 按页翻动：把视口下方最近的段落顶到顶部，约等于翻一页。
    private func bodyFont(size: Double) -> Font {
        fontName.isEmpty ? .system(size: size) : .custom(fontName, size: size)
    }

    private func indented(_ paragraph: String) -> String {
        let count = max(0, min(2, Int(firstLineIndent.rounded())))
        return String(repeating: "　", count: count) + paragraph
    }

    private func capturePageSnapshot() -> UIImage? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) else { return nil }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        return renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }

    private func playTurn(_ snapshot: UIImage, forward: Bool) {
        guard turnMode != "none" else { return }
        turnSnapshot = snapshot
        turnForward = forward
        turnOffset = 0
        turnRotation = 0
        turnOpacity = 1
        let width = UIScreen.main.bounds.width
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            withAnimation(.easeInOut(duration: 0.38)) {
                switch turnMode {
                case "cover":
                    turnOffset = forward ? -width : width
                    turnOpacity = 0.12
                case "slide":
                    turnOffset = forward ? -width : width
                case "curl":
                    turnRotation = forward ? -78 : 78
                    turnOffset = forward ? -width * 0.35 : width * 0.35
                    turnOpacity = 0.18
                default:
                    turnOpacity = 0
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
                turnSnapshot = nil
            }
        }
    }

    private func pageForward() {
        Haptics.tap()
        let snapshot = pageMode ? capturePageSnapshot() : nil
        let viewport = UIScreen.main.bounds.height
        let candidates = offsetsBox.values
            .filter { $0.value > viewport * 0.72 }
            .sorted { $0.value < $1.value }
        if let next = candidates.first?.key, next != topParagraph {
            restoreTarget = next
        } else if index + 1 < chapters.count {
            Task { await loadChapter(index + 1) }
        }
        if let snapshot { playTurn(snapshot, forward: true) }
    }

    private func pageBackward() {
        Haptics.tap()
        let snapshot = pageMode ? capturePageSnapshot() : nil
        let viewport = UIScreen.main.bounds.height
        let candidates = offsetsBox.values
            .filter { $0.value < -viewport * 0.35 }
            .sorted { $0.value > $1.value }
        if let previous = candidates.first?.key {
            restoreTarget = previous
        } else if index > 0 {
            Task { await loadChapter(index - 1) }
        }
        if let snapshot { playTurn(snapshot, forward: false) }
    }

    private func updateTopParagraph(_ values: [Int: CGFloat]) {
        // 段落位置只存进不参与渲染的盒子：每次滚动都写 @State 会让整个正文重新求值
        offsetsBox.values = values
        let visible = values.filter { $0.value <= 140 && $0.value > -500 }
        let candidate = visible.max { $0.value < $1.value }?.key ?? values.min { $0.value < $1.value }?.key
        guard let candidate, candidate != topParagraph else { return }
        topParagraph = candidate
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            saveProgress()
        }
    }

    private func saveProgress(force: Bool = false) {
        guard let client = session.client, !chapters.isEmpty else { return }
        let position = paragraphs.prefix(topParagraph).reduce(0) { $0 + $1.count }
        Task {
            _ = try? await client.saveProgress(book: book, index: index, position: position, chapterTitle: chapterTitle)
        }
    }

    private func characterOffset(of paragraph: Int) -> Int {
        paragraphs.prefix(max(0, min(paragraph, paragraphs.count))).reduce(0) { $0 + $1.count }
    }

    private func paragraphIndex(for offset: Int) -> Int {
        var accumulated = 0
        for (i, paragraph) in paragraphs.enumerated() {
            accumulated += paragraph.count
            if accumulated >= offset { return i }
        }
        return max(0, paragraphs.count - 1)
    }

    private func loadChapters() async {
        guard let client = session.client else { return }
        loading = true
        error = nil
        do {
            chapters = try await client.chapters(book: book)
            if chapters.isEmpty, let cached = ReaderCache.loadTOC(bookUrl: book.bookUrl) {
                chapters = cached
            }
            guard !chapters.isEmpty else {
                self.error = "这本书的目录是空的，书源可能暂时不可用"
                loading = false
                return
            }
            ReaderCache.saveTOC(bookUrl: book.bookUrl, chapters: chapters)
            var target = min(max(0, startChapter ?? book.durChapterIndex), max(0, chapters.count - 1))
            if startChapter != nil {
                await loadChapter(target, restorePosition: 0, restoring: false)
            } else if let latest = try? await client.bookProgress(book: book),
                      latest.index != target || latest.position != book.durChapterPos {
                // 打开时先以服务端最新进度为准（另一台设备可能刚读过）
                target = lowestPaced(latest.index, chapters.count)
                await loadChapter(target, restorePosition: latest.position, restoring: true)
                if latest.index != book.durChapterIndex {
                    showSyncBanner("已跟随最新进度：第 \(target + 1) 章")
                }
            } else {
                await loadChapter(target, restorePosition: book.durChapterPos, restoring: true)
            }
            startPolling()
        } catch {
            if let cached = ReaderCache.loadTOC(bookUrl: book.bookUrl), !cached.isEmpty {
                chapters = cached
                showingCache = true
                notice = "网络不可用，已使用本地缓存的目录"
                let target = min(max(0, book.durChapterIndex), cached.count - 1)
                await loadChapter(target, restorePosition: book.durChapterPos, restoring: true)
                startPolling()
            } else {
                self.error = error.localizedDescription
                loading = false
            }
        }
    }

    private func lowestPaced(_ value: Int, _ count: Int) -> Int {
        min(max(0, value), max(0, count - 1))
    }

    private func loadChapter(_ target: Int, restorePosition: Int? = nil, restoring: Bool = false) async {
        guard let client = session.client, !chapters.isEmpty else { return }
        // 连点目录/翻页时只认第一次，避免两个异步结果互相覆盖
        guard !loadingChapter else { return }
        loadingChapter = true
        defer { loadingChapter = false }
        let next = lowestPaced(target, chapters.count)
        if !restoring, next != index { pendingChapters += 1 }
        loading = true
        if let cached = ReaderCache.loadChapter(bookUrl: book.bookUrl, index: next) {
            index = next
            showingCache = false
            titleScrolledOut = false
            applyContent(cached.text)
            topParagraph = 0
            loading = false
            let offset = restorePosition ?? (restoring ? book.durChapterPos : 0)
            if turnMode == "curl" {
                curlTargetOffset = offset
                lastCurlChapter = -1
                curlPageIndex = 0
            }
            restoreTarget = offset > 0 ? (paragraphIndex(for: offset) > 0 ? paragraphIndex(for: offset) : -1) : -1
            if offset == 0 { saveProgress(force: true) }
            startPreload(after: next)
            return
        }
        do {
            let text = try await client.content(book: book, index: next, convert: convertMode.isEmpty ? nil : convertMode)
            let title = chapters.indices.contains(next) ? chapters[next].title : ""
            ReaderCache.saveChapter(bookUrl: book.bookUrl, index: next, title: title, text: text)
            index = next
            showingCache = false
            titleScrolledOut = false
            applyContent(text)
            let offset = restorePosition ?? (restoring ? book.durChapterPos : 0)
            topParagraph = 0
            loading = false
            if turnMode == "curl" {
                curlTargetOffset = offset
                lastCurlChapter = -1
                curlPageIndex = 0
            }
            if offset > 0 {
                // 先还原到上次位置；如果还在第一段，就保留大章节标题，
                // 否则开头只剩正文、章节名被滚出屏幕。
                let paragraph = paragraphIndex(for: offset)
                restoreTarget = paragraph > 0 ? paragraph : -1
            } else {
                // 新章节必须回到顶部（连章节标题一起），否则会停在上一章的滚动位置
                restoreTarget = -1
                saveProgress(force: true)
            }
            startPreload(after: next)
        } catch {
            if let cached = ReaderCache.loadChapter(bookUrl: book.bookUrl, index: next) {
                Diagnostics.shared.record("CACHE", "第 \(next + 1) 章使用本地缓存")
                index = next
                applyContent(cached.text)
                topParagraph = 0
                loading = false
                showingCache = true
                restoreTarget = restoreTarget ?? -1
                notice = "网络不可用，已显示本地缓存的本章"
                return
            }
            if paragraphs.isEmpty {
                self.error = error.localizedDescription
            } else {
                notice = "本章加载失败：\(error.localizedDescription)"
            }
            loading = false
        }
    }

    private func applyContent(_ text: String) {
        paragraphs = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        refreshPageStats()
        dpMarkers = []
        dpCards = []
        discussions = []
        discussionsFetchedChapter = -1
        discussionsLoadedChapter = -1
        refreshParagraphComments()
        if paragraphs.isEmpty {
            notice = "本章内容为空，可能是书源没有返回正文"
        }
    }

    private func openDpPanel(_ marker: DpMarker) {
        lastDPTap = Date()
        if marker.paragraph < 0 {
            dpPanelQuote = chapterTitle
        } else if paragraphs.indices.contains(marker.paragraph) {
            dpPanelQuote = paragraphs[marker.paragraph]
        } else {
            dpPanelQuote = ""
        }
        dpPanelTarget = marker
    }

    /// 取本章评论最多的 3 段，分别拉热门评论：
    /// 点赞最高的一条作为「神评论」贴在对应段落后面，其余汇总到章末「本章说」。
    private func fetchChapterComments(_ markers: [DpMarker], force: Bool = false) {
        guard let client = session.client else {
            discussionsLoadedChapter = index
            return
        }
        if !force, discussionsFetchedChapter == index { return }
        let targets = markers
            .filter { $0.paragraph >= 0 }
            .sorted { $0.count > $1.count }
            .prefix(3)
            .sorted { $0.paragraph < $1.paragraph }
        guard !targets.isEmpty else {
            discussionsLoadedChapter = index
            return
        }
        discussionsFetchedChapter = index
        let chapter = index
        let currentBook = book
        let list = Array(targets)
        Task {
            var results: [ParagraphDiscussion] = []
            for marker in list {
                guard chapter == index else { return }
                guard let panel = try? await client.paragraphCommentPanel(
                    book: currentBook,
                    index: chapter,
                    paragraph: marker.paragraph,
                    limit: 6,
                    sort: "hot"
                ) else { continue }
                let comments = panel.comments.filter { !$0.content.isEmpty }
                guard !comments.isEmpty else { continue }
                results.append(ParagraphDiscussion(marker: marker, comments: comments))
                guard chapter == index else { return }
                discussions = results.sorted { $0.marker.paragraph < $1.marker.paragraph }
            }
            if chapter == index {
                discussionsLoadedChapter = chapter
            }
        }
    }

    /// 向下滚动累积到一定距离就收起控制条，往上滑再出现；点屏幕中间也能手动切换。
    private func handleScroll(_ y: CGFloat) {
        defer { lastScrollY = y }
        lastScrollAt = Date()
        let out = y < -34
        if out != titleScrolledOut { titleScrolledOut = out }
        guard lastScrollY != 0 else { return }
        let delta = y - lastScrollY
        if delta < -6 {
            scrollDownAccum += -delta
            scrollUpAccum = 0
            if scrollDownAccum > 56, showChrome {
                scrollDownAccum = 0
                DispatchQueue.main.async {
                    withAnimation(.easeInOut(duration: 0.2)) { showChrome = false }
                }
            }
        } else if delta > 6 {
            scrollUpAccum += delta
            scrollDownAccum = 0
            if scrollUpAccum > 26, !showChrome {
                scrollUpAccum = 0
                DispatchQueue.main.async {
                    withAnimation(.easeInOut(duration: 0.2)) { showChrome = true }
                }
            }
        }
    }

    private func refreshParagraphComments() {
        guard let client = session.client else {
            discussionsLoadedChapter = index
            return
        }
        let currentBook = book
        let chapter = index
        if let cached = ReaderCache.loadDP(bookUrl: book.bookUrl, index: chapter) {
            dpMarkers = cached.markers
            dpCards = cached.cards
            if !cached.markers.isEmpty { fetchChapterComments(sortedMarkers) }
        }
        Task {
            let result = (try? await client.paragraphComments(book: currentBook, index: chapter))
            if chapter == index, let result {
                if !result.markers.isEmpty || !result.cards.isEmpty {
                    dpMarkers = result.markers
                    dpCards = result.cards
                    ReaderCache.saveDP(bookUrl: currentBook.bookUrl, index: chapter, markers: result.markers, cards: result.cards)
                    if !result.markers.isEmpty { fetchChapterComments(sortedMarkers) }
                } else if dpMarkers.isEmpty {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if chapter == index,
                       let retry = try? await client.paragraphComments(book: currentBook, index: chapter),
                       !retry.markers.isEmpty || !retry.cards.isEmpty {
                        dpMarkers = retry.markers
                        dpCards = retry.cards
                        ReaderCache.saveDP(bookUrl: currentBook.bookUrl, index: chapter, markers: retry.markers, cards: retry.cards)
                        if !retry.markers.isEmpty { fetchChapterComments(sortedMarkers) }
                    }
                }
            }
            if chapter == index, dpMarkers.isEmpty {
                discussionsLoadedChapter = chapter
            }
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let client = session.client else { return }
                if let latest = try? await client.bookProgress(book: book),
                   latest.index != index,
                   latest.updatedAt > book.durChapterTime {
                    await loadChapter(latest.index, restorePosition: latest.position, restoring: true)
                }
                // SSE 断了就借轮询顺手重连，保证网页端进度仍能实时推过来
                if !stream.isRunning {
                    startProgressStream()
                }
            }
        }
    }

    /// 实时进度推送：网页端写入后立即跟到同一章。
    private func startProgressStream() {
        guard let base = session.baseURL else { return }
        stream.start(baseURL: base, token: session.token) { progress in
            handleRemote(progress)
        }
    }

    private func handleRemote(_ progress: Progress) {
        guard progress.bookUrl == book.bookUrl else { return }
        guard progress.device != "app:ios" else { return }
        let label = progress.device.hasPrefix("app") ? "手机端" : "网页端"
        Diagnostics.shared.record("SYNC", "收到\(label)进度 index=\(progress.index) pos=\(progress.position)")
        if progress.index != index {
            showSyncBanner("已同步\(label)进度：第 \(progress.index + 1) 章")
            Task { await loadChapter(progress.index, restorePosition: progress.position, restoring: true) }
            return
        }
        // 同一章：只有用户已经停手几秒才跟随，避免打断正在读的人
        guard Date().timeIntervalSince(lastScrollAt) > 3 else { return }
        let target = paragraphIndex(for: progress.position)
        guard target != topParagraph else { return }
        showSyncBanner("已同步\(label)阅读位置")
        restoreTarget = target
    }

    private func showSyncBanner(_ text: String) {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { syncBanner = text }
        bannerTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { syncBanner = nil }
        }
    }

    private func flushReadingTime() {
        guard let client = session.client, readSeconds >= 60, !chapters.isEmpty else { return }
        let seconds = readSeconds
        let chaptersRead = pendingChapters
        readSeconds = 0
        pendingChapters = 0
        Task {
            try? await client.saveReadingTime(bookUrl: book.bookUrl, seconds: seconds, chapters: chaptersRead)
        }
    }

    private func toggleSpeech() {
        if speaking {
            synthesizer.stopSpeaking(at: .immediate)
            speaking = false
            return
        }
        let text = paragraphs.dropFirst(topParagraph).joined(separator: "\n")
        guard !text.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.48
        synthesizer.speak(utterance)
        speaking = true
    }

    private func addBookmark() async {
        guard let client = session.client else { return }
        do {
            try await client.saveBookmark(book: book, index: index, title: chapterTitle)
            Haptics.success()
            notice = "已加入书签"
        } catch {
            Haptics.warning()
            notice = error.localizedDescription
        }
    }

    /// 从本章第一页往回翻：加载上一章，并直接落到上一章的最后一页（本章说）。
    private func goToPreviousChapterComments() async {
        guard index > 0 else { return }
        let target = index - 1
        await loadChapter(target)
        guard index == target else { return }
        // 等本章段评/神评论加载完，避免先看到占位列表、再闪回正文、再闪出卡片
        for _ in 0..<40 {
            if discussionsLoadedChapter == target { break }
            if index != target { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard index == target else { return }
        // 阻止 syncCurlPage 把这页又复位到章节开头
        lastCurlChapter = index
        curlPageIndex = -1
    }

    /// 跨章节的翻页动画：盖住当前页 → 加载相邻章节 → 卷页揭开。
    private func turnToChapter(forward: Bool) {
        guard !loadingChapter else { return }
        Haptics.tap()
        chapterTurnForward = forward
        chapterTurnSnapshot = capturePageSnapshot()
        chapterTurnOffset = 0
        chapterTurnRotation = 0
        chapterTurnOpacity = 1

        Task {
            if forward {
                await loadChapter(index + 1)
            } else {
                await goToPreviousChapterComments()
            }
            // 给 SwiftUI 一帧时间把新章节的页面放好，再揭开
            try? await Task.sleep(nanoseconds: 140_000_000)
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.32)) {
                    chapterTurnOffset = forward ? -UIScreen.main.bounds.width : UIScreen.main.bounds.width
                    chapterTurnRotation = forward ? -78 : 78
                    chapterTurnOpacity = 0.12
                }
            }
            try? await Task.sleep(nanoseconds: 360_000_000)
            await MainActor.run {
                chapterTurnSnapshot = nil
                chapterTurnOffset = 0
                chapterTurnRotation = 0
                chapterTurnOpacity = 1
            }
        }
    }

    private func startPreload(after chapter: Int) {
        guard !chapters.isEmpty else { return }
        preloadTask?.cancel()
        let isLocal = book.origin.hasPrefix("local://") || book.bookUrl.hasPrefix("local://")
        let count = isLocal ? 20 : 5
        let start = chapter + 1
        let end = min(chapters.count, start + count)
        guard end > start, let client = session.client else { return }
        let currentBook = book
        let titles = chapters
        preloadTask = Task {
            for target in start..<end {
                if Task.isCancelled { return }
                if ReaderCache.loadChapter(bookUrl: currentBook.bookUrl, index: target) == nil {
                    if let text = try? await client.content(book: currentBook, index: target, convert: nil) {
                        let title = titles.indices.contains(target) ? titles[target].title : ""
                        ReaderCache.saveChapter(bookUrl: currentBook.bookUrl, index: target, title: title, text: text)
                    }
                }
                if Task.isCancelled { return }
                if let dp = try? await client.paragraphComments(book: currentBook, index: target),
                   !dp.markers.isEmpty || !dp.cards.isEmpty {
                    ReaderCache.saveDP(bookUrl: currentBook.bookUrl, index: target, markers: dp.markers, cards: dp.cards)
                }
            }
        }
    }

    /// 三点菜单里的「缓存后 20 章」：只把正文下载到本机，不碰后端缓存。
    private func cacheNextChapters(count: Int = 20) async {
        guard session.client != nil, !chapters.isEmpty else { return }
        let start = index
        let end = min(chapters.count, start + count)
        guard end > start else { return }
        showSyncBanner("正在缓存后 \(end - start) 章…")
        await downloadOfflineChapters(count: count)
    }

    /// 把从当前章开始的 N 章抓到本地，供断网时阅读。
    private func downloadOfflineChapters(count: Int) async {
        guard let client = session.client, !chapters.isEmpty else { return }
        let start = index
        let end = min(chapters.count, start + count)
        guard end > start else { return }
        var done = 0
        for chapterIndex in start..<end {
            do {
                let text = try await client.content(book: book, index: chapterIndex, convert: nil)
                let title = chapters.indices.contains(chapterIndex) ? chapters[chapterIndex].title : ""
                ReaderCache.saveChapter(bookUrl: book.bookUrl, index: chapterIndex, title: title, text: text)
                done += 1
                showSyncBanner("离线缓存 \(done)/\(end - start) 章")
            } catch {
                notice = "离线缓存中断：\(error.localizedDescription)（已完成 \(done) 章）"
                return
            }
        }
        notice = "已缓存 \(done) 章到本地，断网也能读"
        Diagnostics.shared.record("CACHE", "离线下载 \(done) 章（第 \(start + 1) 章起）")
    }

    private func openWebReader() {
        guard let client = session.client, let url = client.readerWebURL(book: book) else { return }
        openURL(url)
    }

    private func findSources() async {
        guard let client = session.client else { return }
        if book.origin.hasPrefix("local://") {
            notice = "本地书籍不需要换源"
            return
        }
        sourceCandidates = []
        showSourceSwitch = true
        sourceLoading = true
        do {
            sourceCandidates = try await client.availableSources(
                name: book.name,
                author: book.author,
                origin: book.origin
            )
            if sourceCandidates.isEmpty {
                notice = "其它书源里没找到同名书"
            }
        } catch {
            notice = error.localizedDescription
        }
        sourceLoading = false
    }

    private func switchTo(_ candidate: SwitchCandidate) async {
        guard let client = session.client else { return }
        sourceLoading = true
        do {
            let switched = try await client.switchSource(
                bookUrl: book.bookUrl,
                newUrl: candidate.bookUrl,
                bookSourceUrl: candidate.origin
            )
            book = switched
            chapters = try await client.chapters(book: switched)
            showSourceSwitch = false
            let target = min(max(0, switched.durChapterIndex), max(0, chapters.count - 1))
            await loadChapter(target, restorePosition: switched.durChapterPos, restoring: true)
            notice = "已切换到「\(candidate.originName)」"
        } catch {
            notice = error.localizedDescription
        }
        sourceLoading = false
    }

    private func toggleConvert() {
        let position = paragraphs.prefix(topParagraph).reduce(0) { $0 + $1.count }
        convertMode = convertMode == "tw" ? "cn" : "tw"
        Task { await loadChapter(index, restorePosition: position, restoring: false) }
    }
}

private final class OffsetsBox {
    var values: [Int: CGFloat] = [:]
}

private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct ParagraphOffsetKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

private struct DPBubbleFrameKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

enum ReaderTheme: String, CaseIterable, Identifiable {
    case paper, paper1, paper2, mist, leaf, preset1, preset2, preset3, preset4, white, green, gray, lilac, dark
    var id: String { rawValue }
    var name: String {
        switch self {
        case .paper: return "米黄"
        case .paper1: return "旧纸"
        case .paper2: return "牛皮纸"
        case .mist: return "远山"
        case .leaf: return "疏枝"
        case .preset1: return "预设1"
        case .preset2: return "预设2"
        case .preset3: return "预设3"
        case .preset4: return "预设4"
        case .white: return "白纸"
        case .green: return "浅绿"
        case .gray: return "灰调"
        case .lilac: return "淡紫"
        case .dark: return "夜间"
        }
    }
    var background: Color {
        switch self {
        case .paper: return Color(red: 0.953, green: 0.914, blue: 0.824)
        case .paper1: return Color(red: 0.949, green: 0.914, blue: 0.835)
        case .paper2: return Color(red: 0.906, green: 0.863, blue: 0.753)
        case .mist: return Color(red: 0.898, green: 0.922, blue: 0.937)
        case .leaf: return Color(red: 0.914, green: 0.922, blue: 0.875)
        case .preset1: return Color(red: 0.95, green: 0.93, blue: 0.86)
        case .preset2: return Color(red: 0.93, green: 0.89, blue: 0.78)
        case .preset3: return Color(red: 0.88, green: 0.91, blue: 0.92)
        case .preset4: return Color(red: 0.90, green: 0.90, blue: 0.84)
        case .white: return .white
        case .green: return Color(red: 0.902, green: 0.941, blue: 0.886)
        case .gray: return Color(red: 0.925, green: 0.925, blue: 0.925)
        case .lilac: return Color(red: 0.93, green: 0.88, blue: 0.95)
        case .dark: return Color(red: 0.055, green: 0.055, blue: 0.062)
        }
    }
    var backgroundImage: String? {
        switch self {
        case .paper1: return "ReaderPaper1"
        case .paper2: return "ReaderPaper2"
        case .mist: return "ReaderMist"
        case .leaf: return "ReaderLeaf"
        case .preset1: return "ReaderPreset1"
        case .preset2: return "ReaderPreset2"
        case .preset3: return "ReaderPreset3"
        case .preset4: return "ReaderPreset4"
        default: return nil
        }
    }

    var isDark: Bool { self == .dark }

    var hex: String {
        switch self {
        case .paper: return "#F3E9D2"
        case .paper1: return "#F2E9D5"
        case .paper2: return "#E7DCC0"
        case .mist: return "#E5EBEF"
        case .leaf: return "#E9EBDF"
        case .preset1: return "#F2EDDB"
        case .preset2: return "#EDE3C7"
        case .preset3: return "#E0E8EB"
        case .preset4: return "#E6E6D6"
        case .white: return "#FFFFFF"
        case .green: return "#E6F0E2"
        case .gray: return "#ECECEC"
        case .lilac: return "#EDE0F2"
        case .dark: return "#0E0E10"
        }
    }
    var text: Color {
        switch self {
        case .paper: return Color(red: 0.231, green: 0.184, blue: 0.141)
        case .paper1: return Color(red: 0.243, green: 0.196, blue: 0.149)
        case .paper2: return Color(red: 0.255, green: 0.204, blue: 0.149)
        case .mist: return Color(red: 0.243, green: 0.290, blue: 0.322)
        case .leaf: return Color(red: 0.227, green: 0.247, blue: 0.208)
        case .preset1: return Color(red: 0.20, green: 0.17, blue: 0.12)
        case .preset2: return Color(red: 0.20, green: 0.16, blue: 0.10)
        case .preset3: return Color(red: 0.14, green: 0.18, blue: 0.20)
        case .preset4: return Color(red: 0.16, green: 0.18, blue: 0.15)
        case .white: return Color(red: 0.14, green: 0.14, blue: 0.14)
        case .green: return Color(red: 0.17, green: 0.23, blue: 0.16)
        case .gray: return Color(red: 0.17, green: 0.17, blue: 0.17)
        case .lilac: return Color(red: 0.24, green: 0.17, blue: 0.25)
        case .dark: return Color(red: 0.85, green: 0.83, blue: 0.79)
        }
    }
}

private struct ChapterListView: View {
    let chapters: [Chapter]
    let current: Int
    let select: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var jump: Double = 0

    private var filtered: [Chapter] {
        guard !query.isEmpty else { return chapters }
        return chapters.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    private var targetIndex: Int {
        guard chapters.count > 1 else { return 0 }
        return min(chapters.count - 1, max(0, Int((jump * Double(chapters.count - 1)).rounded())))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                jumpHeader
                Divider()
                ScrollViewReader { proxy in
                    List(filtered) { chapter in
                        Button {
                            select(chapter.index)
                        } label: {
                            HStack {
                                Text(chapter.title)
                                    .font(.subheadline)
                                    .foregroundStyle(chapter.index == current ? Color.accentColor : .primary)
                                    .lineLimit(1)
                                Spacer()
                                if chapter.index == current {
                                    Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                                }
                            }
                        }
                        .listRowBackground(Color.clear)
                        .id(chapter.index)
                    }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            proxy.scrollTo(current, anchor: .center)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .toolbarBackground(.hidden, for: .navigationBar)
                .background {
                    Rectangle().fill(.clear)
                        .glassEffect(.regular, in: .rect(cornerRadius: 0))
                        .ignoresSafeArea()
                }
                .searchable(text: $query, prompt: "搜索章节")
            }
            .navigationTitle("目录 · \(chapters.count) 章")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                jump = chapters.count > 1 ? Double(current) / Double(chapters.count - 1) : 0
            }
        }
    }

    private var jumpHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("阅读进度").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("第 \(targetIndex + 1) 章").font(.caption).foregroundStyle(.secondary)
            }
            Slider(value: $jump, in: 0...1) { editing in
                if !editing {
                    select(targetIndex)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

struct ReaderAppearanceView: View {
    @Binding var fontSize: Double
    @Binding var lineHeight: Double
    @Binding var paragraphSpacing: Double
    @Binding var letterSpacing: Double
    @Binding var firstLineIndent: Double
    @Binding var textAlignment: String
    @Binding var themeRaw: String
    @Binding var turnMode: String
    @Binding var leftPadding: Double
    @Binding var rightPadding: Double
    @Binding var topPadding: Double
    @Binding var bottomPadding: Double
    let onApply: () -> Void
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var customBackgrounds = ReaderBackgroundStore.shared
    @AppStorage("reader.customBackground") private var customBackground = false
    @State private var photoItem: PhotosPickerItem?

    private let backgrounds: [ReaderTheme] = [.paper1, .paper2, .mist, .leaf, .preset1, .preset2, .preset3, .preset4, .lilac, .dark]
    private let turnModes: [(id: String, title: String, icon: String)] = [
        ("cover", "覆盖", "rectangle.on.rectangle"),
        ("slide", "滑动", "rectangle.portrait.and.arrow.forward"),
        ("curl", "仿真", "book.pages"),
        ("scroll", "滚动", "arrow.up.and.down"),
        ("none", "无动", "rectangle"),
    ]

    private var justified: Binding<Bool> {
        Binding(
            get: { textAlignment == "justify" },
            set: { textAlignment = $0 ? "justify" : "leading" }
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(.clear)
                .glassEffect(.regular, in: .rect(cornerRadius: 0))
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    section("快速排版") {
                        quickLayout
                    }
                    section("阅读背景") {
                        backgroundPicker
                    }
                    section("文字") {
                        textControls
                    }
                    section("翻页动画") {
                        turnPicker
                    }
                    section("正文边距") {
                        marginControls
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 34)
            }
        }
        
    }

    private var header: some View {
        ZStack {
            Text("阅读样式")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
            HStack {
                Spacer()
                Button("完成") { onApply(); dismiss() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    
            }
        }
        .padding(.top, 18)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            content()
                .padding(16)
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
        }
    }

    private var quickLayout: some View {
        VStack(spacing: 14) {
            HStack {
                Button { fontSize = max(10, fontSize - 1) } label: {
                    Image(systemName: "textformat.size.smaller")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 54, height: 54)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                Spacer()
                VStack(spacing: 2) {
                    Text("字号").font(.caption2).foregroundStyle(.secondary)
                    Text("\(Int(fontSize))").font(.system(size: 23, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(.primary)
                Spacer()
                Button { fontSize = min(40, fontSize + 1) } label: {
                    Image(systemName: "textformat.size.larger")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 54, height: 54)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(.primary)

            Divider().overlay(Color.primary.opacity(0.08))

            HStack {
                Text("行距").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 6) {
                    quickPreset("紧凑", value: 1.5)
                    quickPreset("标准", value: 1.9)
                    quickPreset("宽松", value: 2.2)
                }
            }

            Divider().overlay(Color.primary.opacity(0.08))

            Toggle(isOn: justified) {
                Text("两端对齐").font(.subheadline).foregroundStyle(.secondary)
            }
            .tint(Color(red: 0.32, green: 0.78, blue: 0.38))
        }
    }

    private func quickPreset(_ title: String, value: Double) -> some View {
        let active = abs(lineHeight - value) < 0.12
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) { lineHeight = value }
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var backgroundPicker: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(backgrounds) { theme in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            themeRaw = theme.rawValue
                            customBackground = false
                        }
                    } label: {
                    ZStack(alignment: .topTrailing) {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(theme.background)
                            .frame(height: 68)
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10)))
                        if themeRaw == theme.rawValue {
                            Image(systemName: "checkmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(theme.text)
                                .padding(6)
                        }
                        Text("文字")
                            .font(.caption2)
                            .foregroundStyle(theme.text)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .padding(8)
                    }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    customBackground = true
                } label: {
                    ZStack(alignment: .bottomLeading) {
                        if let image = customBackgrounds.image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 62, height: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        } else {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.primary.opacity(0.06))
                                .frame(width: 62, height: 46)
                                .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                        }
                        Text("自定义")
                            .font(.system(size: 9))
                            .foregroundStyle(.primary)
                            .padding(4)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(customBackground ? Color.accentColor : Color.clear, lineWidth: 2))
                }
                .buttonStyle(.plain)

                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label("从相册上传", systemImage: "photo.badge.plus")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                if customBackgrounds.image != nil {
                    Button("移除", role: .destructive) {
                        customBackgrounds.remove()
                        customBackground = false
                    }
                    .font(.caption)
                }
                Spacer()
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    customBackgrounds.save(data)
                    customBackground = true
                    themeRaw = "paper"
                }
                photoItem = nil
            }
        }
    }

    private var textControls: some View {
        VStack(spacing: 18) {
            sliderRow("字号", value: $fontSize, range: 10...40, display: "\(Int(fontSize))")
            sliderRow("字间距", value: $letterSpacing, range: 0...2, display: String(format: "%.2f", letterSpacing))
            sliderRow("行间距", value: Binding(
                get: { max(0, fontSize * (lineHeight - 1)) },
                set: { lineHeight = 1 + $0 / max(1, fontSize) }
            ), range: 0...30, display: "\(Int(fontSize * max(0, lineHeight - 1)))")
            sliderRow("段距", value: Binding(
                get: { paragraphSpacing * 2 },
                set: { paragraphSpacing = $0 / 2 }
            ), range: 0...4, display: String(format: "%.1f", paragraphSpacing * 2))
            HStack {
                Text("首行缩进").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(firstLineIndent)) 字").font(.caption).foregroundStyle(.secondary)
            }
            Slider(value: $firstLineIndent, in: 0...2, step: 1)
                .tint(.accentColor)
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, display: String) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text(display).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range)
                .tint(.accentColor)
        }
    }

    private var turnPicker: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                ForEach(turnModes, id: \.id) { mode in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { turnMode = mode.id }
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: mode.icon).font(.system(size: 19, weight: .medium))
                            Text(mode.title).font(.system(size: 10))
                        }
                        .foregroundStyle(turnMode == mode.id ? Color.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 58)
                        .background(turnMode == mode.id ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("当前模式按整屏翻页；左右滑动或点击左右三分之一区域翻页，点击中间区域打开菜单。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var marginControls: some View {
        VStack(spacing: 18) {
            sliderRow("左边距", value: $leftPadding, range: 0...40, display: "\(Int(leftPadding))")
            sliderRow("右边距", value: $rightPadding, range: 0...40, display: "\(Int(rightPadding))")
            sliderRow("上边距", value: $topPadding, range: 0...60, display: "\(Int(topPadding))")
            sliderRow("下边距", value: $bottomPadding, range: 0...60, display: "\(Int(bottomPadding))")
        }
    }
}

private struct ReaderSettingsView: View {
    @Binding var fontSize: Double
    @Binding var lineHeight: Double
    @Binding var themeRaw: String
    @Binding var turnMode: String
    @Binding var firstLineIndent: Double
    @Binding var textAlignment: String
    @Binding var convertMode: String
    @Binding var titleScale: Double
    @Binding var fontName: String
    @Binding var showChapterHUD: Bool
    @Binding var chapterHUDAlign: String
    @Binding var showPageHUD: Bool
    @Binding var pageHUDAlign: String
    @Binding var showPercentHUD: Bool
    @Binding var percentHUDAlign: String
    @Binding var paragraphSpacing: Double
    @Binding var letterSpacing: Double
    @Binding var horizontalPadding: Double
    @Binding var screenOrientation: String
    @Binding var keepScreenAwake: Bool
    @Binding var hideHomeIndicator: Bool
    @Binding var hideStatusBar: Bool
    @Binding var showBrightnessControl: Bool
    @Binding var followSystemBrightness: Bool
    @Binding var brightness: Double
    let onApply: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("屏幕方向", selection: $screenOrientation) {
                        ForEach(ReaderOrientation.allCases) { option in
                            Text(option.title).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.menu)

                    Toggle("阅读时不自动锁屏", isOn: $keepScreenAwake)
                    Toggle("阅读时隐藏小横条", isOn: $hideHomeIndicator)
                    Toggle("隐藏状态栏", isOn: $hideStatusBar)
                    Toggle("显示亮度调节", isOn: $showBrightnessControl)
                    Toggle("跟随系统亮度", isOn: $followSystemBrightness)
                        .disabled(!showBrightnessControl)

                    if showBrightnessControl, !followSystemBrightness {
                        HStack(spacing: 10) {
                            Image(systemName: "sun.min")
                            Slider(value: $brightness, in: 0.05...1)
                            Image(systemName: "sun.max.fill")
                        }
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("屏幕")
                } footer: {
                    Text("屏幕方向、小横条与状态栏只在本阅读界面生效；打开「显示亮度调节」后可在阅读时拖左侧亮度条。")
                }

                Section {
                    NavigationLink {
                        AdvancedReaderSettingsView(
                            titleScale: $titleScale,
                            fontName: $fontName,
                            fontSize: $fontSize,
                            lineHeight: $lineHeight,
                            paragraphSpacing: $paragraphSpacing,
                            firstLineIndent: $firstLineIndent,
                            horizontalPadding: $horizontalPadding,
                            letterSpacing: $letterSpacing
                        )
                    } label: {
                        Label("字体、标题与预设", systemImage: "textformat")
                    }
                } header: {
                    Text("更多排版")
                } footer: {
                    Text("字号、行距、段距、背景、翻页动画和正文边距在「外观 → 阅读样式」里调。")
                }

                Section("简繁") {
                    Picker("简繁", selection: $convertMode) {
                        Text("不转换").tag("")
                        Text("繁體").tag("tw")
                        Text("简体").tag("cn")
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Toggle("显示章节名", isOn: $showChapterHUD)
                    Picker("章节名位置", selection: $chapterHUDAlign) {
                        Text("左").tag("leading")
                        Text("中").tag("center")
                        Text("右").tag("trailing")
                    }
                    .pickerStyle(.segmented)
                    .disabled(!showChapterHUD)

                    Toggle("显示本章页码", isOn: $showPageHUD)
                    Picker("页码位置", selection: $pageHUDAlign) {
                        Text("左").tag("leading")
                        Text("中").tag("center")
                        Text("右").tag("trailing")
                    }
                    .pickerStyle(.segmented)
                    .disabled(!showPageHUD)

                    Toggle("显示全书百分比", isOn: $showPercentHUD)
                    Picker("百分比位置", selection: $percentHUDAlign) {
                        Text("左").tag("leading")
                        Text("中").tag("center")
                        Text("右").tag("trailing")
                    }
                    .pickerStyle(.segmented)
                    .disabled(!showPercentHUD)
                } header: {
                    Text("阅读状态显示")
                } footer: {
                    Text("控制章节名、页码、百分比的显示和位置。")
                }

                Section("预加载") {
                    LabeledContent("网络小说", value: "自动预加载后 5 章")
                    LabeledContent("本地小说", value: "自动预加载后 20 章")
                    LabeledContent("段评", value: "预加载标记与本章说")
                }

                Section {
                    Button("恢复默认阅读样式", role: .destructive) {
                        fontSize = 19
                        lineHeight = 1.9
                        paragraphSpacing = 0.85
                        firstLineIndent = 2
                        letterSpacing = 0
                        horizontalPadding = 8
                        titleScale = 1.3
                        fontName = ""
                        textAlignment = "leading"
                        themeRaw = "paper"
                        turnMode = "curl"
                        onApply()
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        onApply()
                        dismiss()
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .listRowBackground(Color.clear)
            .toolbarBackground(.hidden, for: .navigationBar)
            .background(Color.clear)
            .background {
                Rectangle()
                    .fill(.clear)
                    .glassEffect(.regular, in: .rect(cornerRadius: 0))
                    .ignoresSafeArea()
            }
        }
    }
}

private struct AdvancedReaderSettingsView: View {
    @Binding var titleScale: Double
    @Binding var fontName: String
    @Binding var fontSize: Double
    @Binding var lineHeight: Double
    @Binding var paragraphSpacing: Double
    @Binding var firstLineIndent: Double
    @Binding var horizontalPadding: Double
    @Binding var letterSpacing: Double
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section("标题") {
                HStack {
                    Text("标题字号倍数")
                    Spacer()
                    Text(String(format: "%.2f×", titleScale)).foregroundStyle(.secondary)
                }
                Slider(value: $titleScale, in: 1.0...1.8, step: 0.05)
            }

            Section("字体") {
                Picker("字体", selection: $fontName) {
                    Text("系统默认").tag("")
                    Text("宋体").tag("Songti SC")
                    Text("楷体").tag("Kaiti SC")
                    Text("苹方").tag("PingFang SC")
                }
            }

            Section("预设") {
                Button("紧凑排版") {
                    fontSize = 17
                    lineHeight = 1.6
                    paragraphSpacing = 0.55
                    horizontalPadding = 8
                    firstLineIndent = 2
                    letterSpacing = 0
                }
                Button("标准排版") {
                    fontSize = 19
                    lineHeight = 1.9
                    paragraphSpacing = 0.85
                    horizontalPadding = 8
                    firstLineIndent = 2
                    letterSpacing = 0
                }
                Button("大字排版") {
                    fontSize = 23
                    lineHeight = 2.1
                    paragraphSpacing = 1.0
                    horizontalPadding = 10
                    firstLineIndent = 2
                    letterSpacing = 0.2
                }
                Button("恢复默认") {
                    titleScale = 1.3
                    fontName = ""
                    fontSize = 19
                    lineHeight = 1.9
                    paragraphSpacing = 0.85
                    firstLineIndent = 2
                    horizontalPadding = 8
                    letterSpacing = 0
                }
            }
        }
        .navigationTitle("更多排版")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private extension LabelStyle where Self == VerticalLabelStyle {
    static var vstack: VerticalLabelStyle { VerticalLabelStyle() }
}

private struct VerticalLabelStyle: LabelStyle {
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

private struct ReaderSearchSheet: View {
    let paragraphs: [String]
    let select: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private struct Match: Identifiable {
        let index: Int
        let text: String
        var id: Int { index }
    }

    private var matches: [Match] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        return paragraphs.enumerated()
            .compactMap { index, paragraph -> Match? in
                guard paragraph.localizedCaseInsensitiveContains(key) else { return nil }
                return Match(index: index, text: paragraph)
            }
            .prefix(100)
            .map { $0 }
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
                                    .foregroundStyle(.primary)
                                Text("第 \(match.index + 1) 段")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("正文查找")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索本章内容")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct SourceSwitchSheet: View {
    let candidates: [SwitchCandidate]
    let loading: Bool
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
                                    .foregroundStyle(.primary)
                                Text(candidate.originName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("换源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
