import AVKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 视频播放页：画面 + 弹幕层 + 自定义控制条（倍速、定时、分集、弹幕设置、全屏）。
/// 系统控制条关掉（showsPlaybackControls = false），用 AVPlayerViewController
/// 只做画面渲染和画中画；进度、倍速、定时都走自己的 UI，与有声书播放页同口径。
struct VideoPlayerView: View {
    let seriesID: UUID

    @ObservedObject private var store = VideoStore.shared
    @ObservedObject private var player = VideoPlayer.shared
    @Environment(\.dismiss) private var dismiss

    @State private var sliderValue: Double?
    @State private var showControls = true
    @State private var showEpisodes = false
    @State private var showSettings = false
    @State private var showDanmakuImporter = false
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var danmakuComments: [DanmakuComment] = []
    @State private var danmakuSettings = DanmakuSettings.load()
    @State private var fillScreen = UserDefaults.standard.bool(forKey: "video.fillScreen")
    @State private var isFullscreen = false
    @State private var hideTask: Task<Void, Never>?

    private var series: VideoSeries? { store.item(id: seriesID) }

    var body: some View {
        Group {
            if let series {
                playerContent(series: series)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "film.slash")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("这部视频已被删除").font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .statusBar(hidden: isFullscreen)
        .sheet(isPresented: $showEpisodes) {
            if let series {
                episodeSheet(series: series)
            }
        }
        .sheet(isPresented: $showSettings) {
            if let series {
                settingsSheet(series: series)
            }
        }
        .fileImporter(
            isPresented: $showDanmakuImporter,
            allowedContentTypes: [UTType(filenameExtension: "ass"), UTType(filenameExtension: "srt")]
                .compactMap { $0 },
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first,
                      let series, let episode = player.currentEpisode else { return }
                Task {
                    let count = await store.importDanmakuFile(
                        seriesID: series.id, episodeID: episode.id, url: url)
                    let message = count > 0
                        ? "已导入弹幕，共 \(count) 条"
                        : "没有可导入的弹幕"
                    showToast(message)
                    loadDanmaku()
                }
            case .failure(let error):
                showToast("导入失败：\(error.localizedDescription)")
            }
        }
        .onChange(of: danmakuSettings) { _, newValue in newValue.save() }
        .onChange(of: fillScreen) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "video.fillScreen")
        }
        .onChange(of: player.currentEpisodeIndex) { _, _ in loadDanmaku() }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
        }
    }

    // MARK: - 播放区

    private func playerContent(series: VideoSeries) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoPlayerContainerView(
                player: player.avPlayer,
                videoGravity: fillScreen ? .resizeAspectFill : .resizeAspect
            )
            .ignoresSafeArea()
            // 弹幕层：盖在画面上，不拦截手势。
            DanmakuOverlayView(
                comments: danmakuComments,
                currentTime: player.currentTime,
                settings: danmakuSettings
            )
            // 六期 CENC 解密浮层：进度+取消 / 失败+重试。
            decryptOverlay
            if showControls {
                controlsOverlay(series: series)
            }
            // 导入结果轻提示，2.5 秒后消失。
            if let toastMessage {
                VStack {
                    Text(toastMessage)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, 64)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            showControls.toggle()
            if showControls { scheduleAutoHide() } else { hideTask?.cancel() }
        }
        .onAppear {
            // 进来就续看：播的不是这部，就从这部的进度开始播。
            if player.currentSeries?.id != series.id {
                player.resume(series: series)
            }
            loadDanmaku()
            scheduleAutoHide()
        }
    }

    @ViewBuilder
    private var decryptOverlay: some View {
        if let progress = player.decryptProgress {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                Text(progress.displayText)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                        .tint(.white)
                        .frame(width: 220)
                }
                Button("取消解密") { player.cancelDecrypt() }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
            .padding(20)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 16))
        } else if let error = player.decryptError {
            VStack(spacing: 12) {
                Image(systemName: "lock.slash")
                    .font(.title2)
                    .foregroundStyle(.white)
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Button("重试") { player.retryDecrypt() }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
            .padding(20)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 32)
        }
    }

    private func loadDanmaku() {
        guard let series, let episode = player.currentEpisode else {
            danmakuComments = []
            return
        }
        danmakuComments = store.danmakuComments(for: episode, in: series)
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }

    /// 播着的时候 3.5 秒没操作就藏控制条；暂停时一直显示。
    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = nil
        guard player.isPlaying else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            showControls = false
        }
    }

    // MARK: - 控制条

    private func controlsOverlay(series: VideoSeries) -> some View {
        ZStack {
            // 顶部：关闭 + 标题 + 设置
            VStack {
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(series.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let episode = player.currentEpisode {
                            Text("第 \(player.currentEpisodeIndex + 1) 集 · \(episode.title)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Button { showSettings = true } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                Spacer()
            }
            // 底部：进度 + 播放控制 + 快捷开关
            VStack(spacing: 10) {
                Spacer()
                VStack(spacing: 4) {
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
                                scheduleAutoHide()
                            }
                        }
                    )
                    .tint(.white)
                    HStack {
                        Text(VideoTimeFormatter.string(from: sliderValue ?? player.currentTime))
                        Spacer()
                        Text(VideoTimeFormatter.string(from: player.duration))
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
                }
                HStack(spacing: 24) {
                    Button { player.previousEpisode() } label: {
                        Image(systemName: "backward.end.fill").font(.system(size: 20))
                    }
                    Button { player.skip(seconds: -15) } label: {
                        Image(systemName: "gobackward.15").font(.system(size: 20))
                    }
                    Button {
                        player.toggle()
                        scheduleAutoHide()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 28))
                            .frame(width: 64, height: 64)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    Button { player.skip(seconds: 15) } label: {
                        Image(systemName: "goforward.15").font(.system(size: 20))
                    }
                    Button { player.nextEpisode() } label: {
                        Image(systemName: "forward.end.fill").font(.system(size: 20))
                    }
                }
                .foregroundStyle(.white)
                HStack(spacing: 16) {
                    Menu {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                            Button("\(speed, specifier: "%.2g") 倍速") { player.rate = speed }
                        }
                    } label: {
                        Label("\(player.rate, specifier: "%.2g") 倍速", systemImage: "speedometer")
                    }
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
                    Button {
                        danmakuSettings.enabled.toggle()
                    } label: {
                        Label("弹幕", systemImage: danmakuSettings.enabled ? "captions.bubble.fill" : "captions.bubble")
                    }
                    Spacer()
                    Button { showEpisodes = true } label: {
                        Label("选集", systemImage: "list.bullet")
                    }
                    Button { fillScreen.toggle() } label: {
                        Label(fillScreen ? "适应" : "填满", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    Button { setFullscreen(!isFullscreen) } label: {
                        Label(isFullscreen ? "退出全屏" : "全屏",
                              systemImage: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.white)
                .labelStyle(.titleAndIcon)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .background(
            LinearGradient(
                colors: [.black.opacity(0.55), .clear, .clear, .black.opacity(0.65)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
        )
    }

    /// 全屏 = 转横屏 + 藏状态栏；退出全屏转回竖屏。
    /// Info.plist 已声明横屏方向；转屏是系统行为，不改任何全局配置。
    private func setFullscreen(_ fullscreen: Bool) {
        isFullscreen = fullscreen
        let value = fullscreen
            ? UIInterfaceOrientation.landscapeRight.rawValue
            : UIInterfaceOrientation.portrait.rawValue
        UIDevice.current.setValue(value, forKey: "orientation")
        UINavigationController.attemptRotationToDeviceOrientation()
    }

    // MARK: - 选集

    private func episodeSheet(series: VideoSeries) -> some View {
        NavigationStack {
            // 六期 videoDirectory 区域：无自定义文档时 fallback
            // 原生选集列表逐字不变。
            LayoutAreaHost(
                area: .videoDirectory,
                slots: [
                    LayoutSlot("list") { episodeList(series: series) },
                ],
                context: videoLayoutContext(series: series)
            ) {
                episodeList(series: series)
            }
            .navigationTitle("选集 · 共 \(series.episodes.count) 集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showEpisodes = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        store.downloadAll(series: series)
                    } label: {
                        Label("缓存整本", systemImage: "arrow.down.circle")
                    }
                    .disabled(!series.episodes.contains {
                        ($0.remoteURL != nil || $0.isEncrypted)
                            && $0.localFileName == nil
                    })
                }
            }
        }
    }

    private func videoLayoutContext(series: VideoSeries) -> LayoutContext {
        var context = LayoutContext(area: .videoDirectory)
        context.book = [
            "name": .string(series.title),
            "author": .string(series.author),
            "coverUrl": .string(series.coverURL),
            "episodeCount": .number(Double(series.episodes.count)),
            "progressIndex": .number(Double(series.currentEpisodeIndex)),
        ]
        return context
    }

    private func episodeList(series: VideoSeries) -> some View {
            List {
                ForEach(Array(series.episodes.enumerated()), id: \.element.id) { index, episode in
                    let isCurrent = player.currentSeries?.id == series.id
                        && player.currentEpisodeIndex == index
                    let isPlaying = isCurrent && player.isPlaying
                    // 六期 videoChapter 区域：无自定义文档时 fallback 原生行不变。
                    LayoutAreaHost(
                        area: .videoChapter,
                        slots: [
                            LayoutSlot("row") {
                                episodeRow(series: series, episode: episode, index: index, isCurrent: isCurrent, isPlaying: isPlaying)
                            },
                            LayoutSlot("title") {
                                Text(episode.title).font(.subheadline).lineLimit(1)
                            },
                            LayoutSlot("download") {
                                downloadControl(for: episode, in: series)
                            },
                        ],
                        context: videoChapterContext(series: series, episode: episode, index: index)
                    ) {
                        episodeRow(series: series, episode: episode, index: index, isCurrent: isCurrent, isPlaying: isPlaying)
                    }
                }
            }
    }

    private func videoChapterContext(
        series: VideoSeries, episode: VideoEpisode, index: Int
    ) -> LayoutContext {
        var context = LayoutContext(area: .videoChapter)
        context.book = [
            "name": .string(series.title),
            "author": .string(series.author),
        ]
        context.chapter = [
            "title": .string(episode.title),
            "index": .number(Double(index)),
            "duration": .number(episode.duration),
            "played": .bool(episode.played),
        ]
        return context
    }

    private func episodeRow(
        series: VideoSeries, episode: VideoEpisode, index: Int,
        isCurrent: Bool, isPlaying: Bool
    ) -> some View {
                    Button {
                        showEpisodes = false
                        if isCurrent {
                            player.toggle()
                        } else {
                            player.play(series: series, episodeIndex: index, position: 0)
                        }
                    } label: {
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
                                         ? VideoTimeFormatter.string(from: episode.duration)
                                         : "时长未知")
                                    if episode.hasDanmaku {
                                        Text("有弹幕")
                                    }
                                    // 六期 选集标记：加密/字幕。
                                    if episode.isEncrypted {
                                        Label("加密", systemImage: "lock.fill")
                                    }
                                    if !(episode.subtitles ?? []).isEmpty
                                        || !(episode.subtitleText ?? "").isEmpty
                                        || !(episode.subtitleURL ?? "").isEmpty {
                                        Label("字幕", systemImage: "captions.bubble")
                                    }
                                    if !episode.isLocal {
                                        Text("在线")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                if let note = store.downloadNotes[episode.id],
                                   store.downloadProgress[episode.id] != nil {
                                    Text(note)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if let error = store.downloadFailed[episode.id] {
                                    Text(error)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(2)
                                }
                            }
                            Spacer()
                            downloadControl(for: episode, in: series)
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
    }

    /// 选集行右侧的下载控制：下载中（进度圈，点一下取消）、失败（点一下重试）、
    /// 已下载（菜单删文件）、远程未下载（点一下下载）。本地导入的集不显示。
    @ViewBuilder
    private func downloadControl(for episode: VideoEpisode, in series: VideoSeries) -> some View {
        if let progress = store.downloadProgress[episode.id] {
            Button {
                store.cancelDownload(episodeID: episode.id)
            } label: {
                ProgressView(value: progress)
                    .progressViewStyle(.circular)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
        } else if store.downloadFailed[episode.id] != nil {
            Button {
                store.retryDownload(episodeID: episode.id)
            } label: {
                Image(systemName: "arrow.clockwise.circle")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        } else if episode.isDownloaded {
            Menu {
                Button("删除已下载视频", role: .destructive) {
                    store.deleteLocalFile(seriesID: series.id, episodeID: episode.id)
                }
            } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.green)
            }
            .buttonStyle(.plain)
        } else if episode.remoteURL != nil || episode.isEncrypted {
            Button {
                store.download(episode: episode, in: series)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 设置

    private func settingsSheet(series: VideoSeries) -> some View {
        NavigationStack {
            Form {
                Section("播放") {
                    Picker("倍速", selection: $player.rate) {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                            Text("\(speed, specifier: "%.2g") 倍速").tag(speed)
                        }
                    }
                    Toggle("填满屏幕", isOn: $fillScreen)
                    Toggle("全屏（横屏）", isOn: Binding(
                        get: { isFullscreen },
                        set: { setFullscreen($0) }
                    ))
                }
                Section("弹幕") {
                    Toggle("弹幕开关", isOn: $danmakuSettings.enabled)
                    Picker("弹幕位置", selection: $danmakuSettings.position) {
                        ForEach(DanmakuPosition.allCases, id: \.self) { position in
                            Text(position.displayName).tag(position)
                        }
                    }
                    Toggle("允许重叠", isOn: $danmakuSettings.allowOverlap)
                    Toggle("书源原色", isOn: $danmakuSettings.useSourceColor)
                    Button("导入弹幕文件（.ass / .srt）") {
                        showSettings = false
                        // 等设置页关掉再弹导入器，两个 modal 不能同时弹。
                        Task {
                            try? await Task.sleep(nanoseconds: 400_000_000)
                            showDanmakuImporter = true
                        }
                    }
                    if let episode = player.currentEpisode, episode.hasDanmaku {
                        Button("删除本集弹幕", role: .destructive) {
                            store.deleteDanmakuFile(seriesID: series.id, episodeID: episode.id)
                            loadDanmaku()
                        }
                    }
                    Text("书源目前没有弹幕数据，弹幕只能从本地文件导入。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("定时") {
                    Button("定时 15 分钟") { player.setSleepTimer(minutes: 15) }
                    Button("定时 30 分钟") { player.setSleepTimer(minutes: 30) }
                    Button("定时 60 分钟") { player.setSleepTimer(minutes: 60) }
                    Button("取消定时") { player.setSleepTimer(minutes: 0) }
                }
                if let error = player.lastError {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("播放设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { showSettings = false }
                }
            }
        }
    }
}

/// AVPlayerViewController 只做画面渲染和画中画；控制条是自己的。
private struct VideoPlayerContainerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let videoGravity: AVLayerVideoGravity

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = false
        controller.allowsPictureInPicturePlayback = true
        controller.updatesNowPlayingInfoCenter = false
        controller.videoGravity = videoGravity
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player {
            controller.player = player
        }
        if controller.videoGravity != videoGravity {
            controller.videoGravity = videoGravity
        }
    }
}
