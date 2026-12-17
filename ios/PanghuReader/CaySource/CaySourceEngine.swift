import Foundation

// Cay Source v1 执行引擎：正文 + 八类互动操作（§14.1–§14.8）。
//
// 与孤岛一致的口径：
// - 同一操作里 call 优先，parse 会跳过声明式 fields / meta；
// - 字段结果 0 个 → null，1 个 → 原值，多个 → 数组；
// - 分页判定 hasMore → !isEnd → 条数×page<total → 本页非空；
// - 只有段评列表把 cursor 回传下一次请求，本章说与回复只传 page；
// - interactions 不 throws：单组关闭或失败留空，不阻塞整章（parallel 时四组并发）。

struct CayOperationResult {
    var items: [CayJSON] = []
    var meta: [String: CayJSON] = [:]
}

final class CaySourceEngine {

    let source: CayBookSource
    let http = CayHTTPClient()
    lazy var js: CayJSRuntime = CayJSRuntime(
        baseUrl: source.baseUrl,
        sourceInfo: sourceInfoJSON,
        login: loginJSON,
        options: optionsJSON,
        store: persistedStore,
        http: http
    )

    /// 登录表单值（由书源详情页写入）。
    var loginValues: [String: String] = [:] { didSet { persistContext() } }
    /// 用户设置项。
    var optionValues: [String: String] = [:] { didSet { persistContext() } }
    /// 书源密钥（cay 书源里常以 {{login.key}} / {{vars.key}} 使用）。
    var sourceKey: String = ""
    /// 段落号 → 段落 key（哈希）映射；只活在「段评组」，切章清理。
    private var paragraphKeys: [Int: String] = [:]

    private let defaults = UserDefaults.standard
    private var storeKey: String { "cay.store.\(source.id)" }
    private var persistedStore: [String: String] {
        (defaults.dictionary(forKey: storeKey) as? [String: String]) ?? [:]
    }
    private var loginJSON: CayJSON {
        var map: [String: CayJSON] = [:]
        for (key, value) in loginValues { map[key] = .string(value) }
        if !sourceKey.isEmpty, map["key"] == nil { map["key"] = .string(sourceKey) }
        return .object(map)
    }
    private var optionsJSON: CayJSON {
        var map: [String: CayJSON] = [:]
        for (key, value) in optionValues { map[key] = .string(value) }
        return .object(map)
    }
    private var sourceInfoJSON: CayJSON {
        var map: [String: CayJSON] = [
            "id": .string(source.id), "name": .string(source.name),
            "baseUrl": .string(source.baseUrl), "group": .string(source.group),
            "version": .string(source.version), "author": .string(source.author),
            "comment": .string(source.comment),
        ]
        for (key, value) in source.extra { map[key] = value }
        return .object(map)
    }

    init(source: CayBookSource) {
        self.source = source
        if let saved = Self.decodeValues(defaults.dictionary(forKey: "cay.context.\(source.id)")) {
            self.loginValues = saved.login
            self.optionValues = saved.options
            self.sourceKey = saved.key
        }
    }

    // MARK: - 能力

    var supportsComments: Bool { !(source.comments?.isEmpty ?? true) }
    var emojiSpec: CayEmojiSpec? { source.comments?.emoji }
    var paragraphBase: Int { source.content?.paragraphBase ?? 1 }
    var hasParagraphCounts: Bool { source.comments?.paragraphCounts != nil }
    var hasParagraphList: Bool { source.comments?.paragraphList != nil }
    var hasReplies: Bool { source.comments?.replies != nil }
    var hasHot: Bool { source.comments?.hot != nil }
    var hasChapter: Bool { source.comments?.chapter != nil }
    var hasAuthorNote: Bool { source.comments?.authorNote != nil }
    var hasAuthorNoteComments: Bool { source.comments?.authorNoteComments != nil }

    /// 转成胖虎的表情配置（Cay 图片模板用 {{id}}，胖虎用 {n}）。
    var emojiConfig: DpEmojiConfig {
        guard let emoji = source.comments?.emoji else { return .qidianFn }
        var config = DpEmojiConfig()
        config.pattern = emoji.pattern
        config.map = emoji.map
        config.imageTemplate = emoji.image
            .replacingOccurrences(of: "{{id}}", with: "{n}")
            .replacingOccurrences(of: "{{n}}", with: "{n}")
        return config
    }

