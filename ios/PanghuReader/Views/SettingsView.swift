import SwiftUI
import WebKit
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var clearing = false

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationView {
            Form {
                Section("连接") {
                    LabeledContent("实例", value: state.instanceURL)
                    LabeledContent("账号", value: state.username.isEmpty ? "未登录" : state.username)
                    Button("打开网页版") {
                        if let url = state.baseURL {
                            UIApplication.shared.open(url, options: [:], completionHandler: nil)
                        }
                    }
                }

                Section("页面") {
                    Button("刷新页面") {
                        state.reload()
                        dismiss()
                    }
                    Button(clearing ? "正在清除…" : "清除网页缓存") {
                        clearWebData()
                    }
                    .disabled(clearing)
                }

                Section("关于") {
                    LabeledContent("版本", value: version)
                    Text("胖虎阅读 iOS 客户端：原生外壳 + 服务端下发的手机版网页。阅读进度由后端统一裁决，与电脑网页双向同步。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section {
                    Button("退出登录", role: .destructive) {
                        state.logout()
                        dismiss()
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func clearWebData() {
        clearing = true
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async {
                clearing = false
                state.reload()
                dismiss()
            }
        }
    }
}
