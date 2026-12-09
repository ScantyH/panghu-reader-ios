import SwiftUI

struct MainTabView: View {
    @StateObject private var audioPlayer = AudiobookPlayer.shared
    @State private var showAudiobookPlayer = false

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
        // 有声书悬浮窗：退出播放页后贴在 Tab 栏上方继续播。
        .safeAreaInset(edge: .bottom) {
            if audioPlayer.hasCurrentBook, !showAudiobookPlayer {
                AudiobookMiniPlayer { showAudiobookPlayer = true }
            }
        }
        .sheet(isPresented: $showAudiobookPlayer) {
            if let book = audioPlayer.currentBook {
                NavigationStack {
                    AudiobookPlayerView(bookID: book.id)
                }
            }
        }
    }
}
