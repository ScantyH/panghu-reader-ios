import SwiftUI

struct CoverImage: View {
    let url: URL?
    var name: String = ""

    var body: some View {
        CachedCoverImage(url: url, name: name)
    }
}

struct ReadingProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(uiColor: .systemFill))
                Capsule()
                    .fill(Color.primary)
                    .frame(width: max(2, geometry.size.width * min(1, max(0, value))))
            }
        }
        .frame(height: 3)
    }
}

struct ErrorState: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("连不上服务")
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(.primary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

/// 优化6 书源能力行：名称 + 状态（支持/不支持/未验证）+ 依据。
/// 书源详情页「支持能力」板块共用，不支持不冒充、未验证明说。
struct SourceCapabilityRow: View {
    let capability: SourceCapability

    private var stateColor: Color {
        switch capability.state {
        case .supported: return .green
        case .unsupported: return .red
        case .unverified: return .orange
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(capability.name)
                Text(capability.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(capability.state.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(stateColor)
        }
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 24)
    }
}

extension Book {
    /// 全书进度 0…1
    var progressFraction: Double {
        guard totalChapterNum > 0 else { return 0 }
        return min(1, max(0, Double(durChapterIndex + 1) / Double(totalChapterNum)))
    }

    var unreadCount: Int {
        guard totalChapterNum > 0 else { return 0 }
        return max(0, totalChapterNum - durChapterIndex - 1)
    }
}
