import SwiftUI

struct MainTabView: View {
    @StateObject private var audioPlayer = AudiobookPlayer.shared
    @StateObject private var videoPlayer = VideoPlayer.shared
    // 1.9.105：MCP app_open 切 Tab（书架/发现/统计/我的）走这里。
    @StateObject private var mcpNavigator = MCPNavigator.shared
    @State private var showAudiobookPlayer = false
    @State private var showVideoPlayer = false

    var body: some View {
        TabView(selection: $mcpNavigator.selectedTab) {
            BookshelfView()
                .tabItem { Label("书架", systemImage: "books.vertical.fill") }
                .tag(0)
            ExploreHomeView()
                .tabItem { Label("发现", systemImage: "safari.fill") }
                .tag(1)
            StatsView()
                .tabItem { Label("统计", systemImage: "chart.bar.fill") }
                .tag(2)
            MeView()
                .tabItem { Label("我的", systemImage: "person.crop.circle.fill") }
                .tag(3)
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
