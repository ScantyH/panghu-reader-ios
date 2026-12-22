import SwiftUI

/// 胖虎原有入口（发现/搜索/书架/详情）里的 Legado 本地书源书 → 孤岛 `CayReaderView`（Legado 正文模式）。
///
/// - 目录/正文：走胖虎已有的 `LocalReaderDataProvider`（Legado 运行时；正文由 LocalDpParser 去掉
///   服务端下发的段评角标/卡片图片，只留纯文本）。
/// - 段评/热评/本章说/作者说：不用源里内嵌的段评图，走我们自己的 Cay 段评接口
///   （按 `baseUrl` 匹配已导入的 `.cay` 源，用其 comments 操作 + 书源密钥）。
/// - 加载顺序：先正文上屏，再异步拉段评（两阶段）。
enum CaySourceBridge {

    /// 找到与该 Legado 本地书源指向同一后端的已导入 `.cay` 源（用来提供段评接口）。
    static func match(_ localBook: OfflineSearchBook) -> CayBookSource? {
        let sourceID = normalized(localBook.sourceID)
        guard !sourceID.isEmpty else { return nil }
        return CaySourceFiles.loadAll().first { source in
            normalized(source.baseUrl) == sourceID
        }
    }

    /// 找到与该 baseUrl 相同的已导入 `.cay` 源。
    static func match(baseUrl: String) -> CayBookSource? {
        let sourceID = normalized(baseUrl)
        guard !sourceID.isEmpty else { return nil }
        return CaySourceFiles.loadAll().first { source in
            normalized(source.baseUrl) == sourceID
        }
    }

    static func normalized(_ url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// 抓第一个 ≥5 位数字串（起点 BookId / ChapterId），用来拼 Cay 段评接口参数或书 id。
    static func numericBookID(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\d{5,}") else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: match.range)
    }

    /// 章节 URL 里的章节 id：`/book/<bid>/chapter/<cid>` 或 `/vip/<cid>`；取不到再取最后一段数字。
    static func chapterID(from url: String) -> String? {
        if let regex = try? NSRegularExpression(pattern: "/(?:chapter|vip)/(\\d+)") {
            let ns = url as NSString
            if let match = regex.firstMatch(in: url, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges > 1 {
                return ns.substring(with: match.range(at: 1))
            }
        }
        guard let regex = try? NSRegularExpression(pattern: "\\d{5,}") else { return nil }
        let ns = url as NSString
        let matches = regex.matches(in: url, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return nil }
        return ns.substring(with: last.range)
    }

    static func isNumericID(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isNumber }
    }
}

/// 阅读入口包装：APP 本地三格式共用出口。
/// - `.cay` 书源走原生 Cay 引擎（正文先上屏，再两阶段取段评/热评/本章说）。
/// - Legado 规则/WebView 书源走本地正文 provider，并把匹配到的 Cay 段评
///   作为增量能力，两类引擎互不替代，也不从后端补书源或密钥。
struct CayOrLocalReader: View {
    let localBook: OfflineSearchBook
    var startChapter: Int? = nil

    var body: some View {
        if let target = nativeCayTarget {
            CayReaderView(source: target.source, book: target.book,
                          startChapter: startChapter)
        } else {
            CayReaderView(legadoBook: localBook,
                          commentSource: CaySourceBridge.match(localBook),
                          startChapter: startChapter)
        }
    }

    /// 从 APP 本地统一书源池找 `.cay` 源并还原搜索/发现结果中的书元数据。
    private var nativeCayTarget: (source: CayBookSource, book: CayBookMeta)? {
        guard let local = OfflineSourceStore.shared.sources.first(
                where: { $0.id == localBook.sourceID }),
              local.isCaySource,
              let data = local.rawJSON.data(using: .utf8),
              let root = try? CayJSON.parse(data),
              let source = try? CayBookSource.decode(root) else { return nil }
        let meta: CayBookMeta
        if let decoded = try? CayOfflineURLCodec.decodeBook(
            localBook.bookUrl, sourceID: source.id) {
            meta = decoded
        } else {
            let identifier = CaySourceBridge.numericBookID(from: localBook.bookUrl)
                ?? localBook.bookUrl
            meta = CayBookMeta(
                id: identifier, name: localBook.name, author: localBook.author,
                cover: localBook.coverUrl, intro: localBook.intro, kind: localBook.kind,
                lastChapter: localBook.lastChapter, url: localBook.bookUrl)
        }
        return (source, meta)
    }
}

/// 本地书源结果在所有入口的统一阅读出口。
///
/// 书源、规则、密钥与正文始终由 APP 本地三格式引擎执行；只有后端登录模式的
/// 书架元数据和进度走已有后端接口。首次从搜索/发现打开时先 saveBook，确保
/// 后端有这本书可供书架、书仓与双端进度关联，再进入带同步的阅读适配器。
struct AdaptiveLocalReader: View {
    let localBook: OfflineSearchBook
    var startChapter: Int? = nil

    @EnvironmentObject private var session: Session
    @State private var backendReady = false
    @State private var backendError: String?

    var body: some View {
        Group {
            if session.localMode || session.client == nil {
                CayOrLocalReader(localBook: localBook, startChapter: startChapter)
            } else if backendReady {
                ReaderView(localBook: localBook, startChapter: startChapter)
            } else if let backendError {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.icloud")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("无法保存后端书籍元数据")
                        .font(.headline)
                    Text(backendError)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        Task { await prepareBackend() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在关联后端书籍信息…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: localBook.id) {
            await prepareBackend()
        }
    }

    @MainActor
    private func prepareBackend() async {
        guard !session.localMode, let client = session.client else {
            backendReady = true
            return
        }
        backendReady = false
        backendError = nil
        do {
            _ = try await client.saveBook(LocalReaderDataProvider.makeBook(for: localBook))
            backendReady = true
        } catch {
            backendError = error.localizedDescription
        }
    }
}
