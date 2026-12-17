# Cay Source v1 移植说明（阅读 + 段评/章评）

来源：孤岛 Cay 0.2.2 IPA 逆向还原的协议与数据模型（见另一目录 `Cay_Source_Restored/` 的
`analysis/COMMENTS_API.md`、`analysis/READER.md`、`analysis/CONTENT_THEN_INTERACTIONS.md`、
`examples/comments-demo.cay`）。

## 1. 结论先说

孤岛的原生函数体在发布版二进制里拿不到（只有类型/字段/成员名/协议）。所以这次移植的是
**可确证的协议语义与数据结构**，在胖虎的技术栈（SwiftUI + Foundation + JavaScriptCore + CommonCrypto）
里重新实现了一遍。**界面层按孤岛结构自己实现（不使用胖虎的 `ReaderView` / `DpPanelView` / `DpCommentCard` 等 UI）**：

- 新增 `ios/PanghuReader/CaySource/`（引擎与数据层）与 `ios/PanghuReader/CaySource/UI/`（孤岛风格 SwiftUI 界面，
  15 + 12 个 Swift 文件），全部自包含，只读复用工程里的 `LiteHTML`/`LiteNode` 与 `SourceHTTP.decode`。
- 新增入口：**我的 → Cay 书源**（导入 `.cay`、搜索）→ 直接进 **`CayReaderView`**（孤岛 UI）。
- 孤岛 UI 覆盖：阅读页（正文 / 段评气泡 / 热评卡片 / 章末本章说预览 / 作者说 / 目录 / 上下章 / 设置）、
  评论面板（半屏/全屏 + 下滑关闭）、段评面板（顶部引用原文）、本章说、作者说、作者说评论、楼中楼
  （内联条数 + 展开 + 分页）、热评卡片（glass/card/line/hidden）、孤岛 `ReaderStyle` 评论字段设置面板。
- 胖虎原 UI 路线（`CayCommentAdapter` → `Dp*` 模型、`CayReaderDataProvider` → `ReaderDataProvider`）保留为
  **可选兼容层**，不参与 Cay 书源的默认入口；`ReaderView.ensureProvider()` 里 `cay://` 分支仍可兜底。
- 纯逻辑部分（解码 / 模板 / JSONPath / CSS / Rule / 分页判定 / 时间解析 / CommentPager 分页行为）用
  Swift 5.10 在 Linux 真编译并跑通 **47 项自测**（`tools/cay-selftest/run.sh`）。

## 2. 文件与职责

| 文件 | 对应孤岛语义 | 说明 |
|---|---|---|
| `CayJSON.swift` | 动态 JSON | 区分 Bool/数字/字符串，自带序列化（不依赖 Darwin 的 CF 判定） |
| `CaySourceModels.swift` | §14.1–14.8 全部模型 | `CayBookSource`（10 个顶层操作/字段）、`CayOperation`(8)、`CayRule`(6)、`CayContentOperation`、`CayCommentSpec`(10)、`CayEmojiSpec`、`CayComment`(18+)、`CayCommentPage`、`CayParagraphCount`、`CayHotComment`、`CayAuthorNote`、`CayChapterInteractions` |
| `CayTemplate.swift` | §14.4 模板过滤器 | `{{expr|url|json|trim|lower|upper|base64|default:x|mul:n|add:n}}` 链式，`{{$.path}}` 打当前节点 |
| `CayJSONPath.swift` | JSONPath 子集 | `.key`/`['key']`/`[n]`/`[-n]`/`[*]`/`.*`/`..key`/`[a,b]`/`[start:end]` |
| `CayHTML.swift` | `@css:选择器@取值方式` | 复用项目 `LiteHTML`；支持 tag/.class/#id/属性比较、逗号、后代、`>`；取值 text/ownText/html/outerHtml/textNodes/属性；href/src 自动补绝对地址 |
| `CayRule.swift` | §14.4 Rule | `$`/`@json:`/`@css:`/`@regex:`/`@js:`/`{{模板}}`/字面量；`A \|\| B` 回退、`A && B` 合并；后处理顺序 求值→replace→join→js→prefix/suffix；字段 0/1/多结果 → null/值/数组；列表默认 outerHtml |
| `CayHTTP.swift` | §14.5 HTTP | 共享 `HTTPCookieStorage`、charset 解码复用 `SourceHTTP.decode`；async 与 JS 用同步两种入口 |
| `CayJSRuntime.swift` | §14.6 宿主 API + §14.8 并行 | JavaScriptCore；`cay.http.*` 同步阻塞返回（`await` 非 Promise 值合法）→ `async function` 可跑；宿主：http/store/cookie/encoding/crypto/html/rule/source/login/options；每次调用独立 JSContext |
| `CayCrypto.swift` | `cay.crypto.*` | md5/sha1/sha256/hmac（CommonCrypto）、AES/3DES（ECB/CBC + PKCS7，utf8/base64/hex 编码） |
| `CaySourceEngine.swift` | §14.2 Operation 执行 | `search/explore/detail/toc/extraToc/content/comments`；`call` 优先、`parse(response, ctx)`、声明式 list/fields/meta、error 规则；四组互动并行（`parallel`）；`contentWithInteractions` 两阶段 |
| `CaySourceParsing.swift` | §14.8 字段/时间/正文 | 评论字段映射与占位稳定 ID；`time`：秒/毫秒(>1e10)/ISO8601/多日期串（Asia/Shanghai），失败留 `timeText`；html/text 拆段；replace；`vars` 平铺未知字段；`{{paragraphKey}}` 映射 |
| `CayCommentAdapter.swift` | 映射层 | 转胖虎 `DpMarker/DpComment/DpReply/ChapterCommentsPage/DpPanelResult/DpRepliesResult/ParagraphDiscussion/AuthorNote/ChapterInteractionResult`；Cay 秒→胖虎毫秒；emoji 配置 `{{id}}`→`{n}` |
| `CayReaderDataProvider.swift` | 阅读器 | 实现胖虎 `ReaderDataProvider` 全协议：目录/正文/进度/书签/笔记/段评计数/热评/面板/楼中楼/本章说/作者说/作者说评论 |
| `CaySourceStore.swift` | 书源管理 | 导入 `.cay`（单对象/数组/`{"sources":[]}`）、同 ID 覆盖保留启用状态、持久化到 Application Support、`cay://sourceId/bookId` 解析 |
| `CaySourcesView.swift` | UI | 书源列表 + 粘贴/文件导入 + 搜索 + 打开 `ReaderView` |

