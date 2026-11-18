import SwiftUI
import UIKit
import WebKit

/// WKWebView 容器：加载实例上的手机版网页，并把网页里的动作转成原生行为。
struct WebAppView: UIViewRepresentable {
    let base: URL
    let token: String
    let reloadID: UUID
    let onReady: () -> Void
    let onFail: (String) -> Void
    let onAction: ([String: Any]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        let bootstrap = """
        window.__PANGHU_APP__ = true;
        window.__panghuNative = {
          post: function (action, payload) {
            try {
              var body = { action: action };
              if (payload) { for (var k in payload) { if (Object.prototype.hasOwnProperty.call(payload, k)) body[k] = payload[k]; } }
              window.webkit.messageHandlers.panghu.postMessage(body);
            } catch (e) {}
          }
        };
        """
        controller.addUserScript(WKUserScript(source: bootstrap, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(context.coordinator, name: "panghu")

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.userContentController = controller
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.applicationNameForUserAgent = "PanghuReader/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")"

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.keyboardDismissMode = .onDrag
        webView.isOpaque = false
        webView.backgroundColor = .clear

        context.coordinator.attach(webView)
        context.coordinator.loadIfNeeded()
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.loadIfNeeded()
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "panghu")
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        coordinator.detach()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var parent: WebAppView
        private weak var webView: WKWebView?
        private var loadedKey = ""
        private var observer: NSObjectProtocol?

        init(_ parent: WebAppView) {
            self.parent = parent
        }

        func attach(_ webView: WKWebView) {
            self.webView = webView
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                // 网页被系统挂起前先让它把进度写一次，避免丢最后一段阅读位置。
                self?.webView?.evaluateJavaScript("window.__panghuFlushProgress && window.__panghuFlushProgress()", completionHandler: nil)
            }
        }

        func detach() {
            if let observer = observer {
                NotificationCenter.default.removeObserver(observer)
            }
            observer = nil
        }

        func loadIfNeeded() {
            guard let webView = webView else { return }
            let key = "\(parent.base.absoluteString)|\(parent.token)|\(parent.reloadID.uuidString)"
            guard key != loadedKey else { return }
            loadedKey = key

            var components = URLComponents(url: parent.base.appendingPathComponent("bookshelf"), resolvingAgainstBaseURL: false)
            components?.queryItems = [
                URLQueryItem(name: "token", value: parent.token),
                URLQueryItem(name: "app", value: "1"),
            ]
            guard let url = components?.url else {
                parent.onFail("实例地址不合法")
                return
            }
            webView.load(URLRequest(url: url, timeoutInterval: 30))
        }

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.onReady()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.onFail(error.localizedDescription)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.onFail(error.localizedDescription)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            if url.scheme == "panghu" {
                handle(actionURL: url)
                decisionHandler(.cancel)
                return
            }

            let scheme = url.scheme?.lowercased() ?? ""
            if scheme != "http" && scheme != "https" {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                decisionHandler(.cancel)
                return
            }

            if let host = url.host, let baseHost = parent.base.host, host != baseHost {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }

        // MARK: - WKUIDelegate

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        // MARK: - WKScriptMessageHandler

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "panghu", let body = message.body as? [String: Any] else { return }
            parent.onAction(body)
        }

        private func handle(actionURL url: URL) {
            var payload: [String: Any] = ["action": url.host ?? ""]
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                for item in components.queryItems ?? [] {
                    if let value = item.value {
                        payload[item.name] = value
                    }
                }
            }
            parent.onAction(payload)
        }
    }
}
