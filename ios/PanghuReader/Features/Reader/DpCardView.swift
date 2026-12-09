import SwiftUI

/// 正文里的热评 / 本章说卡片图。PNG/JPEG/SVG 统一走 DpCardImageLoader
/// 栅格化 + raw/cleaned 两层缓存，换背景按 palette 重新清洗；
/// 失败显示描述文字与重试，不静默消失。
@MainActor
struct DpCardView: View {
    let card: DpCard
    let theme: ReaderTheme
    let provider: (any ReaderDataProvider)?
    var tint: Color? = nil
    var palette: ReaderPalette? = nil
    var onRetry: (() -> Void)? = nil

    @State private var image: UIImage?
    @State private var loading = true
    @State private var attempt = 0

    private var resolvedPalette: ReaderPalette {
        palette ?? ReaderPalette.make(
            base: theme.tintBaseColor, text: theme.text,
            isDark: theme.isDark, scrimOpacity: 0
        )
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if loading {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(resolvedPalette.text.opacity(0.05))
                    .frame(height: 96)
                    .overlay(ProgressView())
            } else {
                fallback
            }
        }
        .frame(maxWidth: .infinity)
        .padding(8)
        .panghuGlass(cornerRadius: 18, tint: tint ?? resolvedPalette.glassTint)
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(resolvedPalette.text.opacity(0.12))
        )
        .task(id: "\(card.src)|\(resolvedPalette.signature)|\(attempt)") { await load() }
        .accessibilityLabel(card.alt.isEmpty ? "热评 / 本章说" : card.alt)
    }

    private var fallback: some View {
        VStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 18))
            Text(card.alt.isEmpty ? "热评 / 本章说" : card.alt)
                .font(.caption2)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Button("重试") {
                onRetry?()
                attempt += 1
            }
            .font(.caption2)
        }
        .foregroundStyle(resolvedPalette.secondaryText)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(
            resolvedPalette.text.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func load() async {
        loading = true
        defer { loading = false }
        image = await DpCardImageLoader.load(
            card: card,
            provider: provider,
            reference: UIColor(resolvedPalette.hotCardFill),
            accent: UIColor(resolvedPalette.accent)
        )
    }
}
