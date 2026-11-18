import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject private var state: AppState
    @State private var loading = false

    var body: some View {
        ZStack {
            if state.isLoggedIn, let base = state.baseURL {
                WebAppView(
                    base: base,
                    token: state.token,
                    reloadID: state.reloadID,
                    onReady: { loading = false },
                    onFail: { message in
                        loading = false
                        state.webError = message
                    },
                    onAction: handleAction
                )
                .id(state.reloadID)
                .ignoresSafeArea(edges: .bottom)

                if loading {
                    SplashView()
                        .transition(.opacity)
                }

                if let message = state.webError {
                    ErrorView(
                        message: message,
                        onRetry: {
                            loading = true
                            state.reload()
                        },
                        onSettings: { state.settingsPresented = true }
                    )
                }
            } else {
                ConnectView()
            }
        }
        .sheet(isPresented: $state.settingsPresented) {
            SettingsView()
                .environmentObject(state)
        }
        .onAppear { loading = state.isLoggedIn && state.webError == nil }
        .onChange(of: state.reloadID) { _ in
            loading = state.isLoggedIn
        }
    }

    /// 网页通过 panghu:// 或 window.__panghuNative 发来的动作。
    private func handleAction(_ body: [String: Any]) {
        let action = body["action"] as? String ?? ""
        switch action {
        case "settings":
            state.settingsPresented = true
        case "logout":
            state.logout()
        case "reload":
            loading = true
            state.reload()
        case "share":
            var items: [Any] = []
            if let title = body["title"] as? String, !title.isEmpty { items.append(title) }
            if let text = body["url"] as? String, let url = URL(string: text) { items.append(url) }
            SharePresenter.present(items)
        case "open":
            if let text = body["url"] as? String, let url = URL(string: text) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        case "token":
            if let token = body["token"] as? String, !token.isEmpty {
                let name = body["username"] as? String ?? state.username
                state.signIn(instance: state.instanceURL, username: name, token: token)
            }
        default:
            break
        }
    }
}

private enum SharePresenter {
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }

    static func present(_ items: [Any]) {
        guard !items.isEmpty, let root = topViewController() else { return }
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = root.view
            popover.sourceRect = CGRect(x: root.view.bounds.midX, y: root.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        root.present(activity, animated: true)
    }
}
