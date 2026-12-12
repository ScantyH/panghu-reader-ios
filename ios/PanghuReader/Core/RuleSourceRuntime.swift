import Foundation
import WebKit
import UIKit

/// 纯规则书源运行时：在离屏 WKWebView 里加载 rules-engine.js（由后端规则引擎移植），
/// 页面里的 DOM 由 DOMParser 构造，网络请求通过原生桥接完成，绕过 CORS。
@MainActor
final class RuleSourceRuntime: NSObject, WKScriptMessageHandler, WKNavigationDelegate, OfflineBookRuntime {
    let source: OfflineSource
    private(set) var isReady = false

    private var webView: WKWebView?
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var navigationFinished = false

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    init(source: OfflineSource) throws {
        self.source = source
        super.init()
        try setup()
    }

    private func setup() throws {
        guard let engine = Self.loadEngine(), !engine.isEmpty else {
            throw LocalLibraryError.message("缺少 rules-engine 资源")
        }
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.userContentController.add(self, name: "ruleBridge")
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.bridgeShim + "\n" + engine,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        let webView = WKWebView(frame: CGRect(x: -4, y: -4, width: 2, height: 2), configuration: configuration)
        webView.navigationDelegate = self
        webView.customUserAgent = Self.userAgent
        webView.alpha = 0.01
        self.webView = webView
        CookieSync.seed(into: webView)
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            window.addSubview(webView)
        }
    }

    private static func loadEngine() -> String? {
        guard let url = Bundle.main.url(forResource: "rules-engine", withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func prepare() async throws {
        guard !isReady, let webView else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navigationContinuation = continuation
            navigationFinished = false
            let base = URL(string: source.bookSourceUrl)
            webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: base)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if !self.navigationFinished {
                    self.finishNavigation(error: LocalLibraryError.message("规则引擎页面加载超时"))
                }
            }
        }
        var json = source.rawJSON.isEmpty ? "{}" : source.rawJSON
        for pair in source.rewrites {
            let parts = pair.components(separatedBy: "=>")
            if parts.count == 2, !parts[0].isEmpty {
                json = json.replacingOccurrences(of: parts[0], with: parts[1])
            }
        }
        let vars = OfflineSourceVars.load(source.bookSourceUrl)
        let varsJSON = (try? JSONSerialization.data(withJSONObject: vars))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        _ = try? await webView.evaluateJavaScript("""
        window.__ruleRuntime = new window.__ruleEngine.RuleSourceRuntime(\(json));
        window.__ruleRuntime.vars = \(varsJSON);
        window.__ruleRuntimeReady = true;
        """)
        let ready = try? await webView.evaluateJavaScript("!!window.__ruleRuntime")
        let ok = (ready as? Bool) ?? false
        guard ok else {
            throw LocalLibraryError.message("规则书源初始化失败（规则引擎没有就绪）")
        }
        isReady = true
        Diagnostics.shared.record("SOURCE", "规则书源就绪：\(source.name)")
    }

    func search(_ keyword: String, page: Int) async throws -> [Any] {
        let value = try await call("return await window.__ruleRuntime.search(keyword, page)", arguments: [
            "keyword": keyword,
            "page": page,
        ])
        return OfflineSourceStore.mapResults(value)
    }

    func info(_ bookUrl: String) async throws -> Any? {
        try await call("return await window.__ruleRuntime.info(url)", arguments: ["url": bookUrl])
    }

    func chapters(tocUrl: String) async throws -> [OfflineChapter] {
        let value = try await call("return await window.__ruleRuntime.chapter(url)", arguments: ["url": tocUrl])
        return OfflineSourceStore.mapChapters(value, base: source.bookSourceUrl)
    }

    func content(chapterUrl: String) async throws -> String {
        let value = try await call("return await window.__ruleRuntime.content(url)", arguments: ["url": chapterUrl])
        return (value as? String) ?? ""
    }

    private func call(_ body: String, arguments: [String: Any]) async throws -> Any? {
        guard isReady, let webView else {
            throw LocalLibraryError.message("规则书源还没有准备好")
        }
        return try await webView.callAsyncJavaScript(
            body,
            arguments: arguments,
            in: nil,
            contentWorld: .page
        )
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
        if (!fn && window.__ruleRuntime && typeof window.__ruleRuntime.qget === 'function') fn = window.__ruleRuntime.qget;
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
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "ruleBridge")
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

    // MARK: - 原生 HTTP 桥

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "ruleBridge",
              let body = message.body as? [String: Any],
              let callID = body["id"] as? Int,
              let name = body["name"] as? String else { return }
        let args = body["args"] as? [Any] ?? []
        Task { @MainActor in
            let payload: Any
            if name == "http" {
                payload = await performHTTP(args)
            } else {
                payload = ""
            }
            self.resolve(callID: callID, payload: payload)
        }
    }

    private func resolve(callID: Int, payload: Any) {
        guard let webView else { return }
        let json: String
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            json = text
        } else if let text = payload as? String,
                  let data = try? JSONSerialization.data(withJSONObject: [text]),
                  let wrapped = String(data: data, encoding: .utf8) {
            json = String(wrapped.dropFirst().dropLast())
        } else {
            json = "null"
        }
        webView.evaluateJavaScript("window.__bridgeResolve(\(callID), \(json));")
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
        let charset = args.count > 6 ? String(describing: args[6]) : ""
        if !contentType.isEmpty {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if method != "GET", method != "HEAD", args.count > 2 {
            let body = String(describing: args[2])
            if !body.isEmpty, body != "nil", body != "<null>" {
                request.httpBody = SourceHTTP.encodeBody(body, charset: charset)
            }
        }
        if let cookie = HTTPCookieStorage.shared.cookies(for: url)?
            .map({ "\($0.name)=\($0.value)" })
            .joined(separator: "; "), !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            var headers: [String: [String]] = [:]
            http?.allHeaderFields.forEach { key, value in
                headers[String(describing: key)] = [String(describing: value)]
            }
            return [
                "statusCode": http?.statusCode ?? 0,
                "url": response.url?.absoluteString ?? rawURL,
                "headers": headers,
                "body": data.base64EncodedString(),
                "data": SourceHTTP.decode(data, charset: charset, contentType: http?.value(forHTTPHeaderField: "Content-Type")) ?? "",
                "statusMessage": "",
            ]
        } catch {
            return ["__error": error.localizedDescription]
        }
    }

    // MARK: - JS shim

    private static let bridgeShim = """
    (function () {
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
              window.webkit.messageHandlers.ruleBridge.postMessage({ id: id, name: name, args: args });
            } catch (error) {
              window.__bridgePending.delete(id);
              reject(error);
            }
          });
        }
      };
      function base64Bytes(text) {
        var binary = atob(String(text || ''));
        var bytes = new Uint8Array(binary.length);
        for (var i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
        return bytes;
      }
      window.__engineFetch = function (url, init) {
        init = init || {};
        var headers = init.headers || {};
        var contentType = '';
        try { contentType = headers['content-type'] || headers['Content-Type'] || ''; } catch (e) {}
        var args = [init.method || 'GET', String(url), init.body == null ? '' : String(init.body), JSON.stringify(headers), true, contentType, init.charset || ''];
        return window.flutter_inappwebview.callHandler('http', ...args).then(function (res) {
          if (!res || res.__error) throw new Error((res && res.__error) || 'http failed');
          var bytes = base64Bytes(res.body);
          return {
            ok: res.statusCode >= 200 && res.statusCode < 300,
            status: res.statusCode,
            url: res.url,
            headers: {
              get: function (name) {
                var map = res.headers || {};
                var value = map[name] || map[String(name).toLowerCase()];
                return Array.isArray(value) ? value[0] : value;
              }
            },
            text: function () { return Promise.resolve(res.data || ''); },
            arrayBuffer: function () { return Promise.resolve(bytes.buffer); }
          };
        });
      };
    })();
    """
}
