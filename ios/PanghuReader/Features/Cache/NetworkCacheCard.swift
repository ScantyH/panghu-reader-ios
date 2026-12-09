import SwiftUI

struct NetworkCacheCard: View {
    @AppStorage("reader.preloadCount") private var preloadCount = 5
    /// 1.9.114：预载触发阈值——读到本章该比例时触发预载管线补位，
    /// 默认 75%，50% / 75% / 90% 三档；与 ReaderView 同一设置项
    ///（reader.preloadThreshold）。
    @AppStorage("reader.preloadThreshold") private var preloadThreshold = 0.75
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

            // 1.9.114：预载触发阈值——读到本章该比例时触发预载管线
            // 补位；只影响触发时机，不影响预载章数和顺序。
            Picker("读到本章多少时开始预载", selection: $preloadThreshold) {
                Text("50%").tag(0.5)
                Text("75%").tag(0.75)
                Text("90%").tag(0.9)
            }
            .pickerStyle(.segmented)
            .disabled(preloadCount == 0)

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
