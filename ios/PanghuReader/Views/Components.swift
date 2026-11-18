import SwiftUI

struct CoverImage: View {
    let url: URL?
    var name: String = ""

    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.18))) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            case .failure:
                placeholder
            case .empty:
                ZStack {
                    Color(uiColor: .tertiarySystemFill)
                    ProgressView().controlSize(.small)
                }
            @unknown default:
                placeholder
            }
        }
    }

    private var placeholder: some View {
        ZStack {
            Color(uiColor: .secondarySystemFill)
            Text(String(name.prefix(6)))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(6)
        }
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