### 孤岛 UI 文件（`CaySource/UI/`，均按孤岛还原类型命名/字段组织）

| 文件 | 对应孤岛类型 | 说明 |
|---|---|---|
| `CayStyle.swift` | `ReaderStyle` / `ReadingTheme` / `PageMode` / `HotCommentStyle` / `CommentPanelSize` / `CommentTarget` | 孤岛 `ReaderStyle` 的 23 个评论/阅读字段 + 6 个主题色字段，`CayStyleStore` 持久化 |
| `CayCommentPager.swift` | `CayCore.CommentPager` | 分页核心：去重 `knownIDs`、cursor 只段评回传、空页 hasMore 自动续跳、非空重复页停止、失败不推进页码 |
| `CayEmojiText.swift` | `EmojiSpec` | pattern 第 1 捕获组、map/image（`{{id}}`） |
| `CayCommentRowView.swift` | `CommentRow` / `CommentRow.Style` / `CommentQuote` | 头像、用户名、作者标、称号、回复对象、正文、图片、语音、时间/地区/点赞/回复数 |
| `CayReplyThreadView.swift` | `ReplyThread` / `ReplyThread.Style` | 内联条数、展开/收起、加载更多、回复分页器 |
| `CayCommentPanelView.swift` | `CommentPanel` | 半屏/全屏、下滑关闭、`swipeToClose` |
| `CayCommentsSheetView.swift` | `CommentsSheet` / `CommentTarget` | 段评（引用原文）/ 本章说 / 作者说 三入口共用一个面板 |
| `CayHotCommentCardView.swift` | `HotCommentCard` / `HotCommentStyle` | glass / card / line / custom / hidden，`lines` 行数 |
| `CayAuthorNoteView.swift` | `AuthorNoteSheet` / `AuthorNoteContent` / `AuthorNoteAvatar` | 「作者的话」卡片，glass/card/plain/hidden |
| `CayParagraphBubbleView.swift` | `ParagraphBubble` | `{{count}}评` 气泡 |
| `CayReaderView.swift` | `ReaderView` / `PageActions` | 正文 + 热评 + 气泡 + 章末本章说/作者说 + 目录 + 上下章；两阶段加载（先正文后互动） |
| `CayReaderSettingsView.swift` | `ReaderStyle` 字段 | 字号/行距/评论字号/热评样式/面板尺寸/内联回复/主题色 |

接线改动：

- `Features/Me/MeView.swift`：「阅读」分组加 `NavigationLink { CaySourcesView() }`（「Cay 书源」）。
- `CaySource/CaySourcesView.swift`：搜索点书 → `CayReaderView(source:book:)`（**不再进胖虎 `ReaderView`**）。
- `Features/Reader/ReaderView.swift` `ensureProvider()`：`cay://` 分支保留为兼容兜底。

## 3. 与孤岛口径逐条对齐