    func clearParagraphKeys() { paragraphKeys.removeAll() }

    // MARK: - 登录 / 密钥（§14.7）

    func setLoginValue(_ value: String, forKey key: String) {
        loginValues[key] = value
    }

    func setOptionValue(_ value: String, forKey key: String) {
        optionValues[key] = value
    }

    /// 调用书源 `login.check`（或第一个 login.actions.call），返回（是否通过, 提示）。
    func runLoginCheck() async -> (ok: Bool, message: String) {
        let functionName = source.login?.check
            ?? source.login?.actions.first(where: { ($0.call ?? "").isEmpty == false })?.call
            ?? ""
        guard !functionName.isEmpty else { return (false, "书源没有登录检查脚本") }
        let runtime = js
        let script = source.script
        let ctx = context()
        let timeout = source.timeout + 5
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try runtime.callFunction(script: script, name: functionName,
                                         arguments: [ctx], timeout: timeout)
            }.value
            let ok = result["loggedIn"]?.boolValue ?? result["ok"]?.boolValue ?? false
            let raw = result["message"]?.stringValue ?? result.stringValue ?? ""
            return (ok, raw.isEmpty ? (ok ? "验证通过" : "验证失败") : raw)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: - 主链路

    func search(keyword: String, page: Int) async throws -> [CayBookMeta] {
        guard let op = source.search else { throw CaySourceError.missingField("search") }
        var ctx = context(page: page)
        ctx = ctx.setting("key", .string(keyword))
        let result = try await run(op, ctx: ctx)
        return result.items.compactMap { Self.bookMeta($0, fallbackName: keyword) }
    }

    func explore(entry: CayExploreEntry, page: Int) async throws -> [CayBookMeta] {
        var ctx = context(page: page)
        ctx = ctx.setting("pageIndex", .number(Double(max(0, page - 1))))
        ctx = ctx.setting("entry", Self.entryJSON(entry))
        let result = try await run(entry.operation, ctx: ctx)
        return result.items.compactMap { Self.bookMeta($0, fallbackName: entry.title) }
    }

    func detail(book: CayBookMeta) async throws -> CayBookMeta {
        guard let op = source.detail else { return book }
        let result = try await run(op, ctx: context(book: Self.bookJSON(book)))
        guard let merged = result.items.first else { return book }
        return Self.bookMeta(merged, fallbackName: book.name, base: book) ?? book
    }

    func toc(book: CayBookMeta) async throws -> [CayChapterMeta] {
        guard let op = source.toc else { throw CaySourceError.missingField("toc") }
        var chapters: [CayChapterMeta] = []
        var page = 1
        var guardCount = 0
        while true {
            guardCount += 1
            let result = try await run(op, ctx: context(book: Self.bookJSON(book), page: page))
            let items = result.items
            for (offset, item) in items.enumerated() {
                if let chapter = Self.chapterMeta(item, index: chapters.count) {
                    chapters.append(chapter)
                }
                _ = offset
            }
            guard op.paginated else { break }
            let pageInfo = Self.pageMeta(result.meta, page: page, hasItems: !items.isEmpty)
            guard pageInfo.hasMore else { break }
            if guardCount > 400 { break }
            page += 1
        }
        if let extra = source.extraToc {
            let result = try? await run(extra, ctx: context(book: Self.bookJSON(book)))
            if let items = result?.items {
                let inserted = items.compactMap { Self.chapterMeta($0, index: -1) }
                chapters.insert(contentsOf: inserted, at: 0)
            }
        }
        return chapters
    }

