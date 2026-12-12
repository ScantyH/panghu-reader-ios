import Foundation
import WebKit
import CryptoKit
import UIKit

/// 在 App 内跑 WebView 书源：把书源的 HTML 脚本放进离屏 WKWebView，
/// 用原生桥接 `flutter_inappwebview.callHandler`（http / cookie / cache / variable），
/// 脚本里自带的签名、加密逻辑仍然在 JS 里执行，不依赖后端。
@MainActor
final class WebSourceRuntime: NSObject, WKScriptMessageHandler, WKNavigationDelegate, OfflineBookRuntime {
    let source: OfflineSource
    private(set) var isReady = false

    private var webView: WKWebView?
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var navigationFinished = false
    private var vars: [String: String] = [:]
    private var cache: [String: String] = [:]
    private let deviceID: String

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    init(source: OfflineSource) throws {
        self.source = source
        vars = OfflineSourceVars.load(source.bookSourceUrl)
        cache = UserDefaults.standard.dictionary(forKey: "offline.cache.\(source.bookSourceUrl)") as? [String: String] ?? [:]
        if let existing = cache["pyqdDid"], !existing.isEmpty {
            deviceID = existing
        } else {
            deviceID = "ios-" + UUID().uuidString.lowercased()
            cache["pyqdDid"] = deviceID
        }
        super.init()
        if !source.html.isEmpty {
            setupWebView()
        }
    }

