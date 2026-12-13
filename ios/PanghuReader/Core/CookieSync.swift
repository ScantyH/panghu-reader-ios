import Foundation
import WebKit

extension Notification.Name {
    /// 书源登录成功（Cookie 变化或页面特征命中）后广播，
    /// userInfo["sourceURL"] 为书源地址；Store 收到后刷新各 lane 共享状态。
    static let phSourceLoginSucceeded = Notification.Name("ph.sourceLoginSucceeded")
}

/// WKWebView 的 Cookie 与 HTTPCookieStorage（原生请求桥）双向同步。
/// 书源登录态通常发生在 WKWebView 里，而规则源/WebView 源的原生 http 桥用的是
/// HTTPCookieStorage；不同步就会出现“登录了但搜索仍 403”。
///
/// 重建不丢登录态（目标7）：全部 lane 共用 .default() 持久数据存储，销毁
/// 单个 lane 的 WebView 不清 Cookie；dispose/重建前再 await sync(from:)
/// 的完成版，把 WK 侧 Cookie 灌回 HTTPCookieStorage，新 lane prepare 时
/// await seed(into:) 把原生侧 Cookie 灌回 WK，两边都不靠时序碰运气。
enum CookieSync {
    static func sync(from webView: WKWebView) {
        sync(from: webView) {}
    }

    /// 带完成回调的同步：重建路径 await 它，确保登录 Cookie 已落原生存储
    /// 再 dispose 旧 lane / 建新 lane。
    static func sync(from webView: WKWebView, completion: @escaping () -> Void) {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        store.getAllCookies { cookies in
            for cookie in cookies {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
            DispatchQueue.main.async { completion() }
        }
    }

    /// 登录/阅读后把 WKWebView 里的全部 Cookie 灌进原生请求用的存储，再继续搜索。
    static func syncAll(completion: @escaping () -> Void) {
        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            for cookie in cookies { HTTPCookieStorage.shared.setCookie(cookie) }
            DispatchQueue.main.async { completion() }
        }
    }

    static func seed(into webView: WKWebView) {
        seed(into: webView) {}
    }

    /// 带完成回调的灌入：prepare 在加载书源页面前 await 它，
    /// 避免页面脚本先跑、登录 Cookie 后到的竞速。
    static func seed(into webView: WKWebView, completion: @escaping () -> Void) {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let cookies = HTTPCookieStorage.shared.cookies ?? []
        guard !cookies.isEmpty else {
            DispatchQueue.main.async { completion() }
            return
        }
        var remaining = cookies.count
        for cookie in cookies {
            store.setCookie(cookie) {
                remaining -= 1
                if remaining <= 0 {
                    DispatchQueue.main.async { completion() }
                }
            }
        }
    }

    /// 把单个 Cookie 同时写进原生存储与默认 WK 存储（桥接 cookie.set 用），
    /// 这样 lane 重建后两边都还在，不靠下一次 sync 碰运气。
    static func setCookieBoth(_ cookie: HTTPCookie) {
        HTTPCookieStorage.shared.setCookie(cookie)
        WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie)
    }

    /// 删除匹配 URL 的 Cookie（桥接 cookie.remove 用），两边存储一起删。
    static func removeCookies(for url: URL) {
        for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            for cookie in cookies where Self.cookie(cookie, matches: url) {
                store.delete(cookie)
            }
        }
    }

    private static func cookie(_ cookie: HTTPCookie, matches url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let domain = cookie.domain.lowercased().hasPrefix(".")
            ? String(cookie.domain.lowercased().dropFirst())
            : cookie.domain.lowercased()
        return host == domain || host.hasSuffix("." + domain)
    }

    // MARK: - 登录成功检测（目标10）

    /// 登录信号：Cookie 新增/变化（最可靠）、页面特征命中、或无信号。
    enum LoginSignal: Equatable {
        case cookieChanged(names: [String])
        case pageFeature(String)
        case none
    }

    /// 某 URL 当前 Cookie 快照（名 → 值），登录前后各拍一张比对。
    static func snapshot(for url: URL?) -> [String: String] {
        guard let url else { return [:] }
        var out: [String: String] = [:]
        for cookie in HTTPCookieStorage.shared.cookies(for: url) ?? [] {
            out[cookie.name] = cookie.value
        }
        return out
    }

    /// 已知与登录无关的 Cookie 名片段（统计/风控），变化不算登录成功。
    private static let ignoredCookieFragments = [
        "_ga", "_gid", "hm_", "Hm_", "acw_tc", "cdn_sec", "__cf", "cf_clearance",
    ]

    /// 比对登录前后快照：出现新的非统计 Cookie、或已有 Cookie 值变化，
    /// 视为登录态建立。删 Cookie（退出登录）不算成功。
    static func detectCookieChange(
        before: [String: String], after: [String: String]
    ) -> LoginSignal {
        var changed: [String] = []
        for (name, value) in after where before[name] != value {
            if ignoredCookieFragments.contains(where: { name.contains($0) }) { continue }
            if value.isEmpty { continue }
            changed.append(name)
        }
        return changed.isEmpty ? .none : .cookieChanged(names: changed.sorted())
    }

    /// 页面特征检测：出现已登录才有的入口文案、且没有未登录提示时命中。
    /// 保守口径：特征词必须与“请登录/未登录”互斥，避免登录页本身误判。
    static func detectPageFeature(html: String) -> LoginSignal {
        guard !html.isEmpty else { return .none }
        let loggedOutMarks = ["请先登录", "请登录", "未登录", "登录后查看", "登录后阅读"]
        if loggedOutMarks.contains(where: { html.contains($0) }) { return .none }
        let features = ["退出登录", "注销登录", "我的书架", "个人中心", "账号设置", "我的账户"]
        for feature in features where html.contains(feature) {
            return .pageFeature(feature)
        }
        return .none
    }

    /// 综合检测并广播：Cookie 变化优先，其次页面特征；命中后记
    /// loginDetectedAt 变量并广播 phSourceLoginSucceeded 供 Store 刷新
    /// 各 lane。返回信号供调用方决定是否继续（如 startBrowser 返回）。
    @discardableResult
    static func checkLoginSuccess(
        sourceURL: String,
        before: [String: String],
        url: URL?,
        html: String = ""
    ) -> LoginSignal {
        var signal = detectCookieChange(before: before, after: snapshot(for: url))
        if signal == .none {
            signal = detectPageFeature(html: html)
        }
        guard signal != .none else { return signal }
        OfflineSourceVars.setValue(
            String(Int(Date().timeIntervalSince1970)),
            forKey: "loginDetectedAt", sourceURL: sourceURL)
        NotificationCenter.default.post(
            name: .phSourceLoginSucceeded, object: nil,
            userInfo: ["sourceURL": sourceURL])
        return signal
    }
}
