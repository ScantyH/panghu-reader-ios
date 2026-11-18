import Foundation

extension Notification.Name {
    /// 服务端返回 NEED_LOGIN（会话被删/过期）时广播，根视图收到后回登录页。
    static let panghuNeedsLogin = Notification.Name("panghu.needsLogin")
}
