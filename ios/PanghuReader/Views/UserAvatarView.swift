import SwiftUI

/// 头像：本地模式读本机图片，后端模式优先读后端头像（data URL 或图片地址）。
struct UserAvatarView: View {
    let localImage: UIImage?
    let remoteAvatar: String
    var size: CGFloat = 46

    private var remoteImage: UIImage? {
        guard remoteAvatar.hasPrefix("data:image/") else { return nil }
        return UserAvatarStore.image(from: remoteAvatar)
    }

    private var remoteURL: URL? {
        UserAvatarStore.avatarURL(remoteAvatar)
    }

    var body: some View {
        Group {
            if let localImage {
                Image(uiImage: localImage)
                    .resizable()
                    .scaledToFill()
            } else if let remoteImage {
                Image(uiImage: remoteImage)
                    .resizable()
                    .scaledToFill()
            } else if let remoteURL {
                AsyncImage(url: remoteURL) { phase in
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
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.95, green: 0.88, blue: 0.72), Color(red: 0.87, green: 0.74, blue: 0.52)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "person.fill")
                .font(.system(size: size * 0.42))
                .foregroundStyle(Color.black.opacity(0.35))
        }
    }
}
