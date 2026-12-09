import Foundation
import SwiftUI

/// 处理“用其他应用打开文件 → 胖虎阅读”：JSON 导入书源，TXT/EPUB/PDF 等导入本地书。
/// 同时去重 AppDelegate/onOpenURL 的重复回调。
@MainActor
final class DocumentImportCenter: ObservableObject {
    static let shared = DocumentImportCenter()

    @Published var message: String?

    private var lastURL: URL?
    private var lastAt = Date.distantPast

    private let bookExtensions: Set<String> = ["txt", "epub", "pdf", "docx", "mobi", "azw3", "azw"]

    private init() {}

    func handle(_ url: URL) {
        guard url.isFileURL else { return }
        let now = Date()
        if lastURL == url, now.timeIntervalSince(lastAt) < 2 {
            return
        }
        lastURL = url
        lastAt = now

        let ext = url.pathExtension.lowercased()
        // 视频文件 → 导入视频。
        if VideoStore.videoExtensions.contains(ext) {
            Task {
                if let item = await VideoStore.shared.importVideoFiles([url]) {
                    message = "已导入视频《\(item.title)》，共 \(item.episodes.count) 集"
                } else {
                    message = "导入视频失败"
                }
            }
            return
        }
        // 音频文件 → 导入有声书。
        if AudiobookStore.audioExtensions.contains(ext) {
            Task {
                if let book = await AudiobookStore.shared.importAudioFiles([url]) {
                    message = "已导入有声书《\(book.title)》，共 \(book.episodes.count) 集"
                } else {
                    message = "导入音频失败"
                }
            }
            return
        }
        if bookExtensions.contains(ext), ext != "txt" {
            importBook(url)
            return
        }
        // .txt 既可能是书，也可能是保存成 txt 的书源 JSON；看内容再决定。
        if ext == "txt", !looksLikeSourceJSON(url) {
            importBook(url)
            return
        }

        Task {
            do {
                let item = try LocalSourcesStore.shared.importFile(url: url)
                OfflineSourceStore.shared.reload()
                if OfflineSourceStore.shared.sources.contains(where: {
                    $0.requiresKey && OfflineSourceVars.key(for: $0.bookSourceUrl).isEmpty
                }) {
                    message = "已导入《\(item.name)》，\(item.count) 条；该源需要密钥，请到「本地书源与订阅」填写"
                } else {
                    message = "已导入《\(item.name)》，\(item.count) 条"
                }
            } catch {
                if bookExtensions.contains(ext) {
                    importBook(url)
                } else {
                    message = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func looksLikeSourceJSON(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 4096)) ?? Data()
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
            || text.contains("bookSourceUrl") || text.contains("\"sources\"")
    }

    private func importBook(_ url: URL) {
        guard UserDefaults.standard.bool(forKey: "localMode") else {
            message = "这是书籍文件。后端模式请到「书架 → 本地书」上传，或切换到本地模式后直接打开。"
            return
        }
        // 解析在后台线程做（importFile 是 async），这里起 Task 等结果。
        Task {
            do {
                let book = try await LocalLibrary.shared.importFile(url: url)
                message = "已导入本地书《\(book.title)》，共 \(book.chapters.count) 章"
            } catch {
                message = "导入书籍失败：\(error.localizedDescription)"
            }
        }
    }
}
