import SwiftUI
import UIKit
import ObjectiveC

/// 阅读界面可选的屏幕方向。
enum ReaderOrientation: String, CaseIterable, Identifiable {
    case system
    case portrait
    case landscape

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .portrait: return "竖屏"
        case .landscape: return "横屏"
        }
    }

    var mask: UIInterfaceOrientationMask {
        switch self {
        case .portrait: return .portrait
        case .landscape: return .landscape
        default: return .allButUpsideDown
        }
    }
}

/// 阅读界面的屏幕控制：方向、Home 小横条、自动锁屏由这里统一下发。
/// 退出阅读器时全部复原，避免影响书架/设置等其它页面。
final class ReaderScreenController {
    static let shared = ReaderScreenController()

    private(set) var mask: UIInterfaceOrientationMask = .portrait
    /// 进入阅读器前 App 的方向掩码（TH-L16）：退出时恢复它，而不是强制回竖屏。
    /// 只在进入时记一次（entryMask 为空时），面板内改方向不覆盖。
    private(set) var entryMask: UIInterfaceOrientationMask?
    private(set) var homeIndicatorHidden = false
    static var homeIndicatorSwizzled = false

    private init() {}

    /// 进入阅读器时调用：在 applyOrientation 覆盖 mask 之前记下进入前的掩码。
    func recordEntryMask() {
        if entryMask == nil { entryMask = mask }
    }

    func applyOrientation(_ raw: String) {
        mask = (ReaderOrientation(rawValue: raw) ?? .system).mask
        applyGeometry()
    }

    func restoreOrientation() {
        mask = entryMask ?? .portrait
        entryMask = nil
        applyGeometry()
    }

    private func applyGeometry() {
        guard let scene = activeScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    func setHomeIndicator(hidden: Bool) {
        homeIndicatorHidden = hidden
        activeScene?.windows.first?.rootViewController?.setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    private var activeScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}

final class PanghuAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        ReaderScreenController.shared.mask
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        UIViewController.panghuInstallHomeIndicatorSwizzle()
        return true
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.isFileURL else { return false }
        Task { @MainActor in
            DocumentImportCenter.shared.handle(url)
        }
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        // 1.9.111：后台下载会话完成时系统唤醒 App，把收尾回调交给下载引擎；
        // 引擎重建会话后系统派发挂起的下载事件，全部处理完才调 completionHandler。
        MediaBackgroundDownloader.shared.setBackgroundCompletionHandler(completionHandler, for: identifier)
    }
}

extension UIViewController {
    /// SwiftUI 没有隐藏 Home 小横条的公开接口，这里换掉 prefersHomeIndicatorAutoHidden 的 getter，
    /// 由 ReaderScreenController 决定返回值。
    static func panghuInstallHomeIndicatorSwizzle() {
        guard !ReaderScreenController.homeIndicatorSwizzled else { return }
        ReaderScreenController.homeIndicatorSwizzled = true
        let original = #selector(getter: UIViewController.prefersHomeIndicatorAutoHidden)
        let replacement = #selector(getter: UIViewController.panghuPrefersHomeIndicatorAutoHidden)
        guard let a = class_getInstanceMethod(UIViewController.self, original),
              let b = class_getInstanceMethod(UIViewController.self, replacement) else { return }
        method_exchangeImplementations(a, b)
    }

    @objc fileprivate var panghuPrefersHomeIndicatorAutoHidden: Bool {
        ReaderScreenController.shared.homeIndicatorHidden
    }
}
