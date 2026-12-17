import SwiftUI

/// 书源端到端自检：解码 / 登录值 / 登录检查 / 搜索 / 目录 / 正文 / 段评，逐步显示耗时与错误。
@MainActor
final class CayDiagnosticsModel: ObservableObject {
    struct Step: Identifiable {
        let id = UUID()
        let title: String
        var detail: String
        var ok: Bool?
        var running: Bool = false
    }

    @Published var steps: [Step] = []
    let source: CayBookSource

    init(source: CayBookSource) { self.source = source }

    func run() async {
        steps = []
        steps.append(Step(title: "书源",
                          detail: "id \(source.id) · \(source.name) · \(source.baseUrl) · enabled=\(source.enabled) · \(source.comments == nil ? "无互动配置" : "有互动配置") · login 字段 \(source.login?.fields.count ?? 0)",
                          ok: true))
        let saved = CaySourceFiles.loginValues(for: source.id)
        let masked = saved.map { "\($0.key)=\(mask($0.value))" }.sorted().joined(separator: " ")
        let needsKey = !(source.login?.fields.isEmpty ?? true)
        steps.append(Step(title: "登录值",
                          detail: saved.isEmpty ? (needsKey ? "未保存密钥" : "无需密钥") : masked,
                          ok: saved.isEmpty ? !needsKey : true))

        let engine = CaySourceEngine(source: source)
        for (key, value) in saved { engine.setLoginValue(value, forKey: key) }

        // 1. 登录检查（书源脚本 check）
        if source.login?.check != nil || !(source.login?.actions.isEmpty ?? true) {
            add("登录检查")
            let t = Date()
            let check = await engine.runLoginCheck()
            finish("登录检查",
                   detail: "\(check.ok ? "通过" : "失败")：\(check.message) · \(ms(t))",
                   ok: check.ok)
        }

        // 2. 搜索
        let keyword = "斗破苍穹"
        add("搜索「\(keyword)」")
        let tSearch = Date()
        let books: [CayBookMeta]
        do {
            books = try await engine.search(keyword: keyword, page: 1)
            finish("搜索「\(keyword)」",
                   detail: "\(books.count) 条 · \(ms(tSearch)) · 首条 \(books.first.map { "\($0.name)(\($0.id))" } ?? "-")",
                   ok: !books.isEmpty)
        } catch {
            finish("搜索「\(keyword)」", detail: "\(error.localizedDescription) · \(ms(tSearch))", ok: false)
            return
        }
        guard let book = books.first(where: { $0.name.contains("斗破") }) ?? books.first else { return }

        // 3. 目录
        add("目录")
        let tToc = Date()
        let chapters: [CayChapterMeta]
        do {
            chapters = try await engine.toc(book: book)
            finish("目录",
                   detail: "\(chapters.count) 章 · \(ms(tToc)) · 首章 \(chapters.first?.title ?? "-")",
                   ok: !chapters.isEmpty)
        } catch {
            finish("目录", detail: "\(error.localizedDescription) · \(ms(tToc))", ok: false)
            return
        }
        guard let chapter = chapters.first else { return }

        // 4. 正文
        add("正文")
        let tContent = Date()
        do {
            let content = try await engine.content(book: book, chapter: chapter)
            finish("正文",
                   detail: "\(content.text.count) 字 · \(content.paragraphs.count) 段 · \(ms(tContent)) · \(content.text.prefix(24))",
                   ok: !content.text.isEmpty)
        } catch {
            finish("正文", detail: "\(error.localizedDescription) · \(ms(tContent))", ok: false)
        }

        // 5. 段评/热评/本章说/作者说
        add("段评/热评/本章说/作者说")
        let tInter = Date()
        let inter = await engine.interactions(book: book, chapter: chapter)
        finish("段评/热评/本章说/作者说",
               detail: "段评计数 \(inter.paragraphCounts.count) · 热评 \(inter.hotComments.count) · 本章说 \(inter.chapterComments?.comments.count ?? 0) · 作者说 \(inter.authorNote == nil ? "无" : "有") · \(ms(tInter))",
               ok: !inter.paragraphCounts.isEmpty || !inter.hotComments.isEmpty
                   || !((inter.chapterComments?.comments.isEmpty) ?? true))
    }

    private func add(_ title: String) {
        steps.append(Step(title: title, detail: "运行中…", running: true))
    }

    private func finish(_ title: String, detail: String, ok: Bool) {
        guard let index = steps.firstIndex(where: { $0.title == title }) else { return }
        steps[index].detail = detail
        steps[index].ok = ok
        steps[index].running = false
    }

    private func ms(_ start: Date) -> String {
        "\(Int(Date().timeIntervalSince(start) * 1000))ms"
    }

    private func mask(_ value: String) -> String {
        value.count <= 6 ? "***" : "\(value.prefix(2))…\(value.suffix(2))"
    }
}

struct CayDiagnosticsView: View {
    let source: CayBookSource
    @StateObject private var model: CayDiagnosticsModel
    @Environment(\.dismiss) private var dismiss

    init(source: CayBookSource) {
        self.source = source
        _model = StateObject(wrappedValue: CayDiagnosticsModel(source: source))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("自检 · \(source.name)") {
                    ForEach(model.steps) { step in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if step.running {
                                    ProgressView().controlSize(.small)
                                } else if let ok = step.ok {
                                    Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                        .foregroundStyle(ok ? Color.green : Color.red)
                                }
                                Text(step.title).font(.subheadline.weight(.semibold))
                            }
                            Text(step.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    }
                }
                Section {
                    Button("重新自检") { Task { await model.run() } }
                }
                Section {
                    Text("把这一页截图发给开发者，就能定位卡在哪一步（解码 / 密钥 / 搜索 / 目录 / 正文 / 段评）。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("书源自检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("关闭") { dismiss() } }
            }
            .task { await model.run() }
        }
    }
}
