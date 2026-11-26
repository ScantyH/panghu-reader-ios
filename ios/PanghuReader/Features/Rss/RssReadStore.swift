import Foundation

/// RSS 已读记录：只保存文章链接，按账号无关的本地记录处理。
@MainActor
final class RssReadStore: ObservableObject {
    static let shared = RssReadStore()
    @Published private(set) var readLinks: Set<String> = []
    private let key = "rss.readLinks"

    private init() {
        readLinks = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    func isRead(_ link: String) -> Bool {
        readLinks.contains(link)
    }

    func markRead(_ link: String) {
        guard !link.isEmpty, !readLinks.contains(link) else { return }
        readLinks.insert(link)
        persist()
    }

    func markAll(_ links: [String]) {
        let before = readLinks.count
        readLinks.formUnion(links.filter { !$0.isEmpty })
        if readLinks.count != before { persist() }
    }

    private func persist() {
        UserDefaults.standard.set(Array(readLinks), forKey: key)
    }
}
