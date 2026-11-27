import SwiftUI

struct LocalStorageUsageView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @State private var localBytes: Int64 = 0
    @State private var usage = AppCache.Usage()
    @State private var loading = true
    @State private var limitMB = AppCache.limitMB
    @State private var lastScan = AppCache.lastScanAt
    @State private var confirmingClear = false
    @State private var message: String?

    private var totalBytes: Int64 { localBytes + usage.totalBytes }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                summaryCard
                categoryCard
                limitCard
                NetworkCacheCard()
                Button {
                    confirmingClear = true
                } label: {
                    Text("清除阅读缓存")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(usage.totalBytes == 0)

                Text("本地书是用户数据，不会被“清除阅读缓存”删除；缓存上限只约束阅读正文/段评与图片缓存。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("存储用量")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .onChange(of: limitMB) { newValue in
            AppCache.limitMB = newValue
            Task { await reload() }
        }
        .confirmationDialog("清除阅读缓存？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清除 \(format(usage.totalBytes))", role: .destructive) {
                Task {
                    let freed = AppCache.clearAll()
                    await reload()
                    message = "已清除 \(format(freed))"
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只清除阅读正文/段评缓存和图片缓存，本地书不会被删除。")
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

    private var summaryCard: some View {
        VStack(spacing: 10) {
            Text(format(totalBytes))
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            Text("本地模式总占用")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var categoryCard: some View {
        VStack(spacing: 0) {
            row("本地书（用户数据）", localBytes, .blue)
            Divider().padding(.leading, 16)
            row("阅读正文 / 段评缓存", usage.chapterBytes + usage.commentBytes + usage.otherBytes, .green)
            Divider().padding(.leading, 16)
            row("封面 / 图片缓存", usage.imageBytes, .orange)
        }
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var limitCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("缓存大小限制").font(.headline)
                Spacer()
                Picker("缓存大小限制", selection: $limitMB) {
                    Text("500 MB").tag(500)
                    Text("1 GB").tag(1024)
                    Text("5 GB").tag(5120)
                    Text("10 GB").tag(10240)
                    Text("无限制").tag(0)
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            if limitMB > 0 {
                ProgressView(value: min(1, Double(usage.totalBytes) / Double(max(1, limitMB * 1024 * 1024))))
                    .tint(usage.totalBytes > limitMB * 1024 * 1024 ? .red : .blue)
            }
            Text(limitMB > 0
                 ? "每 24 小时自动扫描一次；超过上限时先清理最早的阅读/图片缓存，不会删除本地书。"
                 : "当前不限制缓存大小；仍会每 24 小时自动扫描一次。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(lastScan.map { "上次扫描：\($0.formatted(date: .abbreviated, time: .shortened))" } ?? "尚未扫描")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func row(_ title: String, _ bytes: Int64, _ color: Color) -> some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(title).font(.subheadline)
            Spacer()
            Text(format(bytes)).font(.subheadline.monospacedDigit())
        }
        .padding(.vertical, 14)
    }

    private func reload() async {
        loading = true
        let local = library.storageBytes()
        let cache = await Task.detached(priority: .userInitiated) { AppCache.usage() }.value
        localBytes = local
        usage = cache
        lastScan = AppCache.lastScanAt
        loading = false
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
