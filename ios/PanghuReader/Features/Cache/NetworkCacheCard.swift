import SwiftUI

struct NetworkCacheCard: View {
    @AppStorage("reader.preloadCount") private var preloadCount = 5
    @AppStorage("search.concurrency") private var searchConcurrency = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("网络与阅读")
                .font(.headline)

            HStack {
                Text("预加载章节")
                Spacer()
                Stepper("\(preloadCount)", value: $preloadCount, in: 0...20)
            }

            Text(preloadCount == 0 ? "已关闭自动预加载" : "阅读时会向后预加载 \(preloadCount) 章，并预加载上一章")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Divider()

            Stepper("搜索并发数 \(searchConcurrency)", value: $searchConcurrency, in: 1...12)
            Text("同时搜索的书源数量，越大越快但更耗性能。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
