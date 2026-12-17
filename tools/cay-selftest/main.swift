import Foundation

// CaySource 纯逻辑自测（Linux 可编译：只覆盖不依赖 UIKit/JavaScriptCore 的部分）。
// 运行：tools/cay-selftest/run.sh

var failures = 0
func check(_ condition: Bool, _ name: String, _ detail: String = "") {
    if condition {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)  \(detail)")
    }
}

let root = URL(fileURLWithPath: CommandLine.arguments.last!.contains(".cay")
               ? CommandLine.arguments.last!
               : FileManager.default.currentDirectoryPath)
let fixture = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : root.deletingLastPathComponent().appendingPathComponent("fixtures/comments-demo.cay")

// 1) .cay 解码
let data = try Data(contentsOf: fixture)
let sources = try CayBookSource.decodeList(data: data)
check(sources.count == 1, "decodeList 数量=1")
let src = sources[0]
check(src.cay == 1 && src.id == "example.interactive", "顶层 cay/id")
check(src.comments != nil, "comments 解码")
let spec = src.comments!
check(spec.parallel && spec.titleParagraph == -1, "comments.parallel/titleParagraph")
check(spec.paragraphCounts != nil && spec.paragraphList != nil && spec.replies?.call == "loadReplies", "互动操作齐全")
check(spec.paragraphList?.fields["id"]?.rule == "$.commentId", "字段规则解码")
check(spec.paragraphList?.fields["id"]?.prefix == nil, "字段规则默认无 prefix")
check((spec.replies?.call ?? "").isEmpty == false, "replies.call")
check(src.content?.format == "html" && src.toc?.paginated == true, "content/toc 解码")
check(spec.emoji?.pattern == #"\[fn=(\d+)\]"# && spec.emoji?.image.contains("{{id}}") == true, "emoji 解码")

// 2) 模板
let ctx: CayJSON = .object([
    "baseUrl": .string("https://books.example.invalid"),
    "page": .number(3),
    "book": .object(["id": .string("b 1"), "name": .string("测试")]),
])
let rendered = try CayTemplate.render("{{baseUrl}}/book/{{book.id|url}}?page={{page}}&offset={{page|add:-1|mul:20}}", ctx: ctx)
check(rendered == "https://books.example.invalid/book/b%201?page=3&offset=40", "模板拼接+过滤器链", rendered)
let def = try CayTemplate.render("{{missing|default:x}}|{{book.name|upper}}", ctx: ctx)
check(def == "x|测试", "default/upper 过滤器", def)

// 3) JSONPath 子集
let json = try CayJSON.parse(#"{"data":{"items":[{"id":"c1","hot":true,"score":3},{"id":"c2","hot":false,"score":9}],"tags":["a","b","c","d"]}}"#)
check(CayJSONPath.evaluate("$.data.items[*].id", in: json).compactMap { $0.stringValue } == ["c1", "c2"], "JSONPath 通配+字段")
check(CayJSONPath.evaluate("$.data.tags[-1]", in: json).first?.stringValue == "d", "JSONPath 负索引")
check(CayJSONPath.evaluate("$.data.tags[1:3]", in: json).compactMap { $0.stringValue } == ["b", "c"], "JSONPath 切片")
check(CayJSONPath.evaluate("$.data.items[0,1].id", in: json).compactMap { $0.stringValue } == ["c1", "c2"], "JSONPath 并集")
check(CayJSONPath.lookup("data.items[1].score", in: json).intValue == 9, "点路径 lookup")

// 4) Rule
let html = "<div class='list'><div class='book'><a href='/b/1'>书一</a><span class='author'>作者A</span></div><div class='book'><a href='/b/2'>书二</a><span class='author'>作者B</span></div></div>"
let baseUrl = "https://books.example.invalid"
let js: CayRuleEvaluator.JSEvaluator? = nil
let hrefs = try CayRuleEvaluator.evaluateList(CayRule(rule: "@css:.book a@href"), input: .string(html), baseUrl: baseUrl, ctx: ctx, js: js)
check(hrefs.compactMap { $0.stringValue } == ["https://books.example.invalid/b/1", "https://books.example.invalid/b/2"], "CSS 列表 href 自动补绝对地址", "\(hrefs)")
let listOuter = try CayRuleEvaluator.evaluateList(CayRule(rule: "@css:.book@outerHtml"), input: .string(html), baseUrl: baseUrl, ctx: ctx, js: js)
check(listOuter.count == 2 && (listOuter[0].stringValue ?? "").contains("<a href="), "CSS outerHtml 取值")
let engineListRule = CaySourceEngineLogic.normalizedListRule(CayRule(rule: "@css:.book"))
check(engineListRule.rule == "@css:.book@outerHtml", "列表规则自动补 outerHtml")
let author = try CayRuleEvaluator.evaluate(CayRule(rule: "@css:.book .author@text"), input: .string(listOuter[0].stringValue ?? ""), baseUrl: baseUrl, ctx: ctx, js: js)
check(author.stringValue == "作者A", "CSS 字段默认 text", "\(author)")
let regexVal = try CayRuleEvaluator.evaluate(CayRule(rule: "@regex:书(.)"), input: .string(html), baseUrl: baseUrl, ctx: ctx, js: js)
check(regexVal.arrayValue?.compactMap { $0.stringValue } == ["一", "二"], "正则多结果", "\(regexVal.serialized())")
let fallback = try CayRuleEvaluator.evaluate(CayRule(rule: "$.data.missing || $.data.items[0].id"), input: json, baseUrl: baseUrl, ctx: ctx, js: js)
check(fallback.stringValue == "c1", "|| 非空回退")
let combine = try CayRuleEvaluator.evaluate(CayRule(rule: "$.data.tags[0] && $.data.tags[2]"), input: json, baseUrl: baseUrl, ctx: ctx, js: js)
check(combine.arrayValue?.compactMap { $0.stringValue } == ["a", "c"], "&& 结果合并")
var post = CayRule(rule: "@css:.author@text")
post.prefix = "【"
post.suffix = "】"
post.join = ","
let postValue = try CayRuleEvaluator.evaluate(post, input: .string(html), baseUrl: baseUrl, ctx: ctx, js: js)
check(postValue.stringValue == "【作者A,作者B】", "多结果 join + prefix/suffix", "\(postValue.serialized())")
var replaceRule = CayRule(rule: "@css:.author@text")
replaceRule.replace = [["^作者", ""]]
let replaced = try CayRuleEvaluator.evaluate(replaceRule, input: .string(html), baseUrl: baseUrl, ctx: ctx, js: js)
check(replaced.arrayValue?.compactMap { $0.stringValue } == ["A", "B"], "replace 逐条净化", "\(replaced.serialized())")
let templateRule = try CayRuleEvaluator.evaluate(CayRule(rule: "{{book.name}}-{{$.data.items[0].id}}"), input: json, baseUrl: baseUrl, ctx: ctx, js: js)
check(templateRule.stringValue == "测试-c1", "Rule 模板渲染", "\(templateRule.serialized())")
let literal = try CayRuleEvaluator.evaluate(CayRule(rule: "固定文字"), input: json, baseUrl: baseUrl, ctx: ctx, js: js)
check(literal.stringValue == "固定文字", "字面量规则")

// 5) 时间解析（Cay 协议 → 秒）
let t1 = mockParseTime(.number(1_700_000_000))
check(t1.seconds == 1_700_000_000 && t1.text == "", "秒时间戳")
let t2 = mockParseTime(.number(1_700_000_000_000))
check(t2.seconds == 1_700_000_000, "毫秒时间戳 >1e10 按毫秒")
let t3 = mockParseTime(.string("2026-10-25 12:00:00"))
check(t3.seconds > 0 && t3.text == "", "日期串按 Asia/Shanghai 解析")
let t4 = mockParseTime(.string("18天前"))
check(t4.seconds == 0 && t4.text == "18天前", "非日期文本作 timeText")

// 6) 分页判定顺序
func pageHasMore(_ page: CayCommentPage, number: Int) -> Bool { page.hasMore(page: number) }
check(pageHasMore(CayCommentPage(comments: [], hasMore: true), number: 1), "hasMore 优先")
check(!pageHasMore(CayCommentPage(comments: [], isEnd: true), number: 1), "!isEnd")
check(pageHasMore(CayCommentPage(comments: [CayComment(id: "x")], total: 30), number: 1), "条数×page<total")
check(!pageHasMore(CayCommentPage(comments: []), number: 1), "本页非空兜底")

// 7) 旧检出路径
let demo = try JSONSerialization.jsonObject(with: data) as? [String: Any]
check(demo?["cay"] as? Int == 1, "原文件为合法 JSON")

// 8) CommentPager 分页逻辑（孤岛 CommentPager 口径：去重 / 空页续跳 / 重复页停止 / 失败不推进）
func runAsyncAndWait(_ body: @escaping @Sendable () async -> Void) {
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached { await body(); semaphore.signal() }
    semaphore.wait()
}

final class FakeSource {
    var pages: [Int: CayCommentPage] = [:]
    var calls: [(page: Int, cursor: String?)] = []
    var failOnce = false
    var callsRaw = 0
}

let fake = FakeSource()
fake.pages[1] = CayCommentPage(comments: [CayComment(id: "a"), CayComment(id: "b")],
                               total: 30, hasMore: true, cursor: "c1")
fake.pages[2] = CayCommentPage(comments: [CayComment(id: "b"), CayComment(id: "c")],
                               total: 30, hasMore: true, cursor: "c2")
fake.pages[3] = CayCommentPage(comments: [], hasMore: true, cursor: "c3")     // 空页但 hasMore
fake.pages[4] = CayCommentPage(comments: [CayComment(id: "d")], hasMore: false)

let pager1 = CayCommentPager { page, cursor in
    fake.calls.append((page, cursor))
    if fake.failOnce { fake.failOnce = false; throw CaySourceError.timeout }
    return fake.pages[page] ?? CayCommentPage()
}
runAsyncAndWait { await pager1.refresh() }
check(pager1.comments.map { $0.id } == ["a", "b"], "pager refresh 首屏", "\(pager1.comments.map { $0.id })")
check(fake.calls.first?.page == 1 && fake.calls.first?.cursor == nil, "pager 首页不带 cursor")
runAsyncAndWait { await pager1.loadMore() }
check(pager1.comments.map { $0.id } == ["a", "b", "c"], "pager 去重续页", "\(pager1.comments.map { $0.id })")
check(fake.calls.last?.cursor == "c1", "pager 回传上一页 cursor", "\(String(describing: fake.calls.last))")
runAsyncAndWait { await pager1.loadMore() }
// 第 3 页为空但 hasMore=true → 自动续到第 4 页
check(pager1.comments.map { $0.id } == ["a", "b", "c", "d"], "pager 空页 hasMore 继续", "\(pager1.comments.map { $0.id })")
check(!pager1.hasMore, "pager 末页 hasMore=false")

let dupSource = FakeSource()
dupSource.pages[1] = CayCommentPage(comments: [CayComment(id: "x")], hasMore: true)
dupSource.pages[2] = CayCommentPage(comments: [CayComment(id: "x")], hasMore: true)   // 非空重复页
let pager2 = CayCommentPager { page, _ in dupSource.pages[page] ?? CayCommentPage() }
runAsyncAndWait { await pager2.refresh() }
runAsyncAndWait { await pager2.loadMore() }
check(!pager2.hasMore, "pager 非空重复页停止", "hasMore=\(pager2.hasMore)")

let failSource = FakeSource()
failSource.pages[1] = CayCommentPage(comments: [CayComment(id: "m")], hasMore: true)
failSource.pages[2] = CayCommentPage(comments: [CayComment(id: "n")], hasMore: false)
let pager3 = CayCommentPager { page, _ in
    if page == 2 && failSource.callsRaw == 0 { failSource.callsRaw = 1; throw CaySourceError.timeout }
    return failSource.pages[page] ?? CayCommentPage()
}
runAsyncAndWait { await pager3.refresh() }
runAsyncAndWait { await pager3.loadMore() }
check(pager3.comments.map { $0.id } == ["m"] && pager3.page == 2 && pager3.error != nil,
      "pager 失败不推进页码", "page=\(pager3.page) err=\(pager3.error ?? "nil")")
runAsyncAndWait { await pager3.loadMore() }
check(pager3.comments.map { $0.id } == ["m", "n"], "pager 失败后同页重试成功", "\(pager3.comments.map { $0.id })")

let noCursorSource = FakeSource()
noCursorSource.pages[1] = CayCommentPage(comments: [CayComment(id: "k")], hasMore: true, cursor: "ignore")
noCursorSource.pages[2] = CayCommentPage(comments: [], hasMore: false)
let pager4 = CayCommentPager { page, cursor in
    noCursorSource.pages[page] ?? CayCommentPage()
}
pager4.passesCursor = false
runAsyncAndWait { await pager4.refresh() }
runAsyncAndWait { await pager4.loadMore() }
check(pager4.comments.map { $0.id } == ["k"], "pager 不回传 cursor 时仍按 page 翻页")

if failures > 0 {
    print("\n失败 \(failures) 项")
    exit(1)
}
print("\n全部通过")

func mockParseTime(_ value: CayJSON) -> (seconds: Int, text: String) {
    // 与 CaySourceParsing.parseTime 同逻辑（该文件依赖 UIKit 类型，Linux 自测里单独复制一份）。
    if let number = value.intValue {
        return number > 10_000_000_000 ? (number / 1000, "") : (number, "")
    }
    guard let raw = value.stringValue else { return (0, "") }
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { return (0, "") }
    let shanghai = TimeZone(identifier: "Asia/Shanghai") ?? .current
    for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        formatter.timeZone = shanghai
        if let date = formatter.date(from: text) {
            return (Int(date.timeIntervalSince1970), "")
        }
    }
    return (0, text)
}

/// 列表规则默认 outerHtml 的口径（与 CaySourceEngine.normalizedListRule 一致，自测单独复制）。
enum CaySourceEngineLogic {
    static func normalizedListRule(_ rule: CayRule) -> CayRule {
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
}
