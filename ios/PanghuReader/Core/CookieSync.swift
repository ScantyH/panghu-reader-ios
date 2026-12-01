import Foundation
import WebKit

/// WKWebView 的 Cookie 与 HTTPCookieStorage（原生请求桥）双向同步。
/// 书源登录态通常发生在 WKWebView 里，而规则源/WebView 源的原生 http 桥用的是
/// HTTPCookieStorage；不同步就会出现“登录了但搜索仍 403”。
enum CookieSync {
    static func sync(from webView: WKWebView) {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        store.getAllCookies { cookies in
            for cookie in cookies {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
        }
    }

    static func seed(into webView: WKWebView) {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in HTTPCookieStorage.shared.cookies ?? [] {
            store.setCookie(cookie)
        }
    }
}
