import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @ObservedObject private var diagnostics = Diagnostics.shared
    @EnvironmentObject private var session: Session
    @State private var copied = false
    @State private var copiedFileLog = false
    @State private var exportingFileLog = false
    @State private var shareFileURL: URL?
    @State private var showShareSheet = false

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
                LabeledContent("最低系统", value: "iOS 18.0")
                LabeledContent("实例", value: session.instance)
                LabeledContent("账号", value: session.username)
            }

            Section("落盘日志（重启不清，保留 7 天）") {
                Button {
                    // exportText 同步等落盘+读文件，后台调用
                    // 防主线程阻塞；拿到文本再回主线程写剪贴板。
                    exportingFileLog = true
                    Task.detached(priority: .utility) {
                        let text = DiagnosticsLog.shared.exportText()
                        await MainActor.run {
                            UIPasteboard.general.string = text
                            copiedFileLog = true
                            exportingFileLog = false
                        }
                    }
                } label: {
                    Label(copiedFileLog ? "已复制落盘日志" : "复制落盘日志",
                          systemImage: "doc.on.doc")
                }
                .disabled(exportingFileLog)
                Button {
                    exportingFileLog = true
                    Task.detached(priority: .utility) {
                        let url = DiagnosticsLog.shared.exportFileURL()
                        await MainActor.run {
                            shareFileURL = url
                            exportingFileLog = false
                            showShareSheet = true
                        }
                    }
                } label: {
                    Label("分享落盘日志文件", systemImage: "square.and.arrow.up")
                }
                .disabled(exportingFileLog)
                if exportingFileLog {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在导出…").foregroundStyle(.secondary)
                    }
                }
            }

            Section("内存日志（最近 300 条，重启后清空）") {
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
        .sheet(isPresented: $showShareSheet) {
            if let shareFileURL {
                NavigationStack {
                    VStack(spacing: 16) {
                        Text(shareFileURL.lastPathComponent)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ShareLink(item: shareFileURL) {
                            Label("分享 diagnostics.log",
                                  systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .navigationTitle("分享落盘日志")
                    .navigationBarTitleDisplayMode(.inline)
                }
                .presentationDetents([.medium])
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        UIPasteboard.general.string = diagnostics.exportText
                        copied = true
                    } label: {
                        Label(copied ? "已复制" : "复制全部内存日志", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        diagnostics.clear()
                    } label: {
                        Label("清空内存日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }
}
