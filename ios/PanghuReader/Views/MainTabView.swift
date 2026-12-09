import SwiftUI

struct MainTabView: View {
    @StateObject private var audioPlayer = AudiobookPlayer.shared
    @StateObject private var videoPlayer = VideoPlayer.shared
    @State private var showAudiobookPlayer = false
    @State private var showVideoPlayer = false

    var body: some View {
        TabView {
            BookshelfView()
                .tabItem { Label("书架", systemImage: "books.vertical.fill") }
            ExploreHomeView()
                .tabItem { Label("发现", systemImage: "safari.fill") }
            StatsView()
                .tabItem { Label("统计", systemImage: "chart.bar.fill") }
            MeView()
                .tabItem { Label("我的", systemImage: "person.crop.circle.fill") }
        }
        .tint(.accentColor)
        // 有声书 / 视频悬浮窗：退出播放页后贴在 Tab 栏上方继续播。
        // 三路音频互斥，同时最多一路在播；暂停的有声书和在播的视频
        // 可能同时各占一个悬浮窗，上下叠着显示。
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if videoPlayer.hasCurrentSeries, !showVideoPlayer {
                    VideoMiniPlayer { showVideoPlayer = true }
                }
                if audioPlayer.hasCurrentBook, !showAudiobookPlayer {
                    AudiobookMiniPlayer { showAudiobookPlayer = true }
                }
            }
        }
        .sheet(isPresented: $showAudiobookPlayer) {
            if let book = audioPlayer.currentBook {
                NavigationStack {
                    AudiobookPlayerView(bookID: book.id)
                }
            }
        }
        .sheet(isPresented: $showVideoPlayer) {
            if let series = videoPlayer.currentSeries {
                NavigationStack {
                    VideoPlayerView(seriesID: series.id)
                }
            }
        }
    }
}
