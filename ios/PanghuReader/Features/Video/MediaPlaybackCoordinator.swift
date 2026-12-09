import Foundation

/// 三路音频互斥：听书（TTS）、有声书、视频——播一路、停其他两路。
/// 用通知解耦：谁开始播就发一条，另两路收到后自己停。
/// （TTSController 是每个阅读器一个实例，通知方式不需要注册表；
/// 暂停不发通知，只“开始播”发，所以不会来回触发。）
enum MediaPlaybackKind: String {
    case tts
    case audiobook
    case video
}

extension Notification.Name {
    static let mediaPlaybackBegan = Notification.Name("PanghuMediaPlaybackBegan")
}

enum MediaPlaybackCoordinator {
    static func postBegan(_ kind: MediaPlaybackKind) {
        NotificationCenter.default.post(
            name: .mediaPlaybackBegan, object: nil,
            userInfo: ["kind": kind.rawValue])
    }

    /// 从通知里取种类；不是这三路的返回 nil。
    static func kind(from notification: Notification) -> MediaPlaybackKind? {
        guard let raw = notification.userInfo?["kind"] as? String else { return nil }
        return MediaPlaybackKind(rawValue: raw)
    }
}