    private func setupWebView() {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(self, name: "sourceBridge")

        let webView = WKWebView(frame: CGRect(x: -4, y: -4, width: 2, height: 2), configuration: configuration)
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.alpha = 0.01
        webView.customUserAgent = Self.userAgent
        self.webView = webView
        // 挂到窗口上，避免离屏 WebView 的定时器/网络被系统挂起
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            window.addSubview(webView)
        }
    }

    func prepare() async throws {
        guard !source.html.isEmpty else {
            throw LocalLibraryError.message("这个书源不是 WebView 书源，离线规则引擎尚未支持")
        }
        guard !isReady else { return }
        guard let webView else { throw LocalLibraryError.message("WebView 创建失败") }

        let jquery = loadJQuery()
        let shim = jquery + "\n" + Self.bridgeShim
        webView.configuration.userContentController.addUserScript(
            WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navigationContinuation = continuation
            navigationFinished = false
            let html = rewrittenHTML()
            if let base = URL(string: source.bookSourceUrl) {
                webView.loadHTMLString(html, baseURL: base)
            } else {
                webView.loadHTMLString(html, baseURL: nil)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if !self.navigationFinished {
                    self.finishNavigation(error: LocalLibraryError.message("书源页面加载超时"))
                }
            }
        }

        // 给页面脚本一点初始化时间
        try? await Task.sleep(nanoseconds: 400_000_000)
        _ = try? await webView.evaluateJavaScript(Self.exportShim)
        isReady = true
        Diagnostics.shared.record("SOURCE", "已载入书源 \(source.name)")
    }

    private func rewrittenHTML() -> String {
        var html = source.html
        for pair in source.rewrites {
            let parts = pair.components(separatedBy: "=>")
            if parts.count == 2, !parts[0].isEmpty {
                html = html.replacingOccurrences(of: parts[0], with: parts[1])
            }
        }
        return html
    }

    private func loadJQuery() -> String {
        if let url = Bundle.main.url(forResource: "jquery.min", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return ""
    }

    private func finishNavigation(error: Error?) {
        navigationFinished = true
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    // MARK: - 调用书源函数

    func call(_ function: String, _ args: [Any]) async throws -> Any? {
        guard isReady, let webView else {
            throw LocalLibraryError.message("书源还没有准备好")
        }
        let argsData = try JSONSerialization.data(withJSONObject: args)
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        let js = """
        if (!window.__sourceRuntime || typeof window.__sourceRuntime.\(function) !== 'function') {
          throw new Error('书源没有实现 \(function)');
        }
        return await window.__sourceRuntime.\(function).apply(window, \(argsJSON));
        """
        let result = try await webView.callAsyncJavaScript(
            js,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        return result
    }

    func search(_ keyword: String, page: Int) async throws -> [Any] {
        let value = try await call("search", [keyword, page])
        return OfflineSourceStore.mapResults(value)
    }

    func info(_ bookUrl: String) async throws -> Any? {
        try await call("info", [bookUrl])
    }

    func chapters(tocUrl: String) async throws -> [OfflineChapter] {
        let value = try await call("chapter", [tocUrl])
        return OfflineSourceStore.mapChapters(value, base: source.bookSourceUrl)
    }

    func content(chapterUrl: String) async throws -> String {
        let value = try await call("content", [chapterUrl])
        if let text = value as? String { return text }
        if let dict = value as? [String: Any], let text = dict["content"] as? String { return text }
        return ""
    }

    func qget(_ url: String) async throws -> String? {
        // 1.9.168 孤岛分组隔离：qget 8 秒封顶（并发闸在调用方 directPanel 分道），
        // 不再整章面板无上限挤同一个 WKWebView 的 JS 线程；超时后
        // 底层 JS 可能成僵尸跑完，闸把僵尸数量封在 4 以内。
        let result = await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in try? await self.qgetRaw(url) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                return nil
            }
            var first: String? = nil
            for await value in group {
                first = value
                group.cancelAll()
                break
            }
            return first
        }
        return result
    }

    private func qgetRaw(_ url: String) async throws -> String? {
        guard isReady, let webView else { return nil }
        let js = """
        var fn = null;
        try { fn = (typeof qget === 'function') ? qget : null; } catch (e) {}
        if (!fn && typeof window.qget === 'function') fn = window.qget;
        if (!fn) return null;
        var r = await fn(url);
        if (r == null) return null;
        if (typeof r === 'string') return r;
        if (r.statusCode && Number(r.statusCode) >= 400) return null;
        if (r.data != null) return (typeof r.data === 'string') ? r.data : JSON.stringify(r.data);
        return JSON.stringify(r);
        """
        let value = try? await webView.callAsyncJavaScript(
            js, arguments: ["url": url], in: nil, contentWorld: .page)
        return value as? String
    }

    func dispose() {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "sourceBridge")
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        isReady = false
    }

    // MARK: - 导航

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        CookieSync.sync(from: webView)
        finishNavigation(error: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishNavigation(error: error)
    }

    // MARK: - 桥接

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "sourceBridge",
              let body = message.body as? [String: Any],
              let callID = body["id"] as? Int,
              let name = body["name"] as? String else { return }
        let args = body["args"] as? [Any] ?? []
        Task { @MainActor in
            let payload = await handleBridge(name: name, args: args)
            resolve(callID: callID, payload: payload)
        }
    }

    private func resolve(callID: Int, payload: Any) {
        guard let webView else { return }
        let data: Data
        if JSONSerialization.isValidJSONObject(payload),
           let encoded = try? JSONSerialization.data(withJSONObject: payload) {
            data = encoded
        } else if let text = payload as? String,
                  let encoded = try? JSONSerialization.data(withJSONObject: [text]),
                  let wrapped = String(data: encoded, encoding: .utf8) {
            // 字符串直接作为 JSON 字符串传入
            data = Data(wrapped.dropFirst().dropLast().utf8)
        } else {
            data = Data("null".utf8)
        }
        let json = String(decoding: data, as: UTF8.self)
        webView.evaluateJavaScript("window.__bridgeResolve(\(callID), \(json));")
    }

    private func handleBridge(name: String, args: [Any]) async -> Any {
        switch name {
        case "getVariable":
            let key = String(describing: args.first ?? "")
            return vars[key] ?? ""
        case "setVariable":
            let key = String(describing: args.first ?? "")
            let value = String(describing: args.dropFirst().first ?? "")
            vars[key] = value
            persistVars()
            return value
        case "http":
            return await performHTTP(args)
        case "cookie.get", "cookie.getCookie":
            let url = String(describing: args.first ?? "")
            return cookies(for: url)
        case "cookie.set":
            setCookie(args)
            return ""
        case "cookie.setcookie":
            setCookie(args)
            return ""
        case "cookie.remove":
            return ""
        case "cache.get":
            let key = String(describing: args.first ?? "")
            return cacheValue(key)
        case "cache.set":
            let key = String(describing: args.first ?? "")
            let value = String(describing: args.dropFirst().first ?? "")
            cache[key] = value
            persistCache()
            return ""
        case "cache.remove":
            let key = String(describing: args.first ?? "")
            cache.removeValue(forKey: key)
            persistCache()
            return ""
        case "base64encode":
            return Data(String(describing: args.first ?? "").utf8).base64EncodedString()
        case "base64decode":
            let text = String(describing: args.first ?? "")
            if let data = Data(base64Encoded: text), let decoded = String(data: data, encoding: .utf8) {
                return decoded
            }
            return ""
        case "htmlToText":
            return htmlToText(String(describing: args.first ?? ""))
        case "getWebViewUA":
            return Self.userAgent
        case "id":
            return deviceID
        case "device":
            return "ios"
        case "version":
            return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        case "buildNumber":
            return Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        case "getsourceurl":
            return source.bookSourceUrl
        case "getReadBook":
            return String(describing: args.first ?? "")
        case "getdurChapterIndex":
            return args.first ?? 0
        case "getsearch":
            return String(describing: args.first ?? "")
        case "getLoginUser":
            return vars["loginUser"] ?? ""
        case "toTraditional", "toSimplified":
            return String(describing: args.first ?? "")
        case "utf8ToGbkUrlEncoded":
            return String(describing: args.first ?? "").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        case "log", "text", "showToast", "showLongToast", "addbook", "back", "voice",
             "showsvg", "startBrowserDp", "startBrowserDpwithHtml",
             "startBrowserDpWithShouldOverrideUrlLoading", "searchbook",
             "getVerificationCode", "setHtml", "showvideoplay":
            return ""
        case "getsvg", "addsvg":
            return []
        case "CookieJar":
            return true
        case "cache.allget":
            return UserDefaults.standard.string(forKey: "offline.globalCache." + String(describing: args.first ?? "")) ?? ""
        case "cache.allset":
            let key = String(describing: args.first ?? "")
            let value = String(describing: args.dropFirst().first ?? "")
            UserDefaults.standard.set(value, forKey: "offline.globalCache." + key)
            return ""
        case "cache.allremove":
            UserDefaults.standard.removeObject(forKey: "offline.globalCache." + String(describing: args.first ?? ""))
            return ""
        case "getWidth":
            return Int(UIScreen.main.bounds.width)
        case "getHeight":
            return Int(UIScreen.main.bounds.height)
        case "getDirectoryList":
            let bookUrl = String(describing: args.first ?? "")
            let chapters = ReaderCache.loadTOC(bookUrl: bookUrl) ?? []
            return chapters.map { ["index": $0.index, "name": $0.title, "url": $0.url] }
        case "refreshContent", "refreshExplore":
            NotificationCenter.default.post(name: .phShelfChanged, object: nil)
            return ""
        case "openurl":
            let raw = String(describing: args.first ?? "")
            if let url = URL(string: raw) {
                await MainActor.run { UIApplication.shared.open(url) }
            }
            return true
        case "putLyric":
            let book = String(describing: args.first ?? "")
            let index = String(describing: args.dropFirst().first ?? "")
            let lyric = String(describing: args.dropFirst(2).first ?? "")
            UserDefaults.standard.set(lyric, forKey: "offline.lyric.\(book).\(index)")
            return true
        case "startBrowser", "startBrowserWithShouldOverrideUrlLoading":
            let url = String(describing: args.first ?? "")
            let header = args.count > 2 ? String(describing: args[2]) : ""
            return await fetchText(url: url, headersJSON: header) ?? ""
        case "webviewajax":
            let url = String(describing: args.first ?? "")
            let body = args.count > 2 ? String(describing: args[2]) : ""
            let header = args.count > 3 ? String(describing: args[3]) : ""
            return await fetchText(url: url, headersJSON: header, method: "POST", body: body) ?? ""
        default:
            Diagnostics.shared.record("SOURCE", "bridge 未实现：\(name)")
            return ""
        }
    }

    private func cacheValue(_ key: String) -> String {
        let keyValue = vars["key"] ?? ""
        // 用户刚改过密钥时，旧 cache 里的 pyqdKey 可能还是失效值；变量优先。
        if (key == "pyqdKey" || key == "qdAuthKey"), !keyValue.isEmpty {
            return keyValue
        }
        if let value = cache[key], !value.isEmpty { return value }
        switch key {
        case "pyqdKey", "qdAuthKey":
            return keyValue
        case "pyqdDid":
            return deviceID
        case "qdAuthToken":
            guard !keyValue.isEmpty else { return "" }
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            return Self.md5("\(keyValue)|\(stamp)")
        case "LoginInfo":
            guard !keyValue.isEmpty else { return "" }
            return "{\"书源密钥\":\"\(keyValue)\",\"key\":\"\(keyValue)\"}"
        default:
            return ""
        }
    }

    private static func md5(_ text: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 书源规则里的 startBrowser / webviewajax：用原生 HTTP 拉页面并返回正文。
    private func fetchText(url raw: String, headersJSON: String, method: String = "GET", body: String = "") async -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.httpMethod = method
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let data = headersJSON.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (name, value) in dict {
                request.setValue(String(describing: value), forHTTPHeaderField: name)
            }
        }
        if !body.isEmpty {
            request.httpBody = Data(body.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        guard let (data, http) = try? await SourceHTTP.fetch(request, cacheTTL: 0) else { return nil }
        let mime = http.value(forHTTPHeaderField: "Content-Type")
        return SourceHTTP.decode(data, charset: "", contentType: mime) ?? LocalLibrary.decodeText(data)
    }

    private func performHTTP(_ args: [Any]) async -> Any {
        let method = String(describing: args.first ?? "get").uppercased()
        let rawURL = String(describing: args.dropFirst().first ?? "")
        guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ["__error": "无效地址：\(rawURL)"]
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 40
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        if args.count > 3, let rawHeaders = args[3] as? String,
           let data = rawHeaders.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (key, value) in headers {
                request.setValue(String(describing: value), forHTTPHeaderField: key)
            }
        }
        let contentType = args.count > 5 ? String(describing: args[5]) : ""
        if !contentType.isEmpty {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if method != "GET", method != "HEAD", args.count > 2 {
            let body = String(describing: args[2])
            if !body.isEmpty, body != "nil", body != "<null>" {
                request.httpBody = Data(body.utf8)
            }
        }
        request.setValue(source.bookSourceUrl, forHTTPHeaderField: "Referer")
        if let cookie = HTTPCookieStorage.shared.cookies(for: url)?.map({ "\($0.name)=\($0.value)" }).joined(separator: "; "),
           !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            var headers: [String: [String]] = [:]
            http?.allHeaderFields.forEach { key, value in
                headers[String(describing: key)] = [String(describing: value)]
            }
            let text = LocalLibrary.decodeText(data) ?? ""
            return [
                "statusCode": http?.statusCode ?? 0,
                "url": response.url?.absoluteString ?? rawURL,
                "headers": headers,
                "body": data.base64EncodedString(),
                "data": text,
                "statusMessage": "",
            ]
        } catch {
            Diagnostics.shared.record("SOURCE", "HTTP 失败 \(method) \(rawURL)：\(error.localizedDescription)")
            // 源脚本的 http.Get 会把异常吞成 null，再访问 r.data 时报
            // “Cannot read properties of null”。这里重试一次，并返回结构化
            // 响应而不是 reject，让源能给出可读错误，而不是抛 JS TypeError。
            if let (data, response) = try? await URLSession.shared.data(for: request) {
                let http = response as? HTTPURLResponse
                return [
                    "statusCode": http?.statusCode ?? 0,
                    "url": response.url?.absoluteString ?? rawURL,
                    "headers": [String: [String]](),
                    "body": data.base64EncodedString(),
                    "data": LocalLibrary.decodeText(data) ?? "",
                    "statusMessage": "",
                ]
            }
            return [
                "statusCode": 0,
                "url": rawURL,
                "headers": [String: [String]](),
                "body": "",
                "data": "{}",
                "statusMessage": error.localizedDescription,
            ]
        }
    }

    private func cookies(for rawURL: String) -> String {
        guard let url = URL(string: rawURL),
              let cookies = HTTPCookieStorage.shared.cookies(for: url) else { return "" }
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private func setCookie(_ args: [Any]) {
        let rawURL = String(describing: args.first ?? "")
        let nameValue = String(describing: args.dropFirst().first ?? "")
        let parts = nameValue.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2, let url = URL(string: rawURL) else { return }
        let cookie = HTTPCookie(properties: [
            .originURL: url,
            .name: parts[0],
            .value: parts[1],
            .path: "/",
        ])
        if let cookie { HTTPCookieStorage.shared.setCookie(cookie) }
    }

    private func htmlToText(_ html: String) -> String {
        html
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func persistVars() {
        OfflineSourceVars.save(source.bookSourceUrl, vars)
    }

    private func persistCache() {
        UserDefaults.standard.set(cache, forKey: "offline.cache.\(source.bookSourceUrl)")
    }

    // MARK: - JS

    private static let bridgeShim = """
    (function () {
      if (window.__bridgeInstalled) return;
      window.__bridgeInstalled = true;
      window.__bridgeSeq = 0;
      window.__bridgePending = new Map();
      window.__bridgeResolve = function (id, payload) {
        var pending = window.__bridgePending.get(id);
        if (!pending) return;
        window.__bridgePending.delete(id);
        if (payload && payload.__error) pending.reject(new Error(payload.__error));
        else pending.resolve(payload);
      };
      window.flutter_inappwebview = {
        callHandler: function (name) {
          var args = Array.prototype.slice.call(arguments, 1);
          return new Promise(function (resolve, reject) {
            var id = ++window.__bridgeSeq;
            window.__bridgePending.set(id, { resolve: resolve, reject: reject });
            try {
              window.webkit.messageHandlers.sourceBridge.postMessage({ id: id, name: name, args: args });
            } catch (error) {
              window.__bridgePending.delete(id);
              reject(error);
            }
          });
        }
      };
      window.flutterBridge = undefined;
    })();
    """

    private static let exportShim = """
    window.__sourceRuntime = (function () {
      var names = ['search', 'info', 'chapter', 'content', 'getfinds', 'find', 'pay', 'getloginurl', 'login', 'imagedecrypt'];
      var out = {};
      for (var i = 0; i < names.length; i++) {
        var name = names[i];
        try { out[name] = (typeof eval(name) === 'function') ? eval(name) : null; } catch (e) { out[name] = null; }
      }
      return out;
    })();
    """
}
