import SwiftUI

/// 兼容旧导航名：书源管理已统一为 APP 本地三格式书源。
/// 规则源、WebView 源和 Cay 源都在同一入口管理；两种阅读模式相同，
/// 不再调用后端书源 CRUD、启用、密钥或替换规则接口。
struct SourcesView: View {
    var body: some View {
        LocalSourceManagerView()
    }
}