| 口径 | 实现位置 |
|---|---|
| `call` 最高优先、`parse` 跳过 fields/meta | `CaySourceEngine.run` |
| 字段 0/1/多 → null/值/数组 | `CayRuleEvaluator.evaluate` + `collapse` |
| 列表 `@css:` 默认 outerHtml | `CaySourceEngine.normalizedListRule` |
| `@css:sel@href` 自动补 baseUrl | `CayHTML.absolute` |
| 分页 `hasMore→!isEnd→条数×page<total→本页非空` | `CayCommentPage.hasMore(page:)` |
| 只有段评列表回传 cursor；本章说/回复只传 page | `CaySourceEngine.paragraphList` / `chapterComments` / `replies` |
| 回复上下文 `comment.id/user/vars`，无 content/replyCount | `CaySourceEngine.replies`（只塞这四个键） |
| `replyTo` 是被回复者用户名 | 字段原样映射到 `DpReply.replyTo` / `DpComment.replyTo` |
| `replyCount` 取总数、下限为 replies.count | `CaySourceParsing.comment` |
| `time` 秒/毫秒/ISO/多格式，无时区 Asia/Shanghai；`timeText` 优先显示 | `CaySourceParsing.parseTime` + 适配器（秒×1000） |
| 未知字段平铺进 `vars` | `CaySourceParsing.comment` + `applyDeclarative` |
| emoji：pattern 第 1 捕获组，image 优先于 map | `CayEmojiSpec` → `DpEmojiConfig`（`{{id}}`→`{n}`）→ `DpEmojiText.convert` |
| `authorNoteComments` 可用 `paragraphId=-10` | 由书源 URL 模板自己写；引擎只透传 page |
| 关闭的互动不请求、单项失败留空 | `interactions` 的并行 helper 与 `try?` |
| `parallel` 四组并发但整章一次交付 | `interactions` 的 `async let` 分支 |
| 正文先到 / 互动后到 | `CaySourceEngine.content` 与 `interactions` 分离；`contentWithInteractions` 合并版；胖虎 `ReaderView` 本身已有段评后到重排管线 |

## 4. 怎么验证

```bash
# 纯逻辑自测（Linux 可跑，需要 swift 工具链）
tools/cay-selftest/run.sh
```

自测覆盖（47 项）：`.cay` 解码（10 类断言）、模板与过滤器链、JSONPath 6 种写法、CSS 选择与取值/自动补全、
`||`/`&&`/replace/join/prefix/模板规则、时间解析 4 类、分页判定 4 条规则、列表 outerHtml 口径，
以及 `CayCommentPager` 的 12 项行为（首屏、cursor 回传/不回传、去重续页、空页续跳、重复页停止、失败不推进与重试）。
iOS 侧完整编译需要 macOS + Xcode（本机为 Linux，无法构建 UIKit/JavaScriptCore 目标）；
导入模块已用 `swift-frontend -parse` 全部通过，纯 Foundation 组与适配器已用等价模型桩做过类型检查。

真机验收步骤：

1. 我的 → Cay 书源 → 粘贴/选择 `tools/cay-selftest/fixtures/comments-demo.cay` 同结构的真实书源。
2. 搜索 → 点书进入 **CayReaderView**（孤岛 UI）：目录、正文、上下章、章末本章说/作者说。
3. 正文段落出现段评气泡（`paragraphCounts`）→ 点开孤岛面板翻页（`paragraphList`，看 cursor/page 行为）。
4. 面板内下滑关闭（`commentSwipeClose`）、切换半屏/全屏（`paragraphPanelSize` 等）。
5. 本章说（`chapter`）分页、作者说（`authorNote`）与作者说评论（`authorNoteComments`）。
6. 楼中楼（`replies`）：父评论 `replyCount>0` 才出现入口，内联条数 + 查看全部 + 加载更多，`replyTo` 显示用户名。
7. 热评（`hot`）按段出现在正文下，设置里切 `hotStyle`（玻璃/卡片/引用线/隐藏）。

## 5. 未移植 / 后续可做

- `cay.module.*` / `cay.app.*` / `cay.shelf.*` / `cay.webview.open` / `cay.provider.*`：模块与布局提供器宿主 API 尚未进 JS 宿主（当前返回 `未实现的宿主 API` 错误）。
- 书源 `login` 动作与 `options` 表单：状态已在引擎里（`loginValues/optionValues/sourceKey`，会注入 ctx 并持久化），但还没有对应的表单 UI。
- `exploreItems` / `explore` 入口 UI：引擎有 `explore(entry:page:)`，未接书源探索页。
- `extraToc` 插入顺序、`paginated` 目录的完整翻页验收：逻辑有，未真机验证。
- `timerJs`（书架同步）、`callBackJs`、音频/视频/弹幕字段：引擎解析并透传了 `audio/video/danmaku` 字段，播放器未接。
- 完整 `@js:` 里的异步网络：`@js:` 走同步 JS（与孤岛一致：`@js:` 不能顶层 await，需要联网请用 `call/parse`）。
- GCM AES：`cay.crypto` 的 GCM 返回错误（CBC/ECB 可用）。
- 翻页模式（孤岛 `PageMode` 的 fold/curl/cover/slide/vertical/fade/ripple/none）：当前孤岛 UI 只落地了滚动阅读；`CayPageMode.paged` 枚举保留，阅读页暂按滚动渲染。
- 孤岛的自定义 CSS 文本槽（`hotCSS`/`chapterCSS`/`commentCSS`/`replyCSS`）：字段与设置项结构保留，未接 CSS 引擎（样式由孤岛字段：字号/头像/称号/行数/样式枚举驱动）。
- 孤岛段评气泡/热评模板的图片与 SVG 素材（`bubble.image`、`hotTemplates`/`hotTemplateId`）：未做素材渲染。
