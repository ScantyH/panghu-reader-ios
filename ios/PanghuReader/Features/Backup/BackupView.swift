import SwiftUI
import UniformTypeIdentifiers

struct BackupView: View {
    @EnvironmentObject private var session: Session
    @AppStorage("webdav.url") private var url = ""
    @AppStorage("webdav.username") private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var message: String?
    @State private var exportFile: URL?
    @State private var confirmingRestore = false
    @State private var importingFile = false
    @State private var pendingImportData: Data?
    @State private var confirmingFileRestore = false

    private var isValid: Bool {
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && URL(string: url) != nil
    }

    var body: some View {
        Form {
            Section("WebDAV") {
                TextField("备份文件完整地址", text: $url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("用户名（可空）", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码（可空）", text: $password)
            }

            Section {
                Button {
                    Task { await backup() }
                } label: {
                    Label("备份到 WebDAV", systemImage: "arrow.up.doc")
                }
                .disabled(!isValid || busy)

                Button {
                    confirmingRestore = true
                } label: {
                    Label("从 WebDAV 恢复", systemImage: "arrow.down.doc")
                }
                .disabled(!isValid || busy)
            } footer: {
                Text("恢复会写入备份里的书籍、分组、书源与阅读设置（书源是否恢复取决于当前账号权限），请确认地址指向 reader-panghu 生成的备份 JSON。")
            }

            if busy {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("处理中…").foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Button {
                    Task { await exportFileToShare() }
                } label: {
                    Label("导出备份文件", systemImage: "doc.badge.arrow.up")
                }
                .disabled(busy)

                Button {
                    importingFile = true
                } label: {
                    Label("从备份文件恢复", systemImage: "doc.badge.arrow.down")
                }
                .disabled(busy)
            } header: {
                Text("本地导出")
            } footer: {
                Text("不经过 WebDAV，直接生成一份 reader-panghu 备份 JSON，可保存到「文件」；恢复时选回这份文件即可写回书籍、分组、书源与阅读设置。")
            }

            Section("地址示例") {
                Text("WebDAV 文件地址")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .confirmationDialog("从 WebDAV 恢复？", isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("恢复并覆盖", role: .destructive) { Task { await restore() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("备份里的书籍、分组、书源与阅读设置会写回当前账号。")
        }
        .confirmationDialog("从备份文件恢复？", isPresented: $confirmingFileRestore, titleVisibility: .visible) {
            Button("恢复并覆盖", role: .destructive) {
                if let data = pendingImportData {
                    pendingImportData = nil
                    Task { await restoreFromFile(data) }
                }
            }
            Button("取消", role: .cancel) { pendingImportData = nil }
        } message: {
            Text("备份里的书籍、分组、书源与阅读设置会写回当前账号。")
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let fileURL):
                let scoped = fileURL.startAccessingSecurityScopedResource()
                defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
                do {
                    pendingImportData = try Data(contentsOf: fileURL)
                    confirmingFileRestore = true
                } catch {
                    message = "读取备份文件失败：\(error.localizedDescription)"
                }
            case .failure(let error):
                message = "选择备份文件失败：\(error.localizedDescription)"
            }
        }
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .sheet(isPresented: Binding(
            get: { exportFile != nil },
            set: { if !$0 { exportFile = nil } }
        )) {
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.secondary)
                Text("备份文件已生成").font(.headline)
                if let exportFile {
                    Text(exportFile.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ShareLink(item: exportFile) {
                        Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.primary)
                }
            }
            .padding(28)
            .presentationDetents([.medium])
        }
    }

    private func exportFileToShare() async {
        guard let client = session.client else { return }
        busy = true
        do {
            let data = try await client.exportBackupData()
            let name = "胖虎阅读备份-\(SharedDateFormatters.exportTimestamp()).json"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            exportFile = url
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func backup() async {
        guard let client = session.client else { return }
        busy = true
        do {
            let result = try await client.webdavBackup(url: url, username: username, password: password)
            message = "备份完成，共上传 \(ByteCountFormatter.string(fromByteCount: Int64(result.bytes), countStyle: .file))"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func restore() async {
        guard let client = session.client else { return }
        busy = true
        do {
            let result = try await client.webdavRestore(url: url, username: username, password: password)
            message = "恢复完成：书籍 \(result.books) 本、书源 \(result.sources) 个、分组 \(result.groups) 个"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }

    private func restoreFromFile(_ data: Data) async {
        guard let client = session.client else { return }
        busy = true
        do {
            let result = try await client.restoreBackupFile(data: data)
            message = "恢复完成：书籍 \(result.books) 本、书源 \(result.sources) 个、分组 \(result.groups) 个"
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }
}
