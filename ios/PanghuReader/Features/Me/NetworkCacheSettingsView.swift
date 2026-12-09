import SwiftUI

struct NetworkCacheSettingsView: View {
    @AppStorage("reader.preloadCount") private var preloadCount = 5
    /// 1.9.114：预载触发阈值——读到本章该比例时触发预载管线补位，
    /// 默认 75%，50% / 75% / 90% 三档；与 ReaderView 同一设置项
    ///（reader.preloadThreshold）。
    @AppStorage("reader.preloadThreshold") private var preloadThreshold = 0.75
    @AppStorage("search.concurrency") private var searchConcurrency = 6

    @State private var limitMB = AppCache.limitMB
    @State private var lastScan = AppCache.lastScanAt

    var body: some View {
        Form {
            Section {
                Picker("缓存大小限制", selection: $limitMB) {
                    Text("500 MB").tag(500)
                    Text("1 GB").tag(1024)
                    Text("5 GB").tag(5120)
                    Text("10 GB").tag(10240)
                    Text("无限制").tag(0)
                }
                HStack {
                    Text("预加载章节")
                    Spacer()
                    Stepper("\(preloadCount)", value: $preloadCount, in: 0...20)
                }
                Text(preloadCount == 0 ? "已关闭自动预加载" : "当前会向后预加载 \(preloadCount) 章，并额外预加载上一章")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                // 1.9.114：预载触发阈值——读到本章该比例时触发预载
                // 管线补位；只影响触发时机，不影响预载章数和顺序。
                Picker("读到本章多少时开始预载", selection: $preloadThreshold) {
                    Text("50%").tag(0.5)
                    Text("75%").tag(0.75)
                    Text("90%").tag(0.9)
                }
                .pickerStyle(.segmented)
                .disabled(preloadCount == 0)
                Text(lastScan.map { "上次缓存扫描：\($0.formatted(date: .abbreviated, time: .shortened))" } ?? "尚未扫描")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } header: {
                Text("章节缓存")
            } footer: {
                Text("超过上限会优先清理最久未读取的章节缓存；每 24 小时自动扫描一次。清理缓存请到「存储用量」。")
            }

            Section {
                Stepper("搜索并发数 \(searchConcurrency)", value: $searchConcurrency, in: 1...10)
                Text("同时搜索的书源数量，越大越快但更耗性能。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } header: {
                Text("搜索")
            }
        }
        .navigationTitle("网络与缓存")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: limitMB) { newValue in
            AppCache.limitMB = newValue
            lastScan = AppCache.lastScanAt
        }
    }
}
