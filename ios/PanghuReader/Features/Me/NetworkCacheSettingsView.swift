import SwiftUI

struct NetworkCacheSettingsView: View {
    var localMode: Bool = false
    @AppStorage("reader.preloadCount") private var preloadCount = 5
    @AppStorage("search.concurrency") private var searchConcurrency = 6

    @State private var limitMB = AppCache.limitMB
    @State private var lastScan = AppCache.lastScanAt
    @State private var confirmingClear = false
    @State private var message: String?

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
                Text(preloadCount == 0 ? "已关闭自动预加载" : "当前会向后预加载 \(preloadCount) 章")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(lastScan.map { "上次缓存扫描：\($0.formatted(date: .abbreviated, time: .shortened))" } ?? "尚未扫描")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } header: {
                Text("章节缓存")
            } footer: {
                Text("超过上限会优先清理最久未读取的章节缓存；每 24 小时自动扫描一次。")
            }

            Section {
                Stepper("搜索并发数 \(searchConcurrency)", value: $searchConcurrency, in: 1...12)
                Text("同时搜索的书源数量，越大越快但更耗性能。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } header: {
                Text("搜索")
            }

            Section {
                Button(role: .destructive) {
                    confirmingClear = true
                } label: {
                    Label("清除阅读与图片缓存", systemImage: "trash")
                }
                NavigationLink {
                    if localMode {
                        LocalStorageUsageView()
                    } else {
                        StorageUsageView()
                    }
                } label: {
                    Label("查看存储用量", systemImage: "chart.pie")
                }
            } footer: {
                Text("清理缓存不会删除书架、本地书、书签或阅读进度。")
            }
        }
        .navigationTitle("网络与缓存")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: limitMB) { newValue in
            AppCache.limitMB = newValue
            lastScan = AppCache.lastScanAt
        }
        .confirmationDialog("清除阅读与图片缓存？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                let freed = AppCache.clearAll()
                message = "已清除 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("不会删除书架、本地书、书签或阅读进度。")
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }
}
