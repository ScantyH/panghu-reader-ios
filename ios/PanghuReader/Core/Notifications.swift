import Foundation

extension Notification.Name {
    /// 服务端返回 NEED_LOGIN（会话被删/过期）时广播，根视图收到后回登录页。
    static let panghuNeedsLogin = Notification.Name("panghu.needsLogin")
    /// 服务端拒写了本次进度（object 是服务端权威 Progress）：
    /// 阅读器收到后直接采用该位置。见 BackendReaderDataProvider。
    static let phProgressRejected = Notification.Name("panghu.progressRejected")
}
