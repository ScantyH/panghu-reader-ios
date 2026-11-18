import SwiftUI

struct SplashView: View {
    var body: some View {
        ZStack {
            Color(red: 0.97, green: 0.94, blue: 0.89)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Image("LaunchLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 108, height: 108)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                Text("胖虎阅读")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(Color(red: 0.42, green: 0.31, blue: 0.20))
                ProgressView()
                    .tint(Color(red: 0.85, green: 0.55, blue: 0.16))
            }
        }
    }
}

struct ErrorView: View {
    let message: String
    let onRetry: () -> Void
    let onSettings: () -> Void

    var body: some View {
        ZStack {
            Color(.systemBackground).opacity(0.96).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 44, weight: .light))
                    .foregroundColor(.secondary)
                Text("打不开页面")
                    .font(.title3.weight(.semibold))
                Text(message)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 32)
                HStack(spacing: 12) {
                    Button("重试", action: onRetry)
                        .buttonStyle(.borderedProminent)
                    Button("设置", action: onSettings)
                        .buttonStyle(.bordered)
                }
                .padding(.top, 6)
            }
            .padding(24)
        }
    }
}
