import SwiftUI

/// 有声书播放页：封面、进度条、播放控制、倍速、定时、分集列表。
struct AudiobookPlayerView: View {
    let bookID: UUID

    @ObservedObject private var store = AudiobookStore.shared
    @ObservedObject private var player = AudiobookPlayer.shared
    @Environment(\.appPalette) private var palette
    @EnvironmentObject private var session: Session
    @State private var sliderValue: Double?
    // 六期 播放/评论 tab、封面/字幕切换、音色选择、关联有声书。
    @State private var selectedTab = 0
    @State private var showSubtitles = false
    @State private var showVoiceSheet = false
    @State private var voiceNotice: String?
    @State private var audioBookNotice: String?
    @State private var audioBookTargetID: UUID?

    private var book: Audiobook? { store.book(id: bookID) }

    /// 当前展示的集（正在播这本用播放器集序，否则用书的进度集）。
    private func displayedEpisode(book: Audiobook) -> (index: Int, episode: AudiobookEpisode)? {
        if player.currentBook?.id == book.id, let episode = player.currentEpisode {
            return (player.currentEpisodeIndex, episode)
        }
        if let episode = book.currentEpisode {
            return (book.currentEpisodeIndex, episode)
        }
        return nil
    }

    /// 评论是否已配置：集级上下文 / 书级 commentBookUrl / 内嵌评论任一。
    /// 未配置保持单页（不显示 tab）。
    private func commentsConfigured(book: Audiobook) -> Bool {
        guard let displayed = displayedEpisode(book: book) else { return false }
        return displayed.episode.commentContext != nil
            || !(book.commentBookUrl ?? "").isEmpty
            || !store.inlineComments(episodeID: displayed.episode.id).isEmpty
    }

