import SwiftUI

struct MainTabView: View {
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
    }
}
