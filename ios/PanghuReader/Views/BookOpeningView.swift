import SwiftUI
import UIKit

/// 打开一本书：封面像被捧起，从中间翻开成双页，再淡入阅读界面（不出现手）。
struct BookOpeningView<Content: View>: View {
    let coverURL: URL?
    let title: String
    let content: Content

    @State private var coverImage: UIImage?
    @State private var scale: CGFloat = 0.55
    @State private var openAngle: Double = 0
    @State private var spreadOpacity: Double = 0
    @State private var contentVisible = false
    @State private var overlayOpacity: Double = 1
    @State private var showCover = true
    @State private var showContent = false

    private let coverSize = CGSize(width: 220, height: 308)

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

            if showContent {
                ZStack {
                    Color.black.opacity(0.86).ignoresSafeArea()
                    VStack(spacing: 18) {
                        book
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                    .opacity(overlayOpacity)
                }
                .opacity(showCover ? 1 : 0)
            }
        }
        .task {
            await loadCover()
            await play()
        }
    }

    private var book: some View {
        ZStack {
            // 打开后露出的双页
            spread
                .opacity(spreadOpacity)
                .scaleEffect(scale)

            // 封面左右两半，绕中缝旋转
            HStack(spacing: 0) {
                coverHalf(isLeft: true)
                    .rotation3DEffect(
                        .degrees(-openAngle),
                        axis: (x: 0, y: 1, z: 0),
                        anchor: .trailing,
                        perspective: 0.7
                    )
                coverHalf(isLeft: false)
                    .rotation3DEffect(
                        .degrees(openAngle),
                        axis: (x: 0, y: 1, z: 0),
                        anchor: .leading,
                        perspective: 0.7
                    )
            }
            .scaleEffect(scale)
            .shadow(color: .black.opacity(0.5), radius: 28, y: 14)
        }
        .frame(width: coverSize.width, height: coverSize.height)
    }

    private var spread: some View {
        HStack(spacing: 2) {
            pagePanel(isRight: false)
            pagePanel(isRight: true)
        }
        .background(Color(red: 0.92, green: 0.88, blue: 0.79))
        .overlay(
            LinearGradient(
                colors: [.black.opacity(0.15), .clear, .clear, .black.opacity(0.15)],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func pagePanel(isRight: Bool) -> some View {
        VStack(alignment: isRight ? .leading : .trailing, spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(red: 0.32, green: 0.25, blue: 0.18))
                .lineLimit(3)
                .multilineTextAlignment(isRight ? .leading : .trailing)
            ForEach(0..<6, id: \.self) { line in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color(red: 0.55, green: 0.48, blue: 0.38).opacity(0.35))
                    .frame(height: 2)
                    .padding(.trailing, line % 3 == 2 ? 26 : 6)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: coverSize.width / 2, height: coverSize.height)
        .background(Color(red: 0.965, green: 0.945, blue: 0.90))
    }

    private func coverHalf(isLeft: Bool) -> some View {
        Group {
            if let coverImage {
                ZStack(alignment: isLeft ? .topLeading : .topTrailing) {
                    Image(uiImage: coverImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: coverSize.width, height: coverSize.height)
                        .offset(x: isLeft ? 0 : -coverSize.width / 2)
                }
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.95, green: 0.89, blue: 0.76), Color(red: 0.84, green: 0.73, blue: 0.55)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    if isLeft {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.black.opacity(0.5))
                            .multilineTextAlignment(.center)
                            .padding(14)
                    }
                }
            }
        }
        .frame(width: coverSize.width / 2, height: coverSize.height)
        .clipped()
        .overlay(
            LinearGradient(
                colors: isLeft ? [.white.opacity(0.18), .clear] : [.clear, .black.opacity(0.12)],
                startPoint: isLeft ? .leading : .trailing,
                endPoint: isLeft ? .trailing : .leading
            )
        )
    }

    private func loadCover() async {
        guard let coverURL else { return }
        if coverURL.isFileURL {
            if let data = try? Data(contentsOf: coverURL) {
                coverImage = UIImage(data: data)
            }
            return
        }
        var request = URLRequest(url: coverURL)
        request.timeoutInterval = 15
        if let (data, _) = try? await URLSession.shared.data(for: request) {
            coverImage = UIImage(data: data)
        }
    }

    private func play() async {
        showContent = true
        try? await Task.sleep(nanoseconds: 100_000_000)
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
            scale = 1
        }
        try? await Task.sleep(nanoseconds: 380_000_000)
        withAnimation(.easeInOut(duration: 0.72)) {
            openAngle = 88
            spreadOpacity = 1
        }
        try? await Task.sleep(nanoseconds: 760_000_000)
        withAnimation(.easeInOut(duration: 0.35)) {
            contentVisible = true
            overlayOpacity = 0
        }
        try? await Task.sleep(nanoseconds: 360_000_000)
        withAnimation(.easeOut(duration: 0.2)) {
            showCover = false
        }
    }
}