    var body: some View {
        Group {
            if let book {
                if commentsConfigured(book: book),
                   let displayed = displayedEpisode(book: book) {
                    // 六期 顶部「播放/评论」tab：点击切换 + 左右滑动，
                    // 切 tab 不停播（播放器状态与 tab 无关）。
                    VStack(spacing: 0) {
                        Picker("页面", selection: $selectedTab) {
                            Text("播放").tag(0)
                            Text("评论").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        TabView(selection: $selectedTab) {
                            playerContent(book: book).tag(0)
                            EpisodeCommentsView(
                                book: book,
                                episode: displayed.episode,
                                episodeIndex: displayed.index,
                                inlineComments: store.inlineComments(
                                    episodeID: displayed.episode.id),
                                client: session.client
                            )
                            .tag(1)
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                    }
                    .background(palette.base)
                } else {
                    playerContent(book: book)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "headphones.slash")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("这本有声书已被删除").font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("有声书")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func playerContent(book: Audiobook) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                // 六期 audio 区域：封面/进度/控制/分集目录进插槽；
                // 无自定义文档时 fallback 原生逐字不变。
                LayoutAreaHost(
                    area: .audio,
                    slots: [
                        LayoutSlot("cover") { audioCoverSection(book: book) },
                        LayoutSlot("progress") { audioProgressSection },
                        LayoutSlot("controls") { audioControlsSection(book: book) },
                        LayoutSlot("directory") { audioDirectoryHost(book: book) },
                    ],
                    context: audioLayoutContext(book: book)
                ) {
                    VStack(spacing: 18) {
                        audioCoverSection(book: book)
                        audioProgressSection
                        audioControlsSection(book: book)
                        if let error = player.lastError {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        audioDirectoryHost(book: book)
                    }
                }
            }
            .padding(16)
        }
        .background(palette.base)
        .sheet(isPresented: $showVoiceSheet) {
            AudioVoicePickerSheet(
                voices: book.effectiveVoices(
                    for: displayedEpisode(book: book)?.episode),
                selectedVoiceID: book.selectedVoiceID
            ) { voiceID in
                showVoiceSheet = false
                if player.currentBook?.id == book.id {
                    voiceNotice = player.selectVoice(voiceID: voiceID)
                } else {
                    store.setSelectedVoice(bookID: book.id, voiceID: voiceID)
                    voiceNotice = nil
                }
            }
        }
        .navigationDestination(item: $audioBookTargetID) { targetID in
            AudiobookPlayerView(bookID: targetID)
        }
    }
    // MARK: - 六期布局容器区块（原 playerContent 内联区块原样抽出）

    private func audioLayoutContext(book: Audiobook) -> LayoutContext {
        var context = LayoutContext(area: .audio)
        context.book = [
            "name": .string(book.title),
            "author": .string(book.author),
            "coverUrl": .string(book.coverURL),
            "episodeCount": .number(Double(book.episodes.count)),
            "progressIndex": .number(Double(book.currentEpisodeIndex)),
        ]
        context.params = [
            "playing": .bool(player.isPlaying),
            "rate": .number(player.rate),
        ]
        return context
    }

    @ViewBuilder
    private func audioCoverSection(book: Audiobook) -> some View {
        VStack(spacing: 10) {
            // 六期 封面/字幕切换：有字幕且切到字幕才显字幕列表，
            // 无字幕恒显封面（状态行说明原因）。
            if showSubtitles, player.currentBook?.id == book.id,
               !player.subtitleCues.isEmpty {
                subtitleList
            } else {
                // 封面 + 书名
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.cardFill)
                            .frame(width: 180, height: 180)
                        if let url = URL(string: book.coverURL), !book.coverURL.isEmpty {
                            CoverImage(url: url, name: book.title)
                                .frame(width: 180, height: 180)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        } else {
                            Image(systemName: "headphones")
                                .font(.system(size: 64, weight: .light))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(book.title)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                    Text(book.author.isEmpty ? "未知作者" : book.author)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let episode = player.currentBook?.id == book.id ? player.currentEpisode : book.currentEpisode {
                        Text("正在听：第 \(player.currentBook?.id == book.id ? player.currentEpisodeIndex + 1 : book.currentEpisodeIndex + 1) 集 · \(episode.title)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 8)
            }
            subtitleToggleRow(book: book)
        }
    }

    /// 封面/字幕切换 + 字幕三态 + 重新加载（无字幕来源时整行隐藏）。
    @ViewBuilder
    private func subtitleToggleRow(book: Audiobook) -> some View {
        let isCurrent = player.currentBook?.id == book.id
        let episode = displayedEpisode(book: book)?.episode
        if isCurrent, episode?.hasSubtitleSource == true
            || !player.subtitleCues.isEmpty {
            HStack(spacing: 10) {
                Picker("显示", selection: $showSubtitles) {
                    Text("封面").tag(false)
                    Text("字幕").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                Text(player.subtitleState.displayText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("重新加载字幕") { player.reloadSubtitles() }
                    .font(.caption)
            }
        }
    }

    /// 字幕列表：高亮跟随自动滚动，点一句 seek 到该句。
    private var subtitleList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(player.subtitleCues.enumerated()), id: \.offset) { index, cue in
                        Button {
                            player.seek(to: cue.start)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Text(AudiobookTimeFormatter.string(from: cue.start))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 52, alignment: .leading)
                                Text(cue.text)
                                    .font(index == player.currentCueIndex
                                          ? .body.weight(.semibold) : .body)
                                    .foregroundStyle(index == player.currentCueIndex
                                                     ? palette.accent : palette.text)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .background(
                                index == player.currentCueIndex
                                    ? palette.cardFill : Color.clear,
                                in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding(8)
            }
            .frame(height: 320)
            .background(palette.cardFill.opacity(0.5),
                        in: RoundedRectangle(cornerRadius: 16))
            .onChange(of: player.currentCueIndex) { _, newIndex in
                if let newIndex {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newIndex, anchor: .center)
                    }
                }
            }
            .onAppear {
                if let index = player.currentCueIndex {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var audioProgressSection: some View {
                // 进度
                VStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { sliderValue ?? player.currentTime },
                            set: { sliderValue = $0 }
                        ),
                        in: 0...max(player.duration, 1),
                        onEditingChanged: { editing in
                            if !editing, let value = sliderValue {
                                player.seek(to: value)
                                sliderValue = nil
                            }
                        }
                    )
                    HStack {
                        Text(AudiobookTimeFormatter.string(from: sliderValue ?? player.currentTime))
                        Spacer()
                        Text(AudiobookTimeFormatter.string(from: player.duration))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

    }

    private func audioControlsSection(book: Audiobook) -> some View {
        VStack(spacing: 18) {
                // 播放控制
                HStack(spacing: 28) {
                    Button { player.previousEpisode() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.skip(seconds: -15) } label: {
                        Image(systemName: "gobackward.15")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 28))
                            .frame(width: 68, height: 68)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.skip(seconds: 15) } label: {
                        Image(systemName: "goforward.15")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                    Button { player.nextEpisode() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 22))
                            .frame(width: 52, height: 52)
                            .background(.thinMaterial, in: Circle())
                    }
                }

                // 倍速 / 定时 / 整本下载
                HStack(spacing: 12) {
                    Menu {
                        ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                            Button("\(speed, specifier: "%.2g") 倍速") { player.rate = speed }
                        }
                    } label: {
                        Label("\(player.rate, specifier: "%.2g") 倍速", systemImage: "speedometer")
                    }
                    .buttonStyle(.bordered)
                    Menu {
                        Button("关") { player.setSleepTimer(minutes: 0) }
                        Button("15 分钟") { player.setSleepTimer(minutes: 15) }
                        Button("30 分钟") { player.setSleepTimer(minutes: 30) }
                        Button("60 分钟") { player.setSleepTimer(minutes: 60) }
                    } label: {
                        Label(player.sleepRemaining > 0
                              ? "定时 \(Int(player.sleepRemaining / 60)) 分"
                              : "定时",
                              systemImage: "moon")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button {
                        store.downloadAll(book: book)
                    } label: {
                        Label("缓存整本", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!book.episodes.contains {
                        ($0.remoteURL != nil || $0.needsAudioDecrypt)
                            && $0.localFileName == nil
                    })
                }
                .font(.subheadline)

                // 六期 解密状态 / 音色 / 关联有声书
                decryptBanner(book: book)
                voiceAndLinkRow(book: book)
                if let voiceNotice {
                    Text(voiceNotice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let audioBookNotice {
                    Text(audioBookNotice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
        }
    }

    /// 解密中进度 + 取消；失败原因 + 重试（只显当前播放的这本）。
    @ViewBuilder
    private func decryptBanner(book: Audiobook) -> some View {
        if player.currentBook?.id == book.id {
            if let progress = player.decryptProgress {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(progress.displayText)
                            .font(.subheadline)
                        Spacer()
                        Button("取消") { player.cancelDecrypt() }
                            .buttonStyle(.bordered)
                    }
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction)
                    }
                }
                .padding(12)
                .background(palette.cardFill,
                            in: RoundedRectangle(cornerRadius: 12))
            } else if let error = player.decryptError {
                HStack(spacing: 10) {
                    Image(systemName: "lock.slash")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Spacer()
                    Button("重试") { player.retryDecrypt() }
                        .buttonStyle(.bordered)
                }
                .padding(12)
                .background(palette.cardFill,
                            in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    /// 音色入口（无音色数据不显示）+ audioBook 关联入口。
    @ViewBuilder
    private func voiceAndLinkRow(book: Audiobook) -> some View {
        let voices = book.effectiveVoices(
            for: displayedEpisode(book: book)?.episode)
        if !voices.isEmpty || book.audioBook != nil {
            HStack(spacing: 12) {
                if !voices.isEmpty {
                    Button {
                        showVoiceSheet = true
                    } label: {
                        Label("音色：\(book.selectedVoiceName ?? "默认")",
                              systemImage: "person.wave.2")
                    }
                    .buttonStyle(.bordered)
                }
                if let link = book.audioBook {
                    Button {
                        openAudioBookLink(link, currentBook: book)
                    } label: {
                        Label(book.readerButton?.title ?? link.title ?? "关联有声书",
                              systemImage: "headphones")
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
            }
            .font(.subheadline)
        }
    }

    /// audioBook 入口：库中 sourceID 匹配直达；没有明确提示不造入口。
    private func openAudioBookLink(_ link: AudioBookLink, currentBook: Audiobook) {
        guard let sourceID = link.sourceID, !sourceID.isEmpty else {
            audioBookNotice = "关联有声书未提供 sourceID，无法在库中直达"
            return
        }
        guard let target = store.book(sourceID: sourceID) else {
            audioBookNotice = "书库里没有关联的有声书（sourceID：\(sourceID)），无法直达"
            return
        }
        if target.id == currentBook.id {
            audioBookNotice = "已在当前有声书"
            return
        }
        audioBookNotice = nil
        audioBookTargetID = target.id
    }

    /// 六期 audioDirectory 区域包裹分集目录。
    private func audioDirectoryHost(book: Audiobook) -> some View {
        LayoutAreaHost(
            area: .audioDirectory,
            slots: [
                LayoutSlot("list") { audioDirectoryNative(book: book) },
            ],
            context: audioLayoutContext(book: book)
        ) {
            audioDirectoryNative(book: book)
        }
    }

    @ViewBuilder
    private func audioDirectoryNative(book: Audiobook) -> some View {
                // 分集列表
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("分集 · 共 \(book.episodes.count) 集")
                            .font(.headline)
                        Spacer()
                        Text("已下载 \(book.episodes.filter { $0.isDownloaded }.count) 集")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 8)
                    ForEach(Array(book.episodes.enumerated()), id: \.element.id) { index, episode in
                        AudiobookEpisodeRow(
                            book: book,
                            episode: episode,
                            index: index,
                            isCurrent: player.currentBook?.id == book.id && player.currentEpisodeIndex == index,
                            isPlaying: player.currentBook?.id == book.id && player.currentEpisodeIndex == index && player.isPlaying,
                            downloadProgress: store.downloadProgress[episode.id],
                            downloadError: store.downloadFailed[episode.id],
                            downloadNote: store.downloadNotes[episode.id],
                            onTap: {
                                if player.currentBook?.id == book.id && player.currentEpisodeIndex == index {
                                    player.toggle()
                                } else {
                                    player.play(book: book, episodeIndex: index, position: 0)
                                }
                            },
                            onDownload: { store.download(episode: episode, in: book) },
                            onDeleteDownload: { store.deleteDownloadedFile(bookID: book.id, episodeID: episode.id) }
                        )
                        if index < book.episodes.count - 1 {
                            Divider()
                        }
                    }
                }
    }
}

private struct AudiobookEpisodeRow: View {
    let book: Audiobook
    let episode: AudiobookEpisode
    let index: Int
    let isCurrent: Bool
    let isPlaying: Bool
    let downloadProgress: Double?
    /// 下载失败原因（有值 = 下载失败，显示重试按钮）。
    let downloadError: String?
    /// 下载/解密阶段文案（解密下载时显示阶段+百分比）。
    var downloadNote: String? = nil
    let onTap: () -> Void
    let onDownload: () -> Void
    let onDeleteDownload: () -> Void

    var body: some View {
        // 六期 audioChapter 区域：无自定义文档时 fallback 原生行不变。
        LayoutAreaHost(
            area: .audioChapter,
            slots: [
                LayoutSlot("row") { nativeRow },
                LayoutSlot("title") {
                    Text(episode.title).font(.subheadline).lineLimit(1)
                },
                LayoutSlot("download") { downloadControl },
            ],
            context: chapterLayoutContext
        ) {
            nativeRow
        }
    }

    private var chapterLayoutContext: LayoutContext {
        var context = LayoutContext(area: .audioChapter)
        context.book = [
            "name": .string(book.title),
            "author": .string(book.author),
        ]
        context.chapter = [
            "title": .string(episode.title),
            "index": .number(Double(index)),
            "duration": .number(episode.duration),
            "played": .bool(episode.played),
        ]
        return context
    }

    private var nativeRow: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                if episode.played {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if isCurrent {
                    Image(systemName: isPlaying ? "waveform" : "play.circle.fill")
                        .foregroundStyle(Color.primary)
                } else {
                    Text("\(index + 1)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(episode.title)
                        .font(.subheadline)
                        .foregroundStyle(isCurrent ? Color.primary : Color.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(episode.duration > 0
                             ? AudiobookTimeFormatter.string(from: episode.duration)
                             : "时长未知")
                        // 六期 列表行标记：加密/字幕/评论/音色变体。
                        if episode.needsAudioDecrypt {
                            Label("加密", systemImage: "lock.fill")
                        }
                        if episode.hasSubtitleSource {
                            Label("字幕", systemImage: "captions.bubble")
                        }
                        if episode.commentContext != nil {
                            Label("评论", systemImage: "text.bubble")
                        }
                        if !(episode.voiceVariants ?? []).isEmpty {
                            Label("音色", systemImage: "person.wave.2")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let downloadNote, downloadProgress != nil {
                        Text(downloadNote)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let downloadError {
                        Text(downloadError)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }
                Spacer()
                downloadControl
            }
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var downloadControl: some View {
        if let progress = downloadProgress {
            // 下载中：进度圈，点一下取消。
            Button {
                AudiobookStore.shared.cancelDownload(episodeID: episode.id)
            } label: {
                ProgressView(value: progress)
                    .progressViewStyle(.circular)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
        } else if downloadError != nil {
            // 下载失败：点一下重试（有续传数据就接着下，没有就从头下）。
            Button {
                AudiobookStore.shared.retryDownload(episodeID: episode.id)
            } label: {
                Image(systemName: "arrow.clockwise.circle")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        } else if episode.isDownloaded {
            Menu {
                Button("删除已下载音频", role: .destructive, action: onDeleteDownload)
            } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.green)
            }
            .buttonStyle(.plain)
        } else if episode.remoteURL != nil || episode.needsAudioDecrypt {
            Button(action: onDownload) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        // 本地导入的集一定有 localFileName；既没文件又没远程地址的集不显示下载按钮。
    }
}

// MARK: - 六期 音色选择

/// 音色选择 sheet（胖虎皮）：可搜索，默认音色 + 书源音色列表。
private struct AudioVoicePickerSheet: View {
    let voices: [AudioVoice]
    let selectedVoiceID: String?
    let onSelect: (String?) -> Void

    @Environment(\.appPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [AudioVoice] {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return voices }
        return voices.filter {
            $0.name.localizedCaseInsensitiveContains(keyword)
                || $0.id.localizedCaseInsensitiveContains(keyword)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Button {
                    onSelect(nil)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("默认音色").foregroundStyle(palette.text)
                            Text("书源默认音频").font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selectedVoiceID == nil {
                            Image(systemName: "checkmark")
                                .foregroundStyle(palette.accent)
                        }
                    }
                }
                .listRowBackground(palette.cardFill)
                ForEach(filtered) { voice in
                    Button {
                        onSelect(voice.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(voice.name).foregroundStyle(palette.text)
                                if let desc = voice.desc, !desc.isEmpty {
                                    Text(desc).font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if selectedVoiceID == voice.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(palette.accent)
                            }
                        }
                    }
                    .listRowBackground(palette.cardFill)
                }
                if filtered.isEmpty {
                    Text("没有匹配的音色")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .listRowBackground(palette.cardFill)
                }
            }
            .appThemedList(palette: palette)
            .searchable(text: $query, prompt: "搜索音色")
            .navigationTitle("选择音色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 六期 单集评论

/// 单集评论页：复用 ReaderDataProvider.chapterCommentsPage 通道 +
/// DpCommentCard。切集按 bookUrl|chapterIndex|集序重载第一页；
/// page/hasMore 分页去重；通道无数据明确空态，不造假评论。
private struct EpisodeCommentsView: View {
    let book: Audiobook
    let episode: AudiobookEpisode
    let episodeIndex: Int
    let inlineComments: [DpComment]
    let client: APIClient?

    @Environment(\.appPalette) private var palette
    @State private var comments: [DpComment] = []
    @State private var page = 0
    @State private var hasMore = false
    @State private var loading = true
    @State private var loadingMore = false
    @State private var emptyMessage: String?
    /// 优化2：首屏失败与真空区分、加载更多失败显式提示。
    @State private var loadFailed = false
    @State private var loadMoreFailed = false
    @State private var loadGeneration = 0

    private var bookUrl: String {
        episode.commentContext?.bookUrl ?? book.commentBookUrl ?? ""
    }

    private var chapterIndex: Int {
        if let index = episode.commentContext?.chapterIndex { return index }
        if let chapterID = episode.commentContext?.chapterID
            ?? episode.sourceChapterID, let index = Int(chapterID) {
            return index
        }
        return episodeIndex
    }

    /// 切集重载键：bookUrl|chapterIndex|集序。
    private var reloadKey: String {
        "\(bookUrl)|\(chapterIndex)|\(episodeIndex)|\(episode.id.uuidString)"
    }

    private var theme: ReaderTheme {
        ReaderTheme(rawValue: UserDefaults.standard.string(
            forKey: "reader.theme") ?? "") ?? .lilac
    }

    private var commentPalette: ReaderPalette {
        ReaderPalette.make(base: palette.base, text: palette.text,
                           isDark: palette.isDark, scrimOpacity: 0)
    }

    var body: some View {
        Group {
            if loading, comments.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载本集评论…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if comments.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(loadFailed ? "本集评论加载失败" : "本集暂无评论")
                        .font(.headline)
                    Text(emptyMessage ?? "书源/后端没有返回本集评论。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("重新加载") { startLoad(reset: true) }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        Text("第 \(episodeIndex + 1) 集 · \(episode.title)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(comments) { comment in
                            DpCommentCard(
                                comment: comment,
                                theme: theme,
                                palette: commentPalette,
                                mediaURL: { mediaURL($0) }
                            )
                            .padding(12)
                            .background(palette.cardFill,
                                        in: RoundedRectangle(cornerRadius: 12))
                            .onAppear {
                                if comment.id == comments.last?.id, hasMore {
                                    startLoad(reset: false)
                                }
                            }
                        }
                        if loadingMore {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        } else if loadMoreFailed {
                            // 优化2：加载更多失败明说+重试，已有
                            // 评论保留，不静默停在列表尾。
                            VStack(spacing: 8) {
                                Text("更多评论加载失败，可重试。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Button("重试加载更多") {
                                    startLoad(reset: false)
                                }
                                .font(.footnote.weight(.medium))
                                .buttonStyle(.bordered)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                        } else if hasMore {
                            Button("加载更多") { startLoad(reset: false) }
                                .font(.footnote.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(palette.base)
        .task(id: reloadKey) {
            startLoad(reset: true)
        }
    }

    private func mediaURL(_ src: String) -> URL? {
        // 评论图片直连原图，不经后端代理、不带后端 token。
        if src.hasPrefix("//") { return URL(string: "https:" + src) }
        if let url = URL(string: src), url.scheme != nil { return url }
        return nil
    }

    private func startLoad(reset: Bool) {
        if reset {
            loadGeneration += 1
            loading = true
            comments = []
            page = 0
            hasMore = false
            emptyMessage = nil
            loadFailed = false
            loadMoreFailed = false
        } else {
            guard !loading, !loadingMore, hasMore else { return }
            loadingMore = true
            loadMoreFailed = false
        }
        let generation = loadGeneration
        let nextPage = reset ? 1 : page + 1
        Task { await load(page: nextPage, reset: reset, generation: generation) }
    }

    @MainActor
    private func load(page nextPage: Int, reset: Bool, generation: Int) async {
        defer {
            if loadGeneration == generation {
                loading = false
                loadingMore = false
            }
        }
        // 单集评论本地直连书源：后端模式先同步书源+密钥再走本地
        // provider，本地模式直接用本地书源；都不经后端转发。
        let origin = book.commentOrigin ?? book.sourceID ?? ""
        let provider: any ReaderDataProvider
        if let client {
            provider = BackendReaderDataProvider(
                book: Book(bookUrl: bookUrl, name: book.title,
                           author: book.author, coverUrl: book.coverURL,
                           origin: origin),
                client: client)
        } else if let source = OfflineSourceStore.shared.sources
            .first(where: { $0.bookSourceUrl == origin }) {
            provider = LocalReaderDataProvider(localBook: OfflineSearchBook(
                name: book.title, author: book.author, bookUrl: bookUrl,
                tocUrl: "", coverUrl: book.coverURL, intro: "", kind: "",
                lastChapter: "", sourceID: source.id,
                sourceName: source.name, referer: "",
                mediaType: source.mediaType))
        } else {
            if reset {
                if inlineComments.isEmpty {
                    emptyMessage = "书源还没同步到本地，单集评论不可用（书源未提供内嵌评论）。"
                } else {
                    comments = inlineComments
                }
            }
            return
        }
        let result = await provider.chapterCommentsPage(
            index: chapterIndex, page: nextPage)
        guard loadGeneration == generation else { return }
        guard let result else {
            // 本地直连返回 nil 是拉取失败，不是真空：内嵌评论兜底时保留
            // 内嵌并提示失败，无兜底显式失败态+重新加载；
            // 加载更多失败保留已有评论与 hasMore 可重试。
            if reset {
                if inlineComments.isEmpty {
                    loadFailed = true
                    emptyMessage = "本集评论加载失败，可重试。"
                    hasMore = false
                } else {
                    comments = inlineComments
                    loadMoreFailed = true
                    hasMore = true
                }
            } else {
                loadMoreFailed = true
            }
            return
        }
        page = nextPage
        hasMore = result.hasMore
        var merged = reset ? [] : comments
        var seen = Set(merged.map { $0.id })
        for comment in result.comments where seen.insert(comment.id).inserted {
            merged.append(comment)
        }
        comments = merged
        loadFailed = false
        loadMoreFailed = false
        if comments.isEmpty {
            emptyMessage = "书源/后端没有返回本集评论。"
            hasMore = false
        }
    }
}
