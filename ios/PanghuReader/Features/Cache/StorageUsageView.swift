import SwiftUI
import Foundation

struct StorageUsageView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject private var library = LocalLibrary.shared
    @State private var usage = AppCache.Usage()
    @State private var localBytes: Int64 = 0
    @State private var loading = true
    @State private var limitMB = AppCache.limitMB
    @State private var lastScan = AppCache.lastScanAt
    @State private var confirmingClear = false
    @State private var message: String?

    private let chapterColor = Color(red: 0.25, green: 0.47, blue: 0.95)
    private let commentColor = Color(red: 0.20, green: 0.68, blue: 0.35)
    private let imageColor = Color(red: 0.95, green: 0.63, blue: 0.20)
    private let otherColor = Color(red: 0.62, green: 0.62, blue: 0.68)
    private let localColor = Color(red: 0.38, green: 0.40, blue: 0.95)

    private struct Segment: Identifiable {
        let id: String
        let name: String
        let bytes: Int64
        let color: Color
    }

    private struct DonutSlice: Identifiable {
        let id: String
        let start: Double
        let end: Double
        let color: Color
    }

    private var segments: [Segment] {
        var list: [Segment] = [
            Segment(id: "chapter", name: "正文缓存", bytes: usage.chapterBytes, color: chapterColor),
            Segment(id: "comment", name: "段评 / 本章说", bytes: usage.commentBytes, color: commentColor),
            Segment(id: "image", name: "封面 / 图片", bytes: usage.imageBytes, color: imageColor),
            Segment(id: "layout", name: "排版缓存", bytes: usage.layoutBytes, color: Color(red: 0.55, green: 0.35, blue: 0.85)),
            Segment(id: "other", name: "目录 / 其它", bytes: usage.otherBytes, color: otherColor),
        ]
        if session.localMode, localBytes > 0 {
            list.append(Segment(id: "local", name: "本地书（用户数据）", bytes: localBytes, color: localColor))
        }
        return list
    }

    private var donutSlices: [DonutSlice] {
        let sum = max(1, Double(total))
        var cursor = 0.0
        var slices: [DonutSlice] = []
        for segment in segments {
            let start = cursor
            let end = start + Double(segment.bytes) / sum
            cursor = end
            guard segment.bytes > 0, end > start else { continue }
            slices.append(DonutSlice(id: segment.id, start: start, end: end, color: segment.color))
        }
        return slices
    }

    private var total: Int64 { usage.totalBytes + (session.localMode ? localBytes : 0) }
    private var limitBytes: Int64 { Int64(limitMB) * 1024 * 1024 }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                summaryCard
                categoryCard
                clearButton
                limitCard
                NetworkCacheCard()
                if session.localMode {
                    Text("本地书是用户数据，不会被「清除缓存」删除；缓存上限只约束阅读正文 / 段评与图片缓存。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("存储用量")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .confirmationDialog("清除缓存？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清除 \(format(usage.totalBytes))", role: .destructive) {
                Task { await clear() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(session.localMode
                 ? "只清除本机的正文、段评 / 本章说、图片和网络缓存，本地书不会被删除。"
                 : "会清除本机的正文、段评/本章说、图片和网络缓存；自定义阅读背景与本地头像不会删除。")
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .onChange(of: limitMB) { newValue in
            AppCache.limitMB = newValue
            Task { await reload() }
        }
    }

    private var summaryCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.06), lineWidth: 26)
                ForEach(donutSlices) { slice in
                    Circle()
                        .trim(from: slice.start, to: slice.end)
                        .stroke(slice.color, style: StrokeStyle(lineWidth: 26, lineCap: .butt))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 2) {
                    if loading && total == 0 {
                        ProgressView()
                    } else {
                        Text(format(total))
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                        Text(session.localMode ? "本地总占用" : "总缓存")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 208, height: 208)

            HStack(spacing: 6) {
                Text("已用 \(format(total))")
                if limitMB > 0 {
                    Text("· 上限 \(format(limitBytes))")
                } else {
                    Text("· 不限制")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var categoryCard: some View {
        VStack(spacing: 0) {
            ForEach(segments) { segment in
                HStack(spacing: 12) {
                    Circle()
                        .fill(segment.color)
                        .frame(width: 10, height: 10)
                    Text(segment.name)
                        .font(.subheadline)
                    Spacer()
                    Text(percent(segment.bytes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(format(segment.bytes))
                        .font(.subheadline.monospacedDigit())
                        .frame(width: 82, alignment: .trailing)
                }
                .padding(.vertical, 13)
                if segment.id != segments.last?.id {
                    Divider().padding(.leading, 22)
                }
            }
        }
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// 小号胶囊按钮：比整行铺满的按钮更精致。
    private var clearButton: some View {
        HStack {
            Spacer()
            Button {
                confirmingClear = true
            } label: {
                Text(usage.totalBytes > 0 ? "清除缓存 \(format(usage.totalBytes))" : "清除缓存")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.primary)
            .controlSize(.regular)
            .disabled(usage.totalBytes == 0)
            Spacer()
        }
    }

    private var limitCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("缓存大小限制")
                    .font(.headline)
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
                ProgressView(value: min(1, Double(usage.totalBytes) / Double(max(1, limitBytes))))
                    .tint(usage.totalBytes > limitBytes ? .red : .primary)
            }

            Text(limitMB > 0
                 ? "每 24 小时自动扫描一次；超过上限时优先删除最早的章节缓存，最后清除图片 / 网络缓存。"
                 : "当前不限制缓存大小；仍会每 24 小时自动扫描一次缓存用量。")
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

    private func reload() async {
        loading = true
        let result = await Task.detached(priority: .userInitiated) {
            AppCache.usage()
        }.value
        usage = result
        localBytes = session.localMode ? library.storageBytes() : 0
        lastScan = AppCache.lastScanAt
        loading = false
    }

    private func clear() async {
        loading = true
        let freed = await Task.detached(priority: .userInitiated) {
            AppCache.clearAll()
        }.value
        await reload()
        message = freed > 0 ? "已清除 \(format(freed)) 缓存" : "没有可清除的缓存"
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func percent(_ bytes: Int64) -> String {
        guard total > 0 else { return "0%" }
        return String(format: "%.1f%%", Double(bytes) / Double(total) * 100)
    }
}
