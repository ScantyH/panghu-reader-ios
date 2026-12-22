import SwiftUI

/// 兼容旧导航名：搜索已统一为 APP 本地三格式书源能力。
/// 两种阅读模式使用同一个 OfflineSearchView，不从后端取书源、
/// 不调用后端搜索，也不把本地命中伪装成后端搜索结果。
struct SearchView: View {
    var body: some View {
        OfflineSearchView()
    }
}
