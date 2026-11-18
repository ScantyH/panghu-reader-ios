import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @ObservedObject private var diagnostics = Diagnostics.shared
    @EnvironmentObject private var session: Session
    @State private var copied = false

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        List {
            Section("环境") {
                LabeledContent("应用", value: "胖虎阅读")
                LabeledContent("版本", value: version)
                LabeledContent("最低系统", value: "iOS 26.0")
                LabeledContent("实例", value: session.instance)
                LabeledContent("账号", value: session.username)
            }

            Section("日志（最近 300 条，重启后清空）") {
                if diagnostics.entries.isEmpty {
                    Text("暂时没有日志").foregroundStyle(.secondary)
                } else {
                    ForEach(diagnostics.entries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(diagnostics.timeText(entry.time))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text(entry.category)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                                Spacer()
                            }
                            Text(entry.message)
                                .font(.system(size: 12))
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        UIPasteboard.general.string = diagnostics.exportText
                        copied = true
                    } label: {
                        Label(copied ? "已复制" : "复制全部日志", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        diagnostics.clear()
                    } label: {
                        Label("清空日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }
}
