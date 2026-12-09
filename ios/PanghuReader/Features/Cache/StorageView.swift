import SwiftUI

/// 存储统一入口（1.9.115，第 12 条借鉴：一个存储入口管全部缓存）。
/// 我的页原来三个入口（章节缓存 / 存储用量 / 服务端缓存）收敛到这里；
/// 各页本身不动，只是入口合并，不删功能。
struct StorageView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.appPalette) private var palette

    var body: some View {
        List {
            Section {
                NavigationLink {
                    StorageUsageView()
                } label: {
                    Label("存储用量", systemImage: "chart.pie")
                }
            } header: {
                Text("用量")
            } footer: {
                Text("本机缓存各分类占用、上限与清除缓存都在里面。")
            }
            .listRowBackground(palette.cardFill)

            Section {
                NavigationLink {
                    CacheView()
                } label: {
                    Label("章节缓存", systemImage: "internaldrive")
                }
                if !session.localMode {
                    NavigationLink {
                        ServerCacheView()
                    } label: {
                        Label("服务端缓存", systemImage: "externaldrive.badge.icloud")
                    }
                }
            } header: {
                Text("缓存")
            } footer: {
                Text("章节缓存是本机缓存；服务端缓存是后端保存的正文缓存，两边分开管理。")
            }
            .listRowBackground(palette.cardFill)
        }
        .appThemedList(palette: palette)
        .navigationTitle("存储")
        .navigationBarTitleDisplayMode(.inline)
    }
}
