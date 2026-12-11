import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - 本地书详情

struct LocalBookDetailView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @State private var book: LocalBook
    @State private var showEdit = false
    @State private var showReader = false
    @State private var showReparseConfirm = false
    @State private var infoMessage: String?
    @State private var exportFile: LocalExportFile?
    /// 1.9.92：封面放大从点按的封面起跳——封面屏幕坐标 + 内存缓存封面图，
    /// 与书架/详情页同一套（见 BookOpeningView）。
    @State private var coverFrame: CGRect?
    @State private var zoomImage: UIImage?

    init(book: LocalBook) {
        _book = State(initialValue: book)
    }

    private var coverURL: URL? { library.coverURL(for: book) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                actions
                if !book.intro.isEmpty { introCard }
                infoCard
            }
            .padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(book.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button("编辑信息") { showEdit = true }
                    Button("重新识别目录") { showReparseConfirm = true }
                    Button("导出 TXT") { exportTXT() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("重新识别目录？", isPresented: $showReparseConfirm, titleVisibility: .visible) {
            Button("重新识别", role: .destructive) { reparse() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会按新规则重新分章，并尽量按原章节标题恢复阅读进度。")
        }
        .sheet(item: $exportFile) { file in
            VStack(spacing: 16) {
                Image(systemName: "doc.badge.arrow.up").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("导出文件已生成").font(.headline)
                Text(file.url.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                ShareLink(item: file.url) {
                    Label("分享 / 保存到文件", systemImage: "square.and.arrow.up")
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(28)
            .presentationDetents([.medium])
        }
        .alert("提示", isPresented: Binding(
            get: { infoMessage != nil },
            set: { if !$0 { infoMessage = nil } }
        )) {
            Button("好") { infoMessage = nil }
        } message: {
            Text(infoMessage ?? "")
        }
        .sheet(isPresented: $showEdit) {
            LocalBookEditView(book: book) { updated in
                book = updated
            }
        }
        .fullScreenCover(isPresented: $showReader) {
            BookOpeningView(
                coverURL: coverURL, title: book.title, key: book.id,
                sourceFrame: coverFrame, coverImage: zoomImage, cornerRadius: 8
            ) {
                ReaderView(localFileBook: book)
            }
        }
        // 1.9.91：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
        .transaction { $0.disablesAnimations = true }
    }

    private func exportTXT() {
        // PF-10：详情页的书只有标题，导出前按书读回完整正文。
        let text = library.fullChapters(for: book.id)
            .map { "\($0.title)\n\n\($0.content)" }
            .joined(separator: "\n\n")
        guard !text.isEmpty else {
            infoMessage = "这本书没有可导出的正文"
            return
        }
        let safe = book.title.replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            exportFile = LocalExportFile(url: url)
        } catch {
            infoMessage = error.localizedDescription
        }
    }

    private func reparse() {
        let result = library.reparseChapters(book)
        book = result.book
        if result.newCount == result.oldCount {
            infoMessage = "识别完成：仍是 \(result.newCount) 章"
        } else {
            infoMessage = "识别完成：\(result.oldCount) 章 → \(result.newCount) 章"
        }
    }

    /// 1.9.142：封面放大打开——点封面/点按钮同一条路。
    private func openReader() {
        zoomImage = coverURL.flatMap { CoverCache.shared.cached($0) }
        CoverZoomOverlay.shared.open(CoverZoomRequest(
            key: book.id, title: book.title, coverURL: coverURL,
            image: zoomImage, sourceFrame: coverFrame, cornerRadius: 8
        )) { showReader = true }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            LocalCoverView(book: book, coverURL: coverURL)
                .frame(width: 112, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                    coverFrame = $0
                    CoverFrameRegistry.shared.register(key: book.id, frame: $0, cornerRadius: 8)
                }
                // 1.9.142：点封面与点「继续阅读」按钮同一打开动作。
                .onTapGesture { openReader() }
            VStack(alignment: .leading, spacing: 8) {
                Text(book.title).font(.title3.weight(.semibold)).lineLimit(2)
                Text(book.author.isEmpty ? "本地书籍" : book.author)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("共 \(book.chapters.count) 章")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ReadingProgressBar(value: book.readingProgress).frame(width: 100)
                    Text("已读 \(Int(book.readingProgress * 100))%")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("分组：\(book.groupName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                openReader()
            } label: {
                Label(book.progressIndex > 0 ? "继续阅读" : "开始阅读", systemImage: "book")
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
            }
            .buttonStyle(.borderedProminent)
            .tint(.primary)

            Button {
                showEdit = true
            } label: {
                Label("编辑信息", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
            }
            .buttonStyle(.bordered)
        }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("简介").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            Text(book.intro)
                .font(.callout)
                .lineSpacing(3)
                .foregroundStyle(.primary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            infoRow("章节", "\(book.chapters.count) 章")
            Divider().padding(.leading, 16)
            infoRow("当前进度", "第 \(min(book.chapters.count, max(1, book.progressIndex + 1))) 章")
            Divider().padding(.leading, 16)
            infoRow("分组", book.groupName)
            Divider().padding(.leading, 16)
            infoRow("存储", "本机")
        }
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline)
        }
        .padding(.vertical, 13)
    }
}

// MARK: - 本地书编辑

struct LocalBookEditView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LocalLibrary.shared

    let onSaved: (LocalBook) -> Void

    @State private var current: LocalBook
    @State private var title: String
    @State private var author: String
    @State private var intro: String
    @State private var group: String?
    @State private var showCoverPicker = false
    @State private var message: String?

    init(book: LocalBook, onSaved: @escaping (LocalBook) -> Void) {
        self.onSaved = onSaved
        _current = State(initialValue: book)
        _title = State(initialValue: book.title)
        _author = State(initialValue: book.author)
        _intro = State(initialValue: book.intro)
        _group = State(initialValue: book.group)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("封面") {
                    HStack(spacing: 16) {
                        LocalCoverView(book: current, coverURL: library.coverURL(for: current))
                            .frame(width: 72, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 8) {
                            Button("更换封面") { showCoverPicker = true }
                            if current.coverFile != nil {
                                Button("移除封面", role: .destructive) { removeCover() }
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.footnote)
                    }
                }

                Section("信息") {
                    TextField("书名", text: $title)
                    TextField("作者", text: $author)
                    Picker("分组", selection: $group) {
                        Text("未分组").tag(Optional<String>.none)
                        ForEach(library.groups, id: \.self) { name in
                            Text(name).tag(Optional(name))
                        }
                    }
                }

                Section("简介") {
                    TextEditor(text: $intro)
                        .frame(minHeight: 120)
                }

                if let message {
                    Text(message).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("编辑本地书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .fileImporter(isPresented: $showCoverPicker, allowedContentTypes: [.image], allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard let data = try? Data(contentsOf: url),
                          let image = UIImage(data: data),
                          let jpeg = UserAvatarStore.resizedJPEG(image, maxSide: 1200, quality: 0.86) else {
                        message = "读取图片失败"
                        return
                    }
                    if let updated = library.setCover(data: jpeg, for: current) {
                        current = updated
                        onSaved(updated)
                    } else {
                        message = "保存封面失败"
                    }
                case .failure(let error):
                    message = error.localizedDescription
                }
            }
        }
    }

    private func save() {
        var updated = current
        updated.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.author = author.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.intro = intro
        updated.group = group?.isEmpty == true ? nil : group
        if updated.group != current.group {
            // 手动改了分组：记下来，自动分组以后不再动这本书。
            ShelfGroupRuleStore.shared.markManual(
                bookUrl: ShelfBridge.url(for: current), scope: "local")
        }
        library.update(updated)
        current = updated
        onSaved(updated)
        dismiss()
    }

    private func removeCover() {
        library.removeCover(for: current)
        current.coverFile = nil
        onSaved(current)
    }
}


private struct LocalExportFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
