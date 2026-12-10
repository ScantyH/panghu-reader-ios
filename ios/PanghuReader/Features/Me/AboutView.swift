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
                        .foregroundStyle(.primary)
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
                if let url = session.client?.webURL(path: "bookshelf") {
                    Link(destination: url) {
                        Label("在浏览器打开网页版", systemImage: "safari")
                    }
                }
            }

            Section("使用声明") {
                Text("本项目仅限本人使用。其他人使用、分发、修改或据此产生的任何后果，本人不承担任何责任。")
                    .font(.footnote)
                Text("请勿将本项目用于商业用途、传播违法内容或侵犯他人权益；书源及正文内容的版权归原作者或合法权利人所有。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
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
