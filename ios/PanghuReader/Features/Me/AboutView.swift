import SwiftUI

struct AboutView: View {
    @EnvironmentObject private var session: Session

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(.blue)
                    Text("胖虎阅读").font(.title3.bold())
                    Text("版本 \(version)").font(.caption).foregroundStyle(.secondary)
                    Text(session.localMode ? "本地模式" : "后端模式")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }

            Section("说明") {
                Text("兼容阅读书源，支持多源搜索、书架、本地阅读、段评与本章说。")
                    .font(.footnote)
                Text("书源由用户自行导入；正文、封面等版权归原作者或合法权利人所有。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("更多") {
                ShareLink(item: "胖虎阅读 iOS \(version)，兼容阅读书源的多源阅读器。") {
                    Label("分享应用信息", systemImage: "square.and.arrow.up")
                }
                if let url = URL(string: "https://github.com/Aminark/legado-ios") {
                    Link(destination: url) {
                        Label("Legado iOS（交互参考）", systemImage: "link")
                    }
                }
            }

            Section("隐私") {
                Text("书架、阅读进度、书源和书签默认只保存在本机；使用 WebDAV 备份时才会按你填写的地址上传备份文件。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("关于与版本信息")
        .navigationBarTitleDisplayMode(.inline)
    }
}
