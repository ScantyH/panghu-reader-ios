import SwiftUI

/// 打开一本书的开场动画：书从中间弹出 → 变大 → 书页翻开 → 露出阅读界面。
struct BookOpeningView<Content: View>: View {
    let coverURL: URL?
    let title: String
    let content: Content

    @State private var scale: CGFloat = 0.55
    @State private var rotation: Double = 0
    @State private var coverOpacity: Double = 1
    @State private var contentVisible = false
    @State private var coverVisible = true

    init(coverURL: URL?, title: String, @ViewBuilder content: () -> Content) {
        self.coverURL = coverURL
        self.title = title
        self.content = content()
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            content
                .opacity(contentVisible ? 1 : 0)
            if coverVisible {
                ZStack {
                    Color.black.opacity(0.78).ignoresSafeArea()
                    VStack(spacing: 18) {
                        cover
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                }
                .opacity(coverOpacity)
                .opacity(coverVisible ? 1 : 0)
            }
        }
        .task { await play() }
    }

    private var cover: some View {
        Group {
            if let coverURL {
                AsyncImage(url: coverURL) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: 208, height: 292)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.12)))
        .shadow(color: .black.opacity(0.55), radius: 30, y: 16)
        .scaleEffect(scale)
        .rotation3DEffect(
            .degrees(rotation),
            axis: (x: 0, y: 1, z: 0),
            anchor: .leading,
            perspective: 0.55
        )
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.93, green: 0.87, blue: 0.74), Color(red: 0.85, green: 0.74, blue: 0.55)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(spacing: 10) {
                Image(systemName: "book.closed.fill")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.black.opacity(0.25))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.55))
                    .lineLimit(4)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
        }
    }

    private func play() async {
        try? await Task.sleep(nanoseconds: 120_000_000)
        withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) {
            scale = 1.0
        }
        try? await Task.sleep(nanoseconds: 460_000_000)
        withAnimation(.easeInOut(duration: 0.45)) {
            rotation = -96
        }
        try? await Task.sleep(nanoseconds: 380_000_000)
        withAnimation(.easeInOut(duration: 0.28)) {
            contentVisible = true
            coverOpacity = 0
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        withAnimation(.easeOut(duration: 0.2)) {
            coverVisible = false
        }
    }
}
