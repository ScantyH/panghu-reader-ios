import Foundation
import SwiftUI

/// 处理“用其他应用打开 JSON → 胖虎阅读”的导入，并去重 AppDelegate/onOpenURL 的重复回调。
@MainActor
final class DocumentImportCenter: ObservableObject {
    static let shared = DocumentImportCenter()

    @Published var message: String?

    private var lastURL: URL?
    private var lastAt = Date.distantPast

    private init() {}

    func handle(_ url: URL) {
        guard url.isFileURL else { return }
        let now = Date()
        if lastURL == url, now.timeIntervalSince(lastAt) < 2 {
            return
        }
        lastURL = url
        lastAt = now

        Task {
            do {
                let item = try LocalSourcesStore.shared.importFile(url: url)
                OfflineSourceStore.shared.reload()
                if OfflineSourceStore.shared.sources.contains(where: {
                    $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
                }) {
                    message = "已导入《\(item.name)》，\(item.count) 条；该源需要密钥，请到「本地书源与订阅」填写"
                } else {
                    message = "已导入《\(item.name)》，\(item.count) 条"
                }
            } catch {
                message = "导入失败：\(error.localizedDescription)"
            }
        }
    }
}
