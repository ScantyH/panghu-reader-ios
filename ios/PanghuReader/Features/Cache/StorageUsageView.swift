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
    @State private var confirmingCategory: AppCache.Category?
    @State private var confirmingLayoutOnly = false
    @State private var clearing = false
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
            Segment(id: "audio", name: "已下载音频", bytes: usage.audioBytes, color: Color(red: 0.85, green: 0.35, blue: 0.55)),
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
        .confirmationDialog("清除全部缓存？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清除 \(format(usage.totalBytes))", role: .destructive) {
                Task { await clear() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清除图片与请求、正文与互动、已下载音频三组缓存；本地书、本地导入音频、自定义阅读背景与本地头像不会删除。已下载音频删后可重新下载。")
        }
        .confirmationDialog(
            confirmingCategory.map { "清除「\($0.title)」？" } ?? "清除缓存？",
            isPresented: Binding(
                get: { confirmingCategory != nil },
                set: { if !$0 { confirmingCategory = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let category = confirmingCategory {
                Button("清除 \(format(category.bytes(in: usage)))", role: .destructive) {
                    confirmingCategory = nil
                    Task { await clearCategory(category) }
                }
            }
            Button("取消", role: .cancel) { confirmingCategory = nil }
        } message: {
            Text(categoryClearMessage)
        }
        .confirmationDialog("只清除排版缓存？", isPresented: $confirmingLayoutOnly, titleVisibility: .visible) {
            Button("清除 \(format(usage.layoutBytes))", role: .destructive) {
                Task { await clearLayoutOnly() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删可重算的排版产物，正文与评论保留，下次打开自动重排。")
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

    /// 三分类清理（孤岛口径）：每组一行名称+占用+清理按钮，
    /// 组内保留胖虎细分行；排版产物另给单独入口（可重算）。
    private var categoryCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            categoryGroup(
                category: .imageAndRequest,
                detail: "封面 \(format(usage.coverBytes)) · 卡图 \(format(usage.cardImageBytes)) · 网络/短缓存 \(format(usage.urlCacheBytes + usage.httpCacheBytes))"
            )
            Divider().padding(.leading, 22)
            categoryGroup(
                category: .textAndInteraction,
                detail: "正文 \(format(usage.chapterBytes)) · 段评/本章说 \(format(usage.commentBytes)) · 排版 \(format(usage.layoutBytes)) · 目录/其它 \(format(usage.otherBytes))"
            )
            if usage.layoutBytes > 0 {
                HStack {
                    Text("只清排版缓存（可重算）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清除") { confirmingLayoutOnly = true }
                        .font(.caption.weight(.semibold))
                        .disabled(clearing)
                }
                .padding(.leading, 22)
                .padding(.bottom, 10)
            }
            Divider().padding(.leading, 22)
            categoryGroup(
                category: .audio,
                detail: "已下载有声书集，删后可重新下载；本地导入不计"
            )
            if session.localMode, localBytes > 0 {
                Divider().padding(.leading, 22)
                HStack(spacing: 12) {
                    Circle().fill(localColor).frame(width: 10, height: 10)
                    Text("本地书（用户数据）").font(.subheadline)
                    Spacer()
                    Text(format(localBytes)).font(.subheadline.monospacedDigit())
                }
                .padding(.vertical, 13)
            }
        }
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func categoryGroup(category: AppCache.Category, detail: String) -> some View {
        let bytes = category.bytes(in: usage)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 12) {
                Circle()
                    .fill(categoryColor(category))
                    .frame(width: 10, height: 10)
                Text(category.title).font(.subheadline.weight(.medium))
                Spacer()
                Text(percent(bytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(format(bytes))
                    .font(.subheadline.monospacedDigit())
                    .frame(width: 82, alignment: .trailing)
                Button("清除") { confirmingCategory = category }
                    .font(.caption.weight(.semibold))
                    .disabled(bytes == 0 || clearing)
            }
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.leading, 22)
        }
        .padding(.vertical, 13)
    }

    private func categoryColor(_ category: AppCache.Category) -> Color {
        switch category {
        case .imageAndRequest: return imageColor
        case .textAndInteraction: return chapterColor
        case .audio: return Color(red: 0.85, green: 0.35, blue: 0.55)
        }
    }

    private var categoryClearMessage: String {
        switch confirmingCategory {
        case .imageAndRequest:
            return "只清封面/卡图/网络与请求短缓存，正文、评论和音频保留；书源登录态不动。"
        case .textAndInteraction:
            return "只清正文、段评/本章说、目录与排版产物，图片和音频保留；下次打开重新拉取。"
        case .audio:
            return "只删已下载有声书集的本地文件，集与远程地址保留、可重新下载；本地导入音频不动。"
        case nil:
            return ""
        }
    }

    /// 小号胶囊按钮：比整行铺满的按钮更精致。
    private var clearButton: some View {
        HStack {
            Spacer()
            Button {
                confirmingClear = true
            } label: {
                Text(usage.totalBytes > 0 ? "清除全部缓存 \(format(usage.totalBytes))" : "清除全部缓存")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(.primary)
            .controlSize(.regular)
            .disabled(usage.totalBytes == 0 || clearing)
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
                 ? "每 24 小时自动扫描一次；超过上限时优先删除最早的章节缓存，最后清除图片 / 网络缓存。已下载音频不参与自动清理。"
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
        usage = await AppCache.usage()
        localBytes = session.localMode ? library.storageBytes() : 0
        lastScan = AppCache.lastScanAt
        loading = false
    }

    private func clear() async {
        clearing = true
        loading = true
        let freed = await AppCache.clearAll()
        clearing = false
        await reload()
        message = freed > 0 ? "已清除 \(format(freed)) 缓存" : "没有可清除的缓存"
    }

    private func clearCategory(_ category: AppCache.Category) async {
        clearing = true
        loading = true
        let freed = await AppCache.clearCategory(category)
        clearing = false
        await reload()
        message = freed > 0
            ? "已清除「\(category.title)」\(format(freed))"
            : "「\(category.title)」没有可清除的缓存"
    }

    private func clearLayoutOnly() async {
        clearing = true
        loading = true
        let freed = usage.layoutBytes
        AppCache.clearLayoutOnly()
        clearing = false
        await reload()
        message = freed > 0 ? "已清除排版缓存 \(format(freed))" : "没有排版缓存"
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func percent(_ bytes: Int64) -> String {
        guard total > 0 else { return "0%" }
        return String(format: "%.1f%%", Double(bytes) / Double(total) * 100)
    }
}