    func content(book: CayBookMeta, chapter: CayChapterMeta) async throws -> CayContentResult {
        guard let op = source.content else { throw CaySourceError.missingField("content") }
        clearParagraphKeys()
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter))
        return try await runContent(op, ctx: ctx)
    }

    /// 正文 + 互动一次交付（带标签元组，与孤岛 contentWithInteractions 同形态）。
    func contentWithInteractions(book: CayBookMeta, chapter: CayChapterMeta)
        async throws -> (content: CayContentResult, interactions: CayChapterInteractions) {
        let text = try await content(book: book, chapter: chapter)
        let interactions = await interactions(book: book, chapter: chapter)
        return (text, interactions)
    }

    // MARK: - 互动

    func interactions(book: CayBookMeta, chapter: CayChapterMeta) async -> CayChapterInteractions {
        guard let spec = source.comments, !spec.isEmpty else { return CayChapterInteractions() }
        var result = CayChapterInteractions()
        result.titleParagraph = spec.titleParagraph
        if spec.parallel {
            async let countsTask = parallelCounts(book: book, chapter: chapter, op: spec.paragraphCounts)
            async let hotTask = parallelHot(book: book, chapter: chapter, op: spec.hot)
            async let chapterTask = parallelChapter(book: book, chapter: chapter, op: spec.chapter)
            async let noteTask = parallelNote(book: book, chapter: chapter, op: spec.authorNote)
            async let noteCommentsTask = parallelNoteComments(book: book, chapter: chapter,
                                                              op: spec.authorNoteComments)
            result.paragraphCounts = await countsTask
            result.hasParagraphCounts = spec.paragraphCounts != nil
            result.hotComments = await hotTask
            result.hasHot = spec.hot != nil
            result.chapterComments = await chapterTask
            result.hasChapter = spec.chapter != nil
            result.authorNote = await noteTask
            result.hasAuthorNote = spec.authorNote != nil
            result.authorNoteComments = await noteCommentsTask
            result.hasAuthorNoteComments = spec.authorNoteComments != nil
            return result
        }
        if let op = spec.paragraphCounts {
            result.paragraphCounts = await paragraphCounts(book: book, chapter: chapter, using: op)
            result.hasParagraphCounts = true
        }
        if let op = spec.hot {
            result.hotComments = await hotCommentsList(book: book, chapter: chapter, using: op)
            result.hasHot = true
        }
        if let op = spec.chapter {
            result.chapterComments = await chapterCommentsPage(book: book, chapter: chapter, using: op)
            result.hasChapter = true
        }
        if let op = spec.authorNote {
            result.authorNote = await authorNoteValue(book: book, chapter: chapter, using: op)
            result.hasAuthorNote = true
        }
        if let op = spec.authorNoteComments {
            result.authorNoteComments = await authorCommentsPage(book: book, chapter: chapter, using: op)
            result.hasAuthorNoteComments = true
        }
        return result
    }

    func paragraphCounts(book: CayBookMeta, chapter: CayChapterMeta) async -> [CayParagraphCount] {
        guard let op = source.comments?.paragraphCounts else { return [] }
        return await paragraphCounts(book: book, chapter: chapter, using: op)
    }

    private func paragraphCounts(book: CayBookMeta, chapter: CayChapterMeta, using op: CayOperation)
        async -> [CayParagraphCount] {
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter))
        guard let result = try? await run(op, ctx: ctx) else { return [] }
        var counts: [CayParagraphCount] = []
        for item in result.items {
            let paragraph = item["paragraph"]?.intValue
                ?? item["index"]?.intValue
                ?? item["paragraphId"]?.intValue.map { $0 - 1 }
            let count = item["count"]?.intValue ?? item["num"]?.intValue ?? 0
            guard let paragraph else { continue }
            let key = (item["key"]?.stringValue ?? item["segmentKey"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            counts.append(CayParagraphCount(
                paragraph: paragraph,
                count: max(0, count),
                hot: item["hot"]?.boolValue ?? false,
                key: (key?.isEmpty == true) ? nil : key
            ))
            if let key, !key.isEmpty { paragraphKeys[paragraph] = key }
        }
        return counts.sorted { $0.paragraph < $1.paragraph }
    }

    func paragraphList(book: CayBookMeta, chapter: CayChapterMeta, paragraph: Int,
                       key: String?, page: Int, cursor: String?) async -> CayCommentPage {
        guard let op = source.comments?.paragraphList else { return CayCommentPage() }
        var extra: [String: CayJSON] = [
            "paragraph": .number(Double(paragraph)),
            "paragraphKey": .string(key ?? paragraphKeys[paragraph] ?? ""),
        ]
        if let cursor, !cursor.isEmpty { extra["cursor"] = .string(cursor) }
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter),
                          page: page, extra: extra)
        let resolvedKey = key ?? paragraphKeys[paragraph]
        if let resolvedKey, !resolvedKey.isEmpty { paragraphKeys[paragraph] = resolvedKey }
        return (try? await pageResult(op, ctx: ctx, page: page, kind: "paragraph")) ?? CayCommentPage()
    }

    func chapterComments(book: CayBookMeta, chapter: CayChapterMeta, page: Int) async -> CayCommentPage {
        guard let op = source.comments?.chapter else { return CayCommentPage() }
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter), page: page)
        return (try? await pageResult(op, ctx: ctx, page: page, kind: "chapter")) ?? CayCommentPage()
    }

    private func chapterCommentsPage(book: CayBookMeta, chapter: CayChapterMeta,
                                     using op: CayOperation, page: Int = 1) async -> CayCommentPage? {
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter), page: page)
        return try? await pageResult(op, ctx: ctx, page: page, kind: "chapter")
    }

    func hotComments(book: CayBookMeta, chapter: CayChapterMeta) async -> [CayHotComment] {
        guard let op = source.comments?.hot else { return [] }
        return await hotCommentsList(book: book, chapter: chapter, using: op)
    }

    private func hotCommentsList(book: CayBookMeta, chapter: CayChapterMeta, using op: CayOperation)
        async -> [CayHotComment] {
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter))
        guard let result = try? await run(op, ctx: ctx) else { return [] }
        var output: [CayHotComment] = []
        for (index, item) in result.items.enumerated() {
            let paragraph = item["paragraph"]?.intValue
                ?? item["paragraphId"]?.intValue.map { $0 - 1 }
                ?? 0
            output.append(CayHotComment(
                paragraph: paragraph,
                comment: Self.comment(item, kind: "hot", index: index, page: 1,
                                      chapter: chapter, paragraph: paragraph)
            ))
        }
        return output
    }

    func authorNote(book: CayBookMeta, chapter: CayChapterMeta) async -> CayAuthorNote? {
        guard let op = source.comments?.authorNote else { return nil }
        return await authorNoteValue(book: book, chapter: chapter, using: op)
    }

    private func authorNoteValue(book: CayBookMeta, chapter: CayChapterMeta, using op: CayOperation)
        async -> CayAuthorNote? {
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter))
        guard let result = try? await run(op, ctx: ctx), let item = result.items.first else { return nil }
        let parsed = Self.authorNote(item)
        return (parsed?.text.isEmpty == false || !(parsed?.images.isEmpty ?? true)) ? parsed : nil
    }

    func authorNoteComments(book: CayBookMeta, chapter: CayChapterMeta, page: Int) async -> CayCommentPage? {
        guard let op = source.comments?.authorNoteComments else { return nil }
        return await authorCommentsPage(book: book, chapter: chapter, using: op, page: page)
    }

    private func authorCommentsPage(book: CayBookMeta, chapter: CayChapterMeta, using op: CayOperation,
                                    page: Int = 1) async -> CayCommentPage? {
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter), page: page)
        return try? await pageResult(op, ctx: ctx, page: page, kind: "authorNoteComments")
    }

    /// 楼中楼：父评论 → 一页回复（只传 page，cursor 不回传）。
    func replies(book: CayBookMeta, chapter: CayChapterMeta, parent: CayComment,
                 paragraph: Int?, page: Int) async -> CayCommentPage {
        guard let op = source.comments?.replies else { return CayCommentPage() }
        var commentMap: [String: CayJSON] = [
            "id": .string(parent.id), "user": .string(parent.user),
        ]
        if !parent.avatar.isEmpty { commentMap["avatar"] = .string(parent.avatar) }
        if parent.replyCount > 0 { commentMap["replyCount"] = .number(Double(parent.replyCount)) }
        if !parent.vars.isEmpty { commentMap["vars"] = .object(parent.vars) }
        var extra: [String: CayJSON] = ["comment": .object(commentMap)]
        if let paragraph { extra["paragraph"] = .number(Double(paragraph)) }
        let ctx = context(book: Self.bookJSON(book), chapter: Self.chapterJSON(chapter),
                          page: page, extra: extra)
        return (try? await pageResult(op, ctx: ctx, page: page, kind: "replies",
                                     parent: parent)) ?? CayCommentPage()
    }


    // MARK: - 并行分组的单项入口（无操作时返回空，与孤岛「关闭的互动不请求」一致）

    private func parallelCounts(book: CayBookMeta, chapter: CayChapterMeta,
                                op: CayOperation?) async -> [CayParagraphCount] {
        guard let op else { return [] }
        return await paragraphCounts(book: book, chapter: chapter, using: op)
    }

    private func parallelHot(book: CayBookMeta, chapter: CayChapterMeta,
                             op: CayOperation?) async -> [CayHotComment] {
        guard let op else { return [] }
        return await hotCommentsList(book: book, chapter: chapter, using: op)
    }

    private func parallelChapter(book: CayBookMeta, chapter: CayChapterMeta,
                                 op: CayOperation?) async -> CayCommentPage? {
        guard let op else { return nil }
        return await chapterCommentsPage(book: book, chapter: chapter, using: op)
    }

    private func parallelNote(book: CayBookMeta, chapter: CayChapterMeta,
                              op: CayOperation?) async -> CayAuthorNote? {
        guard let op else { return nil }
        return await authorNoteValue(book: book, chapter: chapter, using: op)
    }

    private func parallelNoteComments(book: CayBookMeta, chapter: CayChapterMeta,
                                      op: CayOperation?) async -> CayCommentPage? {
        guard let op else { return nil }
        return await authorCommentsPage(book: book, chapter: chapter, using: op)
    }

    // MARK: - Operation 执行

    private func run(_ op: CayOperation, ctx: CayJSON) async throws -> CayOperationResult {
        if op.call == nil && op.parse == nil && op.request == nil {
            throw CaySourceError.missingField("operation(call/request/parse)")
        }
        let runtime = js
        let script = source.script
        let headers = source.headers
        let errorRule = op.error ?? source.errorRule
        let http = self.http
        let timeout = source.timeout
        let sourceBaseUrl = source.baseUrl
        return try await Task.detached(priority: .userInitiated) {
            if let call = op.call {
                let value = try runtime.callFunction(script: script, name: call,
                                                     arguments: [ctx], timeout: timeout + 5)
                return Self.normalizeItems(value)
            }
            let baseUrl = sourceBaseUrl
            guard let spec = op.request else { throw CaySourceError.missingField("request") }
            let rendered = try Self.renderRequest(spec, headers: headers, ctx: ctx,
                                                  baseUrl: baseUrl, runtime: runtime,
                                                  script: script)
            let request = try CayHTTPClient.buildRequest(
                url: rendered.url, method: rendered.method, headers: rendered.headers,
                body: rendered.body, timeout: spec.timeout ?? timeout
            )
            let response = try await Self.awaitFetch(http: http, request: request,
                                                     charset: spec.charset ?? "")
            if let errorRule, !errorRule.rule.isEmpty {
                let doc = Self.document(from: response.body)
                let message = runtime.evaluateRuleJS(errorRule.rule, value: doc, ctx: ctx)
                    .stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !message.isEmpty { throw CaySourceError.server(message) }
            }
            if let parse = op.parse {
                let responseJSON = CayJSON.object([
                    "status": .number(Double(response.status)),
                    "url": .string(response.url),
                    "headers": .object(response.headers.mapValues { CayJSON.string($0) }),
                    "body": .string(response.body),
                ])
                _ = merged(ctx, ["response": responseJSON])
                let value = try runtime.callFunction(script: script, name: parse,
                                                     arguments: [responseJSON, ctx],
                                                     timeout: timeout + 5)
                return Self.normalizeItems(value)
            }
            return Self.applyDeclarative(op: op, body: response.body, ctx: ctx,
                                         baseUrl: baseUrl, runtime: runtime)
        }.value
    }

    private func pageResult(_ op: CayOperation, ctx: CayJSON, page: Int, kind: String,
                            parent: CayComment? = nil) async throws -> CayCommentPage {
        let result = try await run(op, ctx: ctx)
        let comments = result.items.enumerated().map { index, item in
            Self.comment(item, kind: kind, index: index, page: page,
                         chapter: Self.chapterFromContext(ctx),
                         paragraph: Self.paragraphFromContext(ctx), parent: parent)
        }
        var cursor = result.meta["cursor"]?.stringValue
        if cursor?.isEmpty == true { cursor = nil }
        return CayCommentPage(
            comments: comments,
            total: result.meta["total"]?.intValue,
            hasMore: result.meta["hasMore"]?.boolValue,
            isEnd: result.meta["isEnd"]?.boolValue,
            cursor: cursor
        )
    }

    private static func awaitFetch(http: CayHTTPClient, request: URLRequest,
                                   charset: String) async throws -> CayHTTPClient.Response {
        try await http.request(request, charset: charset)
    }

    private struct RenderedRequest {
        var url: String
        var method: String
        var headers: [String: String]
        var body: String?
    }

    private static func renderRequest(_ spec: CayRequestSpec, headers base: [String: String],
                                      ctx: CayJSON, baseUrl: String, runtime: CayJSRuntime,
                                      script: String) throws -> RenderedRequest {
        let jsClosure: CayRuleEvaluator.JSEvaluator = { source, value, context in
            runtime.evaluateRuleJS(source, value: value, ctx: context)
        }
        let renderedURL = try renderText(spec.url, ctx: ctx, baseUrl: baseUrl, js: jsClosure)
        let url = CayHTML.absolute(renderedURL, baseUrl: baseUrl)
        guard !url.isEmpty else { throw CaySourceError.request("URL 渲染为空") }
        var renderedHeaders: [String: String] = [:]
        for (key, value) in base {
            renderedHeaders[key] = try renderText(value, ctx: ctx, baseUrl: baseUrl, js: jsClosure)
        }
        for (key, value) in spec.headers {
            renderedHeaders[key] = try renderText(value, ctx: ctx, baseUrl: baseUrl, js: jsClosure)
        }
        let body = spec.body.flatMap { text in
            (try? renderText(text, ctx: ctx, baseUrl: baseUrl, js: jsClosure))
        }
        return RenderedRequest(url: url, method: spec.method, headers: renderedHeaders, body: body)
    }

    private static func renderText(_ template: String, ctx: CayJSON, baseUrl: String,
                                   js: @escaping CayRuleEvaluator.JSEvaluator) throws -> String {
        try CayTemplate.render(template, node: nil, ctx: ctx, baseUrl: baseUrl, js: js)
    }

    private static func applyDeclarative(op: CayOperation, body: String, ctx: CayJSON,
                                         baseUrl: String, runtime: CayJSRuntime) -> CayOperationResult {
        let jsClosure: CayRuleEvaluator.JSEvaluator = { source, value, context in
            runtime.evaluateRuleJS(source, value: value, ctx: context)
        }
        let doc = document(from: body)
        var result = CayOperationResult()
        var items: [CayJSON] = []
        if let list = op.list, !list.rule.isEmpty {
            let listRule = normalizedListRule(list)
            items = (try? CayRuleEvaluator.evaluateList(listRule, input: doc, baseUrl: baseUrl,
                                                        ctx: ctx, js: jsClosure)) ?? []
        } else if case .array(let array) = doc {
            items = array
        } else {
            items = [doc]
        }
        if op.fields.isEmpty {
            result.items = items
        } else {
            result.items = items.map { item in
                var map: [String: CayJSON] = [:]
                for (key, rule) in op.fields {
                    let value = (try? CayRuleEvaluator.evaluate(rule, input: item, baseUrl: baseUrl,
                                                                ctx: ctx, js: jsClosure)) ?? .null
                    map[key] = value
                }
                // 未知字段平铺进 vars（Cay：comment.vars.xxx / book.vars.xxx 可读）
                if case .object(let raw) = item {
                    var vars: [String: CayJSON] = [:]
                    for (key, value) in raw where map[key] == nil { vars[key] = value }
                    if !vars.isEmpty, map["vars"] == nil { map["vars"] = .object(vars) }
                }
                return .object(map)
            }
        }
        for (key, rule) in op.meta {
            result.meta[key] = (try? CayRuleEvaluator.evaluate(rule, input: doc, baseUrl: baseUrl,
                                                              ctx: ctx, js: jsClosure)) ?? .null
        }
        return result
    }

    /// 列表规则默认输出 outerHtml（§5.1：fields 再针对每条片段执行）。
    private static func normalizedListRule(_ rule: CayRule) -> CayRule {
        guard rule.rule.hasPrefix("@css:") else { return rule }
        let body = String(rule.rule.dropFirst(5))
        if let at = body.lastIndex(of: "@") {
            let suffix = String(body[body.index(after: at)...]).trimmingCharacters(in: .whitespaces)
            let known: Set<String> = ["text", "ownText", "html", "outerHtml", "textNodes"]
            if known.contains(suffix) { return rule }
        }
        var copy = rule
        copy.rule = rule.rule + "@outerHtml"
        return copy
    }

    private static func normalizeItems(_ value: CayJSON) -> CayOperationResult {
        var result = CayOperationResult()
        if case .array(let items) = value {
            result.items = items
            return result
        }
        if case .object(let map) = value {
            if let items = map["items"]?.arrayValue {
                result.items = items
                for key in ["total", "hasMore", "isEnd", "cursor"] {
                    if let meta = map[key] { result.meta[key] = meta }
                }
                return result
            }
            result.items = [value]
            return result
        }
        if case .string(let text) = value {
            result.items = [.string(text)]
            return result
        }
        return result
    }

    static func document(from body: String) -> CayJSON {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let parsed = try? CayJSON.parse(trimmed) { return parsed }
        }
        return .string(body)
    }

    // MARK: - ctx

    private func context(book: CayJSON = .null, chapter: CayJSON = .null, page: Int? = nil,
                         extra: [String: CayJSON] = [:]) -> CayJSON {
        var map: [String: CayJSON] = [
            "baseUrl": .string(source.baseUrl),
            "source": sourceInfoJSON,
            "login": loginJSON,
            "options": optionsJSON,
            "book": book,
            "chapter": chapter,
            "vars": .object(["key": .string(sourceKey)]),
        ]
        var storeMap: [String: CayJSON] = [:]
        for (key, value) in persistedStore { storeMap[key] = .string(value) }
        map["store"] = .object(storeMap)
        if let page {
            map["page"] = .number(Double(page))
            map["pageIndex"] = .number(Double(max(0, page - 1)))
        }
        for (key, value) in extra { map[key] = value }
        return .object(map)
    }

    private func persistContext() {
        var values: [String: Any] = [:]
        if !loginValues.isEmpty { values["login"] = loginValues }
        if !optionValues.isEmpty { values["options"] = optionValues }
        if !sourceKey.isEmpty { values["key"] = sourceKey }
        defaults.set(values.isEmpty ? nil : values, forKey: "cay.context.\(source.id)")
        js.updateContext(login: loginJSON, options: optionsJSON, store: persistedStore)
    }

    func persistStore(_ store: [String: String]) {
        defaults.set(store, forKey: storeKey)
    }

    private static func decodeValues(_ raw: [String: Any]?) -> (login: [String: String], options: [String: String], key: String)? {
        guard let raw else { return nil }
        return (
            (raw["login"] as? [String: String]) ?? [:],
            (raw["options"] as? [String: String]) ?? [:],
            (raw["key"] as? String) ?? ""
        )
    }
}

private func merged(_ base: CayJSON, _ additions: [String: CayJSON]) -> CayJSON {
    if case .object(let map) = base {
        var copy = map
        for (key, value) in additions { copy[key] = value }
        return .object(copy)
    }
    return .object(additions)
}
