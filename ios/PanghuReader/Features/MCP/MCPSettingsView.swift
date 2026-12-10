import SwiftUI
import UIKit

/// AI 在线调试（MCP）设置页（1.9.105，第 21 条）。
/// 入口：我的 → 服务器 → AI 在线调试；模板同款位置（设置 → 诊断与调试）。
/// 令牌不在页面上明文显示，只提供复制；每次开启重新生成，关闭即失效。
struct MCPSettingsView: View {
    @ObservedObject private var server = MCPServer.shared
    @EnvironmentObject private var session: Session
    @State private var showResetConfirm = false
    @State private var copiedHint: String?

    var body: some View {
        List {
            Section {
                Toggle("允许 AI 连接", isOn: Binding(
                    get: { server.isOn },
                    set: { on in
                        if on { server.start(session: session) } else { server.stop() }
                    }
                ))
                if server.isOn {
                    LabeledContent("状态", value: server.listening ? server.status.text : "已暂停（回到前台恢复）")
                    if let lastCall = server.lastCall {
                        LabeledContent("最近调用", value: lastCall)
                    }
                    if let lastCallAt = server.lastCallAt {
                        LabeledContent("最近调用时间", value: lastCallAt.formatted(date: .omitted, time: .shortened))
                    }
                }
            } header: {
                Text("AI 在线调试（MCP）")
            } footer: {
                Text("局域网 HTTP 服务，只在同一 Wi-Fi 内可连，不上公网。调试期间保持 App 在前台；进后台会暂停监听，回到前台恢复。")
            }

            if server.isOn, server.listening {
                Section("连接地址") {
                    if server.addresses.isEmpty {
                        Text("正在获取本机地址…").foregroundStyle(.secondary)
                    } else {
                        ForEach(server.addresses, id: \.address) { item in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("http://\(item.address):\(MCPServer.port)/mcp")
                                        .font(.system(.body, design: .monospaced))
                                        .textSelection(.enabled)
                                    Text(item.interface == "en0" ? "Wi-Fi" : "接口 \(item.interface)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    UIPasteboard.general.string = "http://\(item.address):\(MCPServer.port)/mcp"
                                    copiedHint = "已复制地址"
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Section {
                    HStack {
                        Text("••••••••••••••••")
                            .font(.system(.body, design: .monospaced))
                        Spacer()
                        Button("复制令牌") {
                            if let token = server.token {
                                UIPasteboard.general.string = token
                                copiedHint = "已复制令牌"
                            }
                        }
                    }
                    Button("复制 MCP 配置") {
                        if let config = server.mcpConfigJSON {
                            UIPasteboard.general.string = config
                            copiedHint = "已复制 MCP 配置"
                        }
                    }
                    ShareLink(item: MCPTools.guideText) {
                        Label("导出连接指南", systemImage: "square.and.arrow.up")
                    }
                    Button("重置令牌", role: .destructive) {
                        showResetConfirm = true
                    }
                } header: {
                    Text("访问令牌")
                } footer: {
                    Text("令牌只交给信任的 AI 客户端：拿到令牌就能改主题、改书源、上传素材、打开页面并截图。重置后旧配置立即失效。")
                }

                if let copiedHint {
                    Section {
                        Text(copiedHint).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("AI 在线调试")
        .navigationBarTitleDisplayMode(.inline)
        .alert("重置令牌", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) { server.resetToken() }
        } message: {
            Text("旧配置立即失效，客户端要重新复制配置才能连上。")
        }
    }
}
