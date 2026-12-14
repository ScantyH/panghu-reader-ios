import CryptoKit
import Foundation
import SwiftUI
import UIKit

enum MCPToolError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

/// app_search 的结果，供 app_open 按 bookUrl 打开阅读器。
struct MCPBookRef {
    var book: Book?
    var localBook: OfflineSearchBook?
    var bookUrl: String
    var name: String
}

/// 一个工具调用的结果：tools/call 的 result 字典。
struct MCPToolResult {
    var content: [[String: Any]]
    var isError: Bool

    var json: [String: Any] { ["content": content, "isError": isError] }

    /// 业务 JSON 放进 text 块（模板同款：调用方再解析一次 text）。
    static func text(_ json: [String: Any]) -> MCPToolResult {
        let ok = json["ok"] as? Bool ?? false
        return MCPToolResult(content: [["type": "text", "text": MCPTools.businessJSON(json)]], isError: !ok)
    }

    static func image(pngBase64: String, text: String) -> MCPToolResult {
        MCPToolResult(content: [
            ["type": "image", "data": pngBase64, "mimeType": "image/png"],
            ["type": "text", "text": text],
        ], isError: false)
    }
}

/// 布尔开关：显示 key、UserDefaults key、名称、默认值。
private struct MCPBoolSwitch {
    let key: String
    let defaultsKey: String
    let name: String
    let defaultValue: Bool
    var group: String = "reader"
    var scope: String = "app"
}

/// MCP 工具层（1.9.105，第 21 条，做了 16 个；1.9.108 补齐剩下 6 个，共 22 个）。
/// 五期起 modules_get / modules_put 默认读写真书源模块（.cay，只挂本地书源）；
/// kind=replaceRules / rssSources 保留旧映射兼容。theme_test_css 映射成主题预览。
@MainActor
enum MCPTools {
    // MARK: - 注册表

    struct Definition {
        let name: String
        let description: String
        let inputSchema: [String: Any]

        var json: [String: Any] {
            ["name": name, "description": description, "inputSchema": inputSchema]
        }
    }

    static let definitions: [Definition] = [
        Definition(name: "app_search", description: "搜书：后端模式走 SSE 多源搜索，本地模式走规则源快速通道。结果会记下来，供 app_open 用 bookUrl 打开。",
                   inputSchema: ["type": "object",
                                 "properties": ["query": ["type": "string", "description": "搜索关键词"],
                                                "sourceId": ["type": "string", "description": "只搜这一个书源（书源地址）"],
                                                "limit": ["type": "integer", "description": "最多返回几条，默认 50，最大 100"]],
                                 "required": ["query"]]),
        Definition(name: "app_open", description: "打开指定页面。page：shelf / explore / stats / me / settings / read / search / sources / audio / video / bookmarks / cache / backup / css / modules / layout。read 传 bookUrl 打开那本书，不传打开继续阅读的书；chapterIndex 从 0 开始。mcp 无对应页会明确报错。",
                   inputSchema: ["type": "object",
                                 "properties": ["page": ["type": "string", "description": "页面名"],
                                                "bookUrl": ["type": "string", "description": "要打开的书（app_search 返回的 bookUrl）"],
                                                "chapterIndex": ["type": "integer", "description": "指定章节，从 0 开始"]],
                                 "required": ["page"]]),
        Definition(name: "app_state", description: "读取当前状态：后端/本地模式、选中 Tab、MCP 状态、版本。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "app_switches", description: "列出可控制的布尔开关（约 35 个真实开关 + 主题/热评模板作用域开关）。group 过滤：appearance/reader/menu/bubble/seamless/keepRead/comment/search/tts/video；scope 过滤：app/readingTheme/appTheme/hotTemplate/tab/source（tab/source 无存储，标 unsupported）。",
                   inputSchema: ["type": "object",
                                 "properties": ["group": ["type": "string", "description": "按组过滤"],
                                                "scope": ["type": "string", "description": "按作用域过滤"]]]),
        Definition(name: "app_set_switch", description: "按 key 设置一个布尔开关。scope 可选 app（默认）/ readingTheme / appTheme / hotTemplate；tab/source 作用域无存储会明确报错。听书开关下次开始听书时生效。",
                   inputSchema: ["type": "object",
                                 "properties": ["key": ["type": "string", "description": "开关 key（先调 app_switches 看实际 key）"],
                                                "enabled": ["type": "boolean", "description": "true 开 / false 关"],
                                                "scope": ["type": "string", "description": "app / readingTheme / appTheme / hotTemplate"]],
                                 "required": ["key", "enabled"]]),
        Definition(name: "app_set_option", description: "设置枚举/数值选项：翻页方式 reader.turnMode（curl/slide/cover/fold/vertical/ripple/fade/scroll/none）、进度显示 reader.menu.progressMode（book/chapter/hidden）、加载动画 reader.loadingStyle（pulse/none）、加载大小 reader.loadingSize（0.5–2）、加载速度 reader.loadingSpeed（0.25–3）。",
                   inputSchema: ["type": "object",
                                 "properties": ["key": ["type": "string"], "value": ["type": ["string", "number"], "description": "选项值"]],
                                 "required": ["key", "value"]]),
        Definition(name: "theme_list", description: "列出主题：19 套成品 + 我的主题。kind=reader（默认，当前阅读主题）/ app（当前应用主题）。",
                   inputSchema: ["type": "object",
                                 "properties": ["kind": ["type": "string", "description": "reader / app"]]]),
        Definition(name: "theme_get", description: "读取主题：六色 + 15 区域日/夜 CSS + bound/separateNight/mode/revision。传 id 读指定主题，kind=app 读应用主题，不传读当前阅读主题。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "主题 id（成品 rawValue 或 custom:<id>）"],
                                                "kind": ["type": "string", "description": "reader / app"]]]),
        Definition(name: "theme_update", description: "Merge Patch 改主题：colors / css / nightCSS（区域→CSS，null 清空该区域）/ separateNight / bound / isDark / name，只改传了的字段。dryRun 只校验；revision 防覆盖（先 theme_get 拿）；未知字段/区域报错；CSS 解析校验。旧 {colors} 兼容。改内置自动复制带 overlay。kind=app 改应用主题。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "主题 id，不传改当前主题"],
                                                "kind": ["type": "string", "description": "reader / app"],
                                                "colors": ["type": "object", "description": "颜色 key：background / text / title / hotCard / bubble / footer"],
                                                "css": ["type": "object", "description": "日间 CSS：区域名→CSS 文本或 null 清空"],
                                                "nightCSS": ["type": "object", "description": "夜间 CSS：区域名→CSS 文本或 null 清空"],
                                                "separateNight": ["type": "boolean"],
                                                "bound": ["type": "boolean", "description": "绑定应用与阅读主题"],
                                                "isDark": ["type": "boolean"],
                                                "name": ["type": "string"],
                                                "dryRun": ["type": "boolean"],
                                                "revision": ["type": "string", "description": "theme_get 返回的 revision"]]]),
        Definition(name: "theme_select", description: "切换主题：传成品 rawValue 或 custom:<id>。kind=app 切应用主题；主题开了 bound 时另一边同步。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "主题 id"],
                                                "kind": ["type": "string", "description": "reader / app"]],
                                 "required": ["id"]]),
        Definition(name: "theme_set_mode", description: "设置日夜模式：day / night / system，映射 app.appearance + app.nightModeForReader。",
                   inputSchema: ["type": "object",
                                 "properties": ["mode": ["type": "string", "description": "day / night / system"]],
                                 "required": ["mode"]]),
        Definition(name: "cay_guide", description: "读取指南：topic=css / source / modules / workflow（与 resources/read panghu://docs/<topic> 同一份，按胖虎实际能力写）。",
                   inputSchema: ["type": "object",
                                 "properties": ["topic": ["type": "string", "description": "css / source / modules / workflow"]],
                                 "required": ["topic"]]),
        Definition(name: "source_list", description: "列出书源：id（书源地址）、名称、分组、是否启用、类型。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "source_get", description: "读取一个书源的完整定义，含 revision（source_put 保存时带回防覆盖）。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "书源地址"]],
                                 "required": ["id"]]),
        Definition(name: "source_put", description: "写书源：传 {id, enabled} 开关书源；传 {source, revision} 保存完整定义（revision 防覆盖，先 source_get 拿；dryRun 只校验）。后端直接保存，本地按导入处理为新书源（不覆盖已有，note 如实说明）。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "书源地址"],
                                                "enabled": ["type": "boolean", "description": "启用/停用"],
                                                "source": ["type": "object", "description": "完整书源定义 JSON"],
                                                "revision": ["type": "string", "description": "source_get 返回的 revision"],
                                                "dryRun": ["type": "boolean", "description": "true 只校验不保存"]]]),
        Definition(name: "asset_put", description: "上传素材：base64 或 data: 地址，≤5 MiB，原字节保存，返回 url(asset:名称)。useAs 传 readerBackground 时同时设为阅读背景。",
                   inputSchema: ["type": "object",
                                 "properties": ["name": ["type": "string", "description": "含扩展名的文件名"],
                                                "data": ["type": "string", "description": "base64 或 data: 地址"],
                                                "useAs": ["type": "string", "description": "readerBackground 表示同时设为阅读背景"]],
                                 "required": ["name", "data"]]),
        Definition(name: "app_screenshot", description: "返回当前前台界面的 PNG 截图，供检查真实渲染。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "mcp_help", description: "读取胖虎阅读 MCP 调试指南（与 resources/read panghu://docs/mcp 同一份）。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "shelf_list", description: "列出书架上的书（书名、作者、进度、分组、最新更新），含可直接打开的完整书籍对象。offset/limit 分页，默认 50 条、最大 200 条。",
                   inputSchema: ["type": "object",
                                 "properties": ["offset": ["type": "integer", "description": "从第几条开始，默认 0"],
                                                "limit": ["type": "integer", "description": "最多返回几条，默认 50，最大 200"]]]),
        Definition(name: "source_test", description: "测试书源：search / detail / toc / content / explore / exploreItems / paragraphCounts / hotComments / chapterComments / authorNote / paragraphComments。id 用已安装书源地址，source 传草稿 JSON（二选一；草稿评论项 unsupported）。book 传书籍对象；content/评论再传 chapter（从 0 开始），paragraphComments 再传 paragraph。timeout 默认 60 秒、最大 300 秒。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "已安装书源的地址"],
                                                "source": ["type": "object", "description": "未保存的书源草稿 JSON"],
                                                "operation": ["type": "string", "description": "search / detail / toc / content / explore / exploreItems / paragraphCounts / hotComments / chapterComments / authorNote / paragraphComments"],
                                                "paragraph": ["type": "integer", "description": "段号（paragraphComments 用，-1 为标题段）"],
                                                "key": ["type": "string", "description": "搜索关键词（search 用）"],
                                                "page": ["type": "integer", "description": "页码，默认 1"],
                                                "book": ["type": "object", "description": "书籍对象（detail / toc / content 用）"],
                                                "chapter": ["type": "integer", "description": "章节下标，从 0 开始（content 用）"],
                                                "entry": ["type": "string", "description": "探索分类地址（explore 用，不传用第一个分类）"],
                                                "limit": ["type": "integer", "description": "最多返回几条，默认 50，最大 200"],
                                                "timeout": ["type": "integer", "description": "超时秒数，默认 60，最大 300"]],
                                 "required": ["operation"]]),
        Definition(name: "modules_get", description: "读模块列表：默认（不传 kind 或 kind=modules）读真书源模块（.cay，只挂本地书源，含 id/title/sourceId/enabled/icon/script/transforms/detailSections/pages/actions/revision）；kind=replaceRules 读替换规则、kind=rssSources 读 RSS 订阅源（旧兼容）。返回完整列表 + revision，保存时要带回 revision。",
                   inputSchema: ["type": "object",
                                 "properties": ["kind": ["type": "string", "description": "modules（默认，真模块）/ replaceRules / rssSources"]]]),
        Definition(name: "modules_put", description: "保存模块列表：传完整数组（[] 表示清空）。默认保存真书源模块：每条要 id（不含 /、同源唯一）/ title，sourceId 可选限定本地书源，enabled 默认 true，script 是函数定义，transforms/detailSections/pages/actions 引用 script 函数。kind=replaceRules 保存替换规则（name/pattern/replacement/isRegex），kind=rssSources 保存 RSS（url/name/group）。先调 modules_get 拿 revision 再保存，revision 过期会拒绝；dryRun 只校验不保存。",
                   inputSchema: ["type": "object",
                                 "properties": ["kind": ["type": "string", "description": "modules（默认，真模块）/ replaceRules / rssSources"],
                                                "modules": ["type": "array", "description": "完整列表"],
                                                "revision": ["type": "string", "description": "modules_get 返回的 revision"],
                                                "dryRun": ["type": "boolean", "description": "true 只校验不保存"]],
                                 "required": ["modules"]]),
        Definition(name: "theme_test_css", description: "主题预览测试：colors 和/或 css（区域→CSS）+ variables（ctx 数据）临时生成主题并应用，引擎展开各区域求值、警告随截图返回，随后恢复原主题、删临时主题。先 app_open 打开目标页再测。",
                   inputSchema: ["type": "object",
                                 "properties": ["colors": ["type": "object", "description": "要预览的颜色，#RRGGBB"],
                                                "css": ["type": "object", "description": "区域名→CSS 文本"],
                                                "variables": ["type": "object", "description": "求值 ctx 数据（如 count/text/mode）"]]]),
        Definition(name: "theme_copy", description: "复制一个主题成可编辑的“我的主题”（带 CSS overlay），返回新主题。kind=app 时复制后切为应用主题。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "要复制的主题 id"],
                                                "kind": ["type": "string", "description": "reader / app"]],
                                 "required": ["id"]]),
    ]

    static func isKnownTool(_ name: String) -> Bool {
        definitions.contains { $0.name == name }
    }

    nonisolated static func businessJSON(_ json: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    // MARK: - 调试指南（resources/read 与 mcp_help 共用）

    static let guideText = """
    # 胖虎阅读 MCP 调试指南

    胖虎阅读内置 MCP 服务（局域网 HTTP，Streamable HTTP，无会话 JSON 响应），共 24 个工具。

    ## 连接
    - 入口：App「我的」→「服务器」→「AI 在线调试」，打开「允许 AI 连接」。
    - 地址：http://<本机局域网 IP>:8765/mcp，请求头 Authorization: Bearer <令牌>。
    - 令牌每次开启重新生成，关闭即失效；只在局域网监听；保持 App 前台。

    ## 协议
    - JSON-RPC 2.0 over HTTP POST /mcp；支持 2025-11-25 / 2025-06-18 / 2025-03-26。
    - 工具结果在 result.content 里 type:"text" 的 text 字符串中，是业务 JSON（再解析一次）；app_screenshot / theme_test_css 返回 PNG 图片块。
    - 工具串行执行；initialize / tools/list / ping / resources 不受影响。
    - resources/list + resources/read：panghu://docs/{mcp,css,source,modules,workflow}，cay_guide 同内容。

    ## 工具
    - app_search {query, sourceId?, limit?}：搜书，结果记下供 app_open 按 bookUrl 打开。
    - app_open {page, bookUrl?, chapterIndex?}：shelf/explore/stats/me/settings/read/search/sources/audio/video/bookmarks/cache/backup/css/modules/layout；mcp 明确报错。read 不传 bookUrl 打开继续阅读的书。
    - app_state {}：模式、Tab、themeMode、readerTheme、appTheme、工具数、版本、MCP 状态。
    - app_switches {group?, scope?} / app_set_switch {key, enabled, scope?}：约 35 个真实开关按组 appearance/reader/menu/bubble/seamless/keepRead/comment/search/tts/video；作用域 app/readingTheme/appTheme/hotTemplate 真读写，tab/source 无存储标 unsupported。
    - app_set_option {key, value}：翻页方式、进度显示、加载动画（pulse/none、大小、速度）。
    - theme_list {kind?} / theme_get {id?, kind?} / theme_select {id, kind?} / theme_copy {id, kind?}：kind=reader（默认）/app；绑定 bound 开时切换同步另一边；copy 带 CSS overlay。
    - theme_update {id?, kind?, colors?, css?, nightCSS?, separateNight?, bound?, isDark?, name?, dryRun?, revision?}：Merge Patch，只改传了的字段，css 区域 null 清空；先 theme_get 拿 revision 防覆盖；未知字段/区域报错；改内置自动复制。
    - theme_set_mode {mode}：day/night/system ↔ app.appearance + app.nightModeForReader。
    - theme_test_css {colors?, css?, variables?}：临时主题预览截图，引擎展开各区域求值、警告随截图返回，用后清理。
    - source_list {} / source_get {id}（含 revision）/ source_put {id, enabled} 或 {source, revision, dryRun?}：本地完整定义按导入处理、不覆盖已有。
    - source_test {id 或 source, operation, key?, page?, book?, chapter?, paragraph?, entry?, limit?, timeout?}：search/detail/toc/content/explore/exploreItems/paragraphCounts/hotComments/chapterComments/authorNote/paragraphComments。评论经真实通道；chapterComments/authorNote 通道未实现明确 unsupported；草稿评论项 unsupported。返回 {ok, result, trace}。
    - modules_get {kind?} / modules_put {kind?, modules, revision, dryRun?}：默认真书源模块（只挂本地书源）；kind=replaceRules/rssSources 旧兼容。
    - asset_put {name, data, useAs?}：上传素材返回 url(asset:名称)，同名改名带 renamed 标记；useAs=readerBackground 同时设阅读背景。
    - shelf_list {offset?, limit?}：书架书籍含完整对象。
    - cay_guide {topic}：css/source/modules/workflow 指南。
    - app_screenshot {} / mcp_help {}：截图 / 本指南。

    ## 不支持的操作
    - 没有任意点击、滑动、输入、读控件树、增删书架、发评论、登录、控制播放；WebView 书源不支持 source_test。
    """

    /// cay_guide / resources 共用的四份指南（按胖虎实际能力写，
    /// 不冒充孤岛未实现面）。
    static let guideTexts: [String: String] = [
        "mcp": guideText,
        "css": """
        # 胖虎阅读 CSS 指南

        CSS 是叠加层：19 成品主题/精选背景/自定义六色作底座，空 CSS = 现有行为；解析/脚本/联网失败只忽略该条回退底座，不白屏。
        区域（15）：content 正文 / title 标题 / hot 热评 / chapter 本章说 / shelf 书架 / detail 详情 / explore 发现 / menu 菜单 / header 顶栏 / footer 底栏 / comment 评论 / replies 楼中楼 / player 播放卡片 / audio 有声书页 / tts 听书页。
        阅读区（content/title/hot/chapter/comment/replies/menu/header/footer/tts）读 reader.theme，应用区（shelf/detail/explore/player/audio）读 app.theme；指定边该区域为空回退另一边。
        每区域日间 CSS + 独立夜间 CSS（separateNight 开时夜间用夜间份），@dark/@light 块在同一份里分日夜。
        选择器：裸声明/body/*/p/h1/.card/.main 为整体；.部分类名（如 .header/.capsule/.menu/.title）；后代祖先只能是整体；:not/:is/:where、:first-child/:nth-child 等、属性条件 [count>=100]/[mode=search]、:dark/:light、:js(表达式)/:regex(名,/正则/)/:if(条件)。
        值：var(--x,兜底)、calc/min/max/clamp、env(safe-area-inset-*)、attr(名,兜底)、{{数据}} 模板、js(表达式)、http()/httpJSON()（首次空、后台到数重绘）、url(asset:名称)/url(data:...)/url(https:...)。
        @media/@supports/@container/@layer/@if/@else、@js{} 脚本块（沙箱、限时、失败回退）。
        正文/标题：::match(/正则/) 片段高亮、::before/::after content 文字/图片、content 替换、-cay-bubble/-cay-bubble-text 按段换气泡。
        区域消费属性：background 纯色/glass/url 图、color、font-size/family/weight/style、border-radius（含 capsule/50%）、border、padding/margin、opacity、transform scale/rotate/translate、filter blur/brightness/contrast/saturate/grayscale、width/height/min/max、line-clamp、text-align、letter-spacing、line-height、box-shadow、z-index、pointer-events、order（layoutPriority 近似）、display:none 移除、visibility:hidden 透明；长尾 -cay-shape/-cay-glass-variant/-cay-glass-tint/-cay-background-opacity/background-glass/capsule。
        未消费（写了忽略并警告）：flex/grid/position/float 布局、animation/transition、:hover、filter 的 drop-shadow/hue-rotate/invert/sepia、box-shadow inset/spread、单边不等宽 border（取最大边）、background-repeat 平铺、区域 content 文字替换（标签类除外）。
        改法：theme_get 拿 css+revision → theme_update Merge Patch（区域 null 清空）→ theme_test_css 预览 → app_open + app_screenshot 验真实效果。主题包导出带 CSS+素材+字体+背景原图。
        """,
        "source": """
        # 胖虎阅读书源指南

        两种模式：后端模式书源在服务器（/reader3 契约），本地模式书源在本机（规则源 + WebView 源）。
        source_list 列源；source_get {id} 读完整定义含 revision；source_put {id, enabled} 开关，{source, revision, dryRun?} 保存完整定义——后端直接保存，本地按导入处理为新书源、不覆盖已有（返回 note 如实说明），revision 过期拒绝防覆盖。
        source_test：id 用已安装源、source 传草稿（二选一，草稿不安装不写回、本地规则引擎测，草稿评论项 unsupported）。
        operation：search/detail/toc/content/explore/exploreItems 走书源真实通道；paragraphCounts/hotComments/paragraphComments 经 ReaderDataProvider 真实通道（后端批量热评、本地面板解析，本地 hot 无批量逐段直拉前 20 段并列失败段）；chapterComments/authorNote 数据通道未实现，明确 unsupported 不造假。
        评论字段：id/user/avatar/content/likes/replyCount/isAuthor/replyTo/time/timeText/location/badge/images/audio；段评数含 paragraph/count/hot/key。
        timeout 默认 60 最大 300，返回带 trace。WebView 书源不支持 source_test，请在 App 内验证。
        书源模块（transforms/详情板块/pages/actions）只挂本地书源，见 modules 指南。
        """,
        "modules": """
        # 胖虎阅读书源模块指南

        modules_get / modules_put 默认读写真书源模块（.cay 口径，只挂本地书源）：每条 id（不含 /、同源唯一）/title 必填，sourceId 可选限定本地书源，enabled 默认 true，script 是函数定义，transforms 后处理 detail/content/toc/search/explore，detailSections 详情板块，pages 自定义页面，actions 动作按钮。
        先 modules_get 拿 revision 再 modules_put 传完整数组（[] 清空），revision 过期拒绝；dryRun 只校验。
        kind=replaceRules 读替换规则（name/pattern/replacement/isRegex），kind=rssSources 读 RSS 订阅源（url/name/group），旧兼容保留。
        模块脚本在沙箱跑，失败回退原数据不白屏；后端模式书源不挂模块。
        app_open {page:"modules"} 打开模块管理页。
        """,
        "workflow": """
        # 胖虎阅读 AI 调试工作流

        1. app_state 看模式/主题/日夜；mcp_help 或 cay_guide 读指南。
        2. 改主题：theme_get 拿六色+15 区域 CSS+revision → theme_update Merge Patch（dryRun 先校验）→ theme_test_css 预览 → app_open 打开目标页 + app_screenshot 验真实效果。日夜用 theme_set_mode。
        3. 改开关：app_switches 按 group/scope 过滤看真实 key → app_set_switch 设置；tab/source 作用域无存储不要硬写。
        4. 测书源：source_list → source_test（草稿先测再 source_put 保存，带 revision）；评论项用 paragraphCounts/hotComments/paragraphComments，chapterComments/authorNote 未实现会明确 unsupported。
        5. 素材：asset_put 上传后在 CSS 里 url(asset:名称) 引用，同名改名看 renamed。
        6. 模块：modules_get 拿 revision → 改 → modules_put（dryRun 先行）。
        7. 每步改完用 app_open + app_screenshot 回看，不凭返回 ok 就断言视觉正确。
        """,
    ]

    // MARK: - 分发

    static func call(name: String, arguments: [String: Any], server: MCPServer) async throws -> MCPToolResult {
        switch name {
        case "app_search": return .text(try await search(arguments: arguments, server: server))
        case "app_open": return .text(try await open(arguments: arguments, server: server))
        case "app_state": return .text(state(server: server))
        case "app_switches": return .text(try switches(arguments: arguments))
        case "app_set_switch": return .text(try setSwitch(arguments: arguments))
        case "app_set_option": return .text(try setOption(arguments: arguments))
        case "theme_list": return .text(try themeList(arguments: arguments))
        case "theme_get": return .text(try themeGet(arguments: arguments))
        case "theme_update": return .text(try updateTheme(arguments: arguments))
        case "theme_select": return .text(try selectTheme(arguments: arguments))
        case "source_list": return .text(try await sourceList(server: server))
        case "source_get": return .text(try await sourceGet(arguments: arguments, server: server))
        case "source_put": return .text(try await sourcePut(arguments: arguments, server: server))
        case "asset_put": return .text(try putAsset(arguments: arguments))
        case "app_screenshot": return try screenshot()
        case "mcp_help": return .text(["ok": true, "text": guideText])
        case "shelf_list": return .text(try await shelfList(arguments: arguments, server: server))
        case "source_test": return .text(try await testSource(arguments: arguments, server: server))
        case "modules_get": return .text(try await modulesGet(arguments: arguments, server: server))
        case "modules_put": return .text(try await modulesPut(arguments: arguments, server: server))
        case "theme_test_css": return try await testThemeCSS(arguments: arguments)
        case "theme_copy": return .text(try copyTheme(arguments: arguments))
        case "theme_set_mode": return .text(try setThemeMode(arguments: arguments))
        case "cay_guide": return .text(try cayGuide(arguments: arguments))
        default: throw MCPToolError.message("没有这个工具：\(name)")
        }
    }

    // MARK: - 参数

    private static func requiredString(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = arguments[key] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPToolError.message("缺少参数：\(key)")
        }
        return value
    }

    private static func optionalInt(_ arguments: [String: Any], _ key: String, default defaultValue: Int) -> Int {
        if let number = arguments[key] as? NSNumber { return number.intValue }
        return defaultValue
    }

    // MARK: - 搜书

    private static func search(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let query = try requiredString(arguments, "query")
        let sourceId = (arguments["sourceId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let limit = min(100, max(1, optionalInt(arguments, "limit", default: 50)))
        if let session = server.session, !session.localMode {
            return try await searchBackend(query: query, sourceId: sourceId, limit: limit, server: server)
        }
        if server.session?.localMode == true {
            return await searchLocal(query: query, sourceId: sourceId, limit: limit, server: server)
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    /// 后端模式：SSE 多源搜索，收齐或 60 秒截止。
    private static func searchBackend(query: String, sourceId: String?, limit: Int, server: MCPServer) async throws -> [String: Any] {
        guard let session = server.session, let client = session.client else {
            throw MCPToolError.message("未登录后端，无法搜书")
        }
        let rows = try await client.sourceList()
        var urls = rows.filter(\.enabled).map(\.bookSourceUrl)
        if let sourceId {
            guard rows.contains(where: { $0.bookSourceUrl == sourceId }) else {
                throw MCPToolError.message("没有这个书源：\(sourceId)")
            }
            urls = [sourceId]
        }
        guard !urls.isEmpty else {
            throw MCPToolError.message("没有可用的书源（都已停用或列表为空）")
        }
        let (page, totalUnique, sourceErrors, timedOut) = try await runSearchStream(
            query: query, urls: urls, limit: limit, timeoutSeconds: 60, server: server)
        server.lastSearchBooks = page.map {
            MCPBookRef(book: $0.asBook, localBook: nil, bookUrl: $0.bookUrl, name: $0.name)
        }
        return ["ok": true, "mode": "backend",
                "books": page.map { searchHitJSON($0) },
                "total": page.count, "truncated": totalUnique > limit,
                "timedOut": timedOut, "sourceErrors": sourceErrors]
    }

    /// SSE 搜索收集器（app_search 与 source_test search 共用）：收齐或超时截止，
    /// 去重后截断到 limit。返回（当前页命中、去重后总数、源错误、是否超时）。
    private static func runSearchStream(query: String, urls: [String], limit: Int, timeoutSeconds: TimeInterval, server: MCPServer) async throws -> (hits: [SearchHit], totalUnique: Int, sourceErrors: [String], timedOut: Bool) {
        guard let session = server.session, let client = session.client else {
            throw MCPToolError.message("未登录后端，无法搜书")
        }
        guard !urls.isEmpty else {
            throw MCPToolError.message("没有可用的书源（都已停用或列表为空）")
        }
        let stream = SearchStream()
        var collected: [SearchHit] = []
        var sourceErrors: [String] = []
        var finished = false
        defer { stream.stop() }
        stream.start(
            baseURL: client.baseURL, token: client.token, key: query,
            bundle: nil, sourceUrls: urls, concurrency: 6,
            onBooks: { books in collected.append(contentsOf: books) },
            onEnd: { finished = true },
            onSourceError: { message in sourceErrors.append(message) },
            onError: { message in sourceErrors.append(message); finished = true }
        )
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !finished, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        // 去重（同一书源同一地址只留一条），截断到 limit。
        var seen = Set<String>()
        let unique = collected.filter { seen.insert("\($0.origin)::\($0.bookUrl)").inserted }
        return (Array(unique.prefix(limit)), unique.count, sourceErrors, !finished)
    }

    /// 本地模式：规则源快速通道（只支持 JSON API 类书源，其余返回空）。
    /// 1.9.108：多源并发跑（最多 6 个源），45 秒总预算；够 limit 条就提前收工。
    private static func searchLocal(query: String, sourceId: String?, limit: Int, server: MCPServer) async -> [String: Any] {
        var sources = OfflineSourceStore.shared.enabledSources
        if let sourceId {
            sources = sources.filter { $0.bookSourceUrl == sourceId }
        }
        guard !sources.isEmpty else {
            return ["ok": false, "error": sourceId == nil ? "本地没有可用的书源" : "本地没有这个书源：\(sourceId!)"]
        }
        enum Outcome { case books([OfflineSearchBook]), unsupported, timeout }
        let deadline = Date().addingTimeInterval(45)
        let collected = await withTaskGroup(of: Outcome.self) { group in
            for source in sources.prefix(6) {
                group.addTask {
                    guard let found = await NativeRuleSearch.search(source: source, keyword: query) else {
                        return .unsupported
                    }
                    return .books(found)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                return .timeout
            }
            var collected: [OfflineSearchBook] = []
            var timedOut = false
            for await outcome in group {
                switch outcome {
                case .books(let found):
                    collected.append(contentsOf: found)
                case .unsupported:
                    break
                case .timeout:
                    timedOut = true
                }
                if collected.count >= limit || timedOut || Date() > deadline {
                    group.cancelAll()
                    break
                }
            }
            return collected
        }
        var seen = Set<String>()
        let unique = collected.filter { seen.insert("\($0.sourceID)::\($0.bookUrl)").inserted }
        let page = Array(unique.prefix(limit))
        server.lastSearchBooks = page.map {
            MCPBookRef(book: nil, localBook: $0, bookUrl: $0.bookUrl, name: $0.name)
        }
        return ["ok": true, "mode": "local",
                "books": page.map { offlineBookJSON($0) },
                "total": page.count, "truncated": unique.count > limit]
    }

    private static func searchHitJSON(_ hit: SearchHit) -> [String: Any] {
        ["bookUrl": hit.bookUrl, "name": hit.name, "author": hit.author, "kind": hit.kind,
         "coverUrl": hit.coverUrl, "origin": hit.origin, "originName": hit.originName,
         "intro": hit.intro, "totalChapterNum": hit.totalChapterNum]
    }

    private static func offlineBookJSON(_ book: OfflineSearchBook) -> [String: Any] {
        ["bookUrl": book.bookUrl, "name": book.name, "author": book.author, "kind": book.kind,
         "coverUrl": book.coverUrl, "origin": book.sourceID, "originName": book.sourceName,
         "intro": book.intro, "mediaType": book.mediaType, "sourceId": book.sourceID]
    }

    // MARK: - 书架

    /// 书架上的书：完整书籍对象，可直接传给 app_open。offset/limit 分页。
    private static func shelfList(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let offset = max(0, optionalInt(arguments, "offset", default: 0))
        let limit = min(200, max(1, optionalInt(arguments, "limit", default: 50)))
        let books: [Book]
        var groupNames: [Int: String] = [:]
        let mode: String
        if let session = server.session, !session.localMode, let client = session.client {
            books = try await client.bookshelf()
            groupNames = Dictionary(uniqueKeysWithValues: try await client.groups().map { ($0.groupId, $0.groupName) })
            mode = "backend"
        } else if server.session?.localMode == true {
            let snapshot = ShelfBridge.snapshot()
            books = snapshot.books
            groupNames = Dictionary(uniqueKeysWithValues: snapshot.groups.map { ($0.groupId, $0.groupName) })
            mode = "local"
        } else {
            throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
        }
        let total = books.count
        let page = Array(books.dropFirst(min(offset, total)).prefix(limit))
        return ["ok": true, "mode": mode, "total": total, "offset": offset, "limit": limit,
                "hasMore": offset + page.count < total,
                "books": page.map { bookJSON($0, groupName: groupNames[$0.group]) }]
    }

    /// 书架/搜索共用的完整书籍对象。
    private static func bookJSON(_ book: Book, groupName: String? = nil) -> [String: Any] {
        var json: [String: Any] = [
            "bookUrl": book.bookUrl, "name": book.name, "author": book.author, "kind": book.kind,
            "intro": book.intro, "coverUrl": book.coverUrl, "origin": book.origin, "originName": book.originName,
            "tocUrl": book.tocUrl, "group": book.group, "totalChapterNum": book.totalChapterNum,
            "durChapterIndex": book.durChapterIndex, "durChapterTitle": book.durChapterTitle,
            "durChapterPos": book.durChapterPos, "latestChapterTitle": book.latestChapterTitle,
            "hasUpdate": book.hasUpdate, "newChapterCount": book.newChapterCount,
            "progress": book.totalChapterNum > 0 ? Double(book.durChapterIndex) / Double(book.totalChapterNum) : 0,
            "visible": true,
        ]
        if let groupName { json["groupName"] = groupName }
        return json
    }

    // MARK: - 书源测试

    /// 正文预览上限：content 只返回前 2 万字，超了标 truncated，不把整章塞进 MCP。
    private static let contentPreviewLimit = 20_000

    private static func testSource(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let operation = try requiredString(arguments, "operation")
        let operations = ["search", "detail", "toc", "content", "explore",
            "exploreItems", "paragraphCounts", "hotComments",
            "chapterComments", "authorNote", "paragraphComments"]
        guard operations.contains(operation) else {
            throw MCPToolError.message("不支持的操作：\(operation)，可选 \(operations.joined(separator: " / "))")
        }
        let timeout = min(300, max(1, optionalInt(arguments, "timeout", default: 60)))
        let limit = min(200, max(1, optionalInt(arguments, "limit", default: 50)))
        let page = max(1, optionalInt(arguments, "page", default: 1))
        let started = Date()
        var trace: [[String: Any]] = []
        func note(_ step: String, extra: [String: Any] = [:]) {
            var entry: [String: Any] = ["step": step, "ms": Int(Date().timeIntervalSince(started) * 1000)]
            extra.forEach { entry[$0.key] = $0.value }
            trace.append(entry)
        }
        let result = try await runWithTimeout(seconds: TimeInterval(timeout)) {
            try await runSourceTest(operation: operation, arguments: arguments, limit: limit, page: page,
                                    timeout: timeout, server: server, note: note)
        }
        note("done")
        return ["ok": true, "operation": operation, "result": result,
                "trace": trace, "traceTruncated": false]
    }

    private static func runSourceTest(operation: String, arguments: [String: Any], limit: Int, page: Int, timeout: Int, server: MCPServer, note: (String, [String: Any]) -> Void) async throws -> [String: Any] {
        let hasId = (arguments["id"] as? String)?.isEmpty == false
        let hasDraft = arguments["source"] as? [String: Any] != nil
        guard hasId != hasDraft else {
            throw MCPToolError.message("id 与 source 二选一：id 用已安装书源的地址，source 传未保存的草稿 JSON")
        }
        if let draft = arguments["source"] as? [String: Any] {
            if commentOperations.contains(operation) {
                note("unsupported", ["operation": operation, "draft": true])
                return unsupportedCommentResult(
                    operation: operation,
                    reason: "草稿书源没有评论通道（评论靠已安装书源的后端/本地面板），unsupported")
            }
            // 草稿：不安装、不写回，只在本地规则引擎里测。
            let temp = try draftOfflineSource(from: draft)
            note("draft", ["source": temp.bookSourceUrl, "name": temp.name])
            return try await testLocalSource(operation: operation, source: temp, isDraft: true,
                                             arguments: arguments, limit: limit, page: page, note: note)
        }
        let id = try requiredString(arguments, "id")
        if let session = server.session, !session.localMode, let client = session.client {
            note("mode", ["mode": "backend"])
            if commentOperations.contains(operation) {
                let book = try bookFromArgument(arguments, originFallback: id)
                let provider = BackendReaderDataProvider(book: book, client: client)
                return try await testCommentOperation(
                    operation: operation, provider: provider, isLocal: false,
                    arguments: arguments, limit: limit, page: page, note: note)
            }
            return try await testBackendSource(operation: operation, id: id, client: client, server: server,
                                               arguments: arguments, limit: limit, page: page,
                                               timeout: timeout, note: note)
        }
        if server.session?.localMode == true {
            guard let source = OfflineSourceStore.shared.sources.first(where: { $0.bookSourceUrl == id }) else {
                throw MCPToolError.message("本地没有这个书源：\(id)")
            }
            note("mode", ["mode": "local"])
            if commentOperations.contains(operation) {
                let book = try offlineBookFromArgument(arguments, source: source)
                let provider = LocalReaderDataProvider(localBook: book)
                return try await testCommentOperation(
                    operation: operation, provider: provider, isLocal: true,
                    arguments: arguments, limit: limit, page: page, note: note)
            }
            return try await testLocalSource(operation: operation, source: source, isDraft: false,
                                             arguments: arguments, limit: limit, page: page, note: note)
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    private static func testBackendSource(operation: String, id: String, client: APIClient, server: MCPServer, arguments: [String: Any], limit: Int, page: Int, timeout: Int, note: (String, [String: Any]) -> Void) async throws -> [String: Any] {
        // 先确认书源已安装（source_test 不装新源，草稿请走 source 参数）。
        let rows = try await client.sourceList()
        guard rows.contains(where: { $0.bookSourceUrl == id }) else {
            throw MCPToolError.message("后端没有这个书源：\(id)")
        }
        switch operation {
        case "search":
            let key = try requiredString(arguments, "key")
            note("search", ["source": id, "key": key])
            let (hits, totalUnique, sourceErrors, timedOut) = try await runSearchStream(
                query: key, urls: [id], limit: limit, timeoutSeconds: TimeInterval(timeout), server: server)
            note("searched", ["count": hits.count, "timedOut": timedOut])
            return ["items": hits.map { searchHitJSON($0) }, "total": totalUnique, "hasMore": totalUnique > limit,
                    "timedOut": timedOut, "sourceErrors": sourceErrors]
        case "detail":
            let book = try bookFromArgument(arguments)
            note("detail", ["bookUrl": book.bookUrl])
            let info = try await client.bookInfo(url: book.bookUrl, origin: id)
            note("detailDone", [:])
            return ["book": bookJSON(info)]
        case "toc":
            let book = try bookFromArgument(arguments, originFallback: id)
            note("toc", ["bookUrl": book.bookUrl])
            let chapters = try await client.chapters(book: book, timeout: TimeInterval(timeout))
            note("tocDone", ["count": chapters.count])
            return ["total": chapters.count, "hasMore": false,
                    "items": chapters.prefix(limit).map { ["index": $0.index, "title": $0.title, "url": $0.url, "isVolume": $0.isVolume] }]
        case "content":
            let book = try bookFromArgument(arguments, originFallback: id)
            let chapter = max(0, optionalInt(arguments, "chapter", default: 0))
            note("content", ["bookUrl": book.bookUrl, "chapter": chapter])
            let text = try await client.content(book: book, index: chapter, timeout: TimeInterval(timeout))
            note("contentDone", ["length": text.count])
            return ["index": chapter, "content": cappedContent(text), "length": text.count,
                    "truncated": text.count > contentPreviewLimit]
        case "explore", "exploreItems":
            note("explore", ["source": id])
            let kinds = try await client.exploreKinds(bookSourceUrl: id)
            guard !kinds.isEmpty else {
                throw MCPToolError.message("这个书源没有探索分类")
            }
            let entry = (arguments["entry"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? kinds[0].url
            let books = try await client.exploreBooks(bookSourceUrl: id, categoryUrl: entry, page: page)
            note("exploreDone", ["kinds": kinds.count, "books": books.count])
            return ["kinds": kinds.map { ["title": $0.title, "url": $0.url] },
                    "categoryUrl": entry,
                    "items": books.prefix(limit).map { ["name": $0.name, "author": $0.author, "bookUrl": $0.bookUrl, "coverUrl": $0.coverUrl, "intro": $0.intro] },
                    "total": books.count]
        default:
            throw MCPToolError.message("不支持的操作：\(operation)")
        }
    }

    private static func testLocalSource(operation: String, source: OfflineSource, isDraft: Bool, arguments: [String: Any], limit: Int, page: Int, note: (String, [String: Any]) -> Void) async throws -> [String: Any] {
        guard source.isRuleSource else {
            throw MCPToolError.message("WebView 书源不支持 MCP 测试，请在 App 内打开书源页验证")
        }
        let runtime: any OfflineBookRuntime
        var draftRuntime: RuleSourceRuntime?
        if isDraft {
            // 草稿每次新建独立运行器，测完就拆（模板同款：跨调用不保留临时状态）。
            let created = try RuleSourceRuntime(source: source)
            do {
                try await created.prepare()
            } catch {
                created.dispose()
                throw error
            }
            runtime = created
            draftRuntime = created
        } else {
            // 已安装书源复用 App 内已缓存的规则引擎（只读操作，App 自己的批量测试同款）。
            runtime = try await OfflineSourceStore.shared.runtime(for: source)
        }
        defer { draftRuntime?.dispose() }
        switch operation {
        case "search":
            let key = try requiredString(arguments, "key")
            note("search", ["source": source.bookSourceUrl, "key": key, "draft": isDraft])
            if let found = await NativeRuleSearch.search(source: source, keyword: key) {
                note("searched", ["count": found.count, "via": "fastPath"])
                return ["items": Array(found.prefix(limit)).map { offlineBookJSON($0) },
                        "total": found.count, "hasMore": found.count > limit]
            }
            let value = try await runtime.search(key, page: page)
            let books = OfflineSourceStore.mapResults(value).compactMap { offlineBookFromRuntimeObject($0, source: source) }
            note("searched", ["count": books.count, "via": "ruleEngine"])
            return ["items": Array(books.prefix(limit)).map { offlineBookJSON($0) },
                    "total": books.count, "hasMore": books.count > limit]
        case "detail":
            let book = try offlineBookFromArgument(arguments, source: source)
            note("detail", ["bookUrl": book.bookUrl])
            let info = try await runtime.info(book.bookUrl)
            note("detailDone", [:])
            if let dict = info as? [String: Any] { return ["book": dict] }
            if let array = info as? [Any] { return ["book": array] }
            if let text = info as? String { return ["bookText": text] }
            return ["book": NSNull()]
        case "toc":
            let book = try offlineBookFromArgument(arguments, source: source)
            note("toc", ["bookUrl": book.bookUrl])
            let chapters = try await localChapters(book: book, runtime: runtime)
            note("tocDone", ["count": chapters.count])
            return ["total": chapters.count, "hasMore": false,
                    "items": chapters.prefix(limit).map { ["index": $0.index, "title": $0.title, "url": $0.url] }]
        case "content":
            let book = try offlineBookFromArgument(arguments, source: source)
            let chapter = max(0, optionalInt(arguments, "chapter", default: 0))
            note("content", ["bookUrl": book.bookUrl, "chapter": chapter])
            let chapters = try await localChapters(book: book, runtime: runtime)
            guard chapter < chapters.count else {
                throw MCPToolError.message("没有第 \(chapter) 章（目录共 \(chapters.count) 章）")
            }
            let text = try await runtime.content(chapterUrl: chapters[chapter].url)
            note("contentDone", ["length": text.count])
            return ["index": chapter, "title": chapters[chapter].title, "content": cappedContent(text),
                    "length": text.count, "truncated": text.count > contentPreviewLimit]
        case "explore", "exploreItems":
            note("explore", ["source": source.bookSourceUrl])
            guard let items = await NativeRuleExplore.explore(source: source) else {
                throw MCPToolError.message("这个书源没有探索内容")
            }
            note("exploreDone", ["books": items.count])
            return ["items": Array(items.prefix(limit)).map { offlineBookJSON($0) }, "total": items.count]
        default:
            throw MCPToolError.message("不支持的操作：\(operation)")
        }
    }

    // MARK: - 书源测试：评论项（经 ReaderDataProvider 真实通道）

    private static let commentOperations: Set<String> = [
        "paragraphCounts", "hotComments", "chapterComments",
        "authorNote", "paragraphComments",
    ]

    private static func commentJSON(_ comment: DpComment) -> [String: Any] {
        ["id": comment.id, "user": comment.user, "avatar": comment.avatar,
         "content": comment.content, "quote": comment.quote,
         "likes": comment.agree, "disagree": comment.disagree,
         "replyCount": comment.replyCount, "isAuthor": comment.isAuthor,
         "replyTo": comment.replyTo, "time": comment.time,
         "timeText": comment.timeText,
         "location": comment.displayLocation, "ip": comment.ip,
         "badge": comment.titles, "titles": comment.titles,
         "images": comment.images, "audio": comment.audio,
         "audioDuration": comment.audioTime, "floor": comment.floor,
         "replies": comment.replies.map { replyJSON($0) }]
    }

    private static func replyJSON(_ reply: DpReply) -> [String: Any] {
        ["id": reply.id, "user": reply.user, "avatar": reply.avatar,
         "content": reply.content, "quote": reply.quote,
         "likes": reply.agree, "replyCount": 0,
         "isAuthor": reply.isAuthor, "replyTo": reply.replyTo,
         "time": reply.time, "timeText": reply.timeText,
         "location": reply.displayLocation, "badge": reply.titles,
         "images": reply.images, "audio": reply.audio,
         "audioDuration": reply.audioTime, "floor": reply.floor]
    }

    private static func unsupportedCommentResult(
        operation: String, reason: String
    ) -> [String: Any] {
        ["unsupported": true, "operation": operation, "reason": reason,
         "items": [[String: Any]](), "total": 0]
    }

    /// 评论项统一入口：后端 BackendReaderDataProvider（批量热评）、
    /// 本地 LocalReaderDataProvider（LocalDp 面板解析）。
    /// chapterComments/authorNote 通道未实现时明确 unsupported。
    private static func testCommentOperation(
        operation: String, provider: any ReaderDataProvider,
        isLocal: Bool, arguments: [String: Any], limit: Int, page: Int,
        note: (String, [String: Any]) -> Void
    ) async throws -> [String: Any] {
        let chapter = max(0, optionalInt(arguments, "chapter", default: 0))
        note(operation, ["chapter": chapter, "local": isLocal])
        switch operation {
        case "paragraphCounts":
            let result = try await provider.paragraphComments(index: chapter)
            note("countsDone", ["count": result.markers.count])
            return ["chapter": chapter, "total": result.markers.count,
                    "items": result.markers.prefix(limit).map { marker in
                        var item: [String: Any] = [
                            "paragraph": marker.paragraph,
                            "count": marker.count, "hot": marker.hot]
                        if let key = marker.key { item["key"] = key }
                        return item
                    }]
        case "hotComments":
            let counts = try await provider.paragraphComments(index: chapter)
            let paragraphs = counts.markers
                .filter { $0.count > 0 }.map(\.paragraph)
            if !isLocal {
                // 后端整章批量热评；老后端无批量接口时逐段面板回退。
                do {
                    let batch = try await provider.chapterHotComments(
                        index: chapter, paragraphs: paragraphs, limit: 1)
                    note("hotDone", ["via": "batch",
                                     "count": batch.discussions.count])
                    return hotResult(chapter: chapter,
                                     discussions: batch.discussions,
                                     failed: batch.failedParagraphs,
                                     limit: limit, via: "batch")
                } catch {
                    note("hotBatchFailed", ["error": error.localizedDescription])
                }
            }
            // 本地无批量：逐段面板直拉前 20 段，失败段如实列出。
            var discussions: [ParagraphDiscussion] = []
            var failed: [Int] = []
            for paragraph in paragraphs.prefix(20) {
                do {
                    let panel = try await provider.paragraphCommentPanel(
                        index: chapter, paragraph: paragraph,
                        offset: 0, limit: 10, tab: "all", sort: "hot",
                        panelURLHint: nil, forceRefresh: false,
                        priority: .current)
                    if panel.comments.isEmpty {
                        failed.append(paragraph)
                    } else {
                        let marker = counts.markers.first {
                            $0.paragraph == paragraph
                        } ?? DpMarker(paragraph: paragraph,
                                      count: panel.total)
                        discussions.append(ParagraphDiscussion(
                            marker: marker, comments: panel.comments))
                    }
                } catch {
                    failed.append(paragraph)
                }
            }
            note("hotDone", ["via": "panel", "count": discussions.count,
                             "failed": failed.count])
            return hotResult(chapter: chapter, discussions: discussions,
                             failed: failed, limit: limit, via: "panel")
        case "paragraphComments":
            guard arguments["paragraph"] != nil else {
                throw MCPToolError.message("缺少参数：paragraph（段号，-1 为标题段）")
            }
            let paragraph = optionalInt(arguments, "paragraph", default: 0)
            // 先拉段评数给 provider 灌 markers（面板地址靠它定位）。
            _ = try? await provider.paragraphComments(index: chapter)
            let panel = try await provider.paragraphCommentPanel(
                index: chapter, paragraph: paragraph,
                offset: (page - 1) * limit, limit: limit,
                tab: "all", sort: "default", panelURLHint: nil,
                forceRefresh: false, priority: .current)
            note("panelDone", ["count": panel.comments.count,
                               "total": panel.total])
            if !panel.unavailableReason.isEmpty, panel.comments.isEmpty {
                return ["unsupported": panel.unavailableReason == "unsupported",
                        "operation": operation,
                        "reason": panel.unavailableReason,
                        "chapter": chapter, "paragraph": paragraph,
                        "items": [[String: Any]](), "total": panel.total]
            }
            return ["chapter": chapter, "paragraph": paragraph,
                    "page": page, "total": panel.total,
                    "hasMore": panel.hasMore,
                    "counts": ["all": panel.counts.all,
                               "img": panel.counts.img,
                               "audio": panel.counts.audio],
                    "items": panel.comments.prefix(limit).map {
                        commentJSON($0)
                    }]
        case "chapterComments":
            if let result = await provider.chapterCommentsPage(
                index: chapter, page: page) {
                note("chapterDone", ["count": result.comments.count])
                return ["chapter": chapter, "page": page,
                        "total": result.total, "hasMore": result.hasMore,
                        "items": result.comments.prefix(limit).map {
                            commentJSON($0)
                        }]
            }
            // 优化2：后端已有 getChapterComments，nil 是拉取
            // 失败或本地源无此通道，如实报失败不冒充不支持
            // 也不造假空列表。
            return ["unsupported": false, "operation": operation,
                    "error": "本章说分页拉取失败或当前书源无此通道，可重试",
                    "chapter": chapter, "page": page,
                    "items": [[String: Any]](), "total": 0]
        case "authorNote":
            let interaction = await provider.chapterInteraction(index: chapter)
            if let authorNote = interaction.authorNote, !authorNote.isEmpty {
                var result: [String: Any] = [
                    "chapter": chapter,
                    "authorNote": ["text": authorNote.text,
                                   "time": authorNote.time,
                                   "timeText": authorNote.timeText,
                                   "images": authorNote.images,
                                   "user": authorNote.user,
                                   "avatar": authorNote.avatar],
                ]
                if let comments = interaction.authorNoteComments {
                    result["total"] = comments.total
                    result["hasMore"] = comments.hasMore
                    result["items"] = comments.comments.prefix(limit).map {
                        commentJSON($0)
                    }
                }
                return result
            }
            if let comments = await provider.authorNoteCommentsPage(
                index: chapter, page: page) {
                return ["chapter": chapter, "page": page,
                        "total": comments.total, "hasMore": comments.hasMore,
                        "items": comments.comments.prefix(limit).map {
                            commentJSON($0)
                        }]
            }
            // 优化2：作者说失败原因随结果带回，如实报失败；
            // 无失败且无内容才是真空/无通道。
            if let authorError = interaction.authorError {
                return ["unsupported": false, "operation": operation,
                        "error": "作者说拉取失败，可重试：\(authorError)",
                        "chapter": chapter,
                        "items": [[String: Any]](), "total": 0]
            }
            return unsupportedCommentResult(
                operation: operation,
                reason: "本章没有作者说，或当前书源无作者说通道，不造假")
        default:
            throw MCPToolError.message("不支持的操作：\(operation)")
        }
    }

    private static func hotResult(
        chapter: Int, discussions: [ParagraphDiscussion],
        failed: [Int], limit: Int, via: String
    ) -> [String: Any] {
        let items: [[String: Any]] = discussions.prefix(limit).map { discussion in
            var item: [String: Any] = [
                "paragraph": discussion.marker.paragraph,
                "count": discussion.marker.count,
                "hot": discussion.marker.hot,
                "comments": discussion.comments.map { commentJSON($0) },
            ]
            if let hot = discussion.hot {
                item["hotComment"] = commentJSON(hot)
            }
            return item
        }
        return ["chapter": chapter, "via": via, "total": discussions.count,
                "failedParagraphs": failed, "items": items]
    }

    /// 本地目录：tocUrl 为空时先拿详情补，仍空就用书 Url（OfflineSourceStore.chapters 同款口径）。
    private static func localChapters(book: OfflineSearchBook, runtime: any OfflineBookRuntime) async throws -> [OfflineChapter] {
        var tocUrl = book.tocUrl
        if tocUrl.isEmpty, let info = try? await runtime.info(book.bookUrl),
           let dict = info as? [String: Any] {
            tocUrl = stringValue(dict["tocUrl"])
        }
        if tocUrl.isEmpty { tocUrl = book.bookUrl }
        return try await runtime.chapters(tocUrl: tocUrl)
    }

    /// 草稿书源 JSON → 临时 OfflineSource（不安装、不写回），只供 source_test 用。
    /// 字段口径照 OfflineSourceStore.load() 的解析。
    private static func draftOfflineSource(from dict: [String: Any]) throws -> OfflineSource {
        guard let sourceUrl = dict["bookSourceUrl"] as? String, !sourceUrl.isEmpty else {
            throw MCPToolError.message("草稿里缺 bookSourceUrl")
        }
        guard let rawData = try? JSONSerialization.data(withJSONObject: dict),
              let raw = String(data: rawData, encoding: .utf8) else {
            throw MCPToolError.message("草稿转不成 JSON")
        }
        let runtime = dict["_runtime"] as? [String: Any]
        let rewrites = (runtime?["rewrites"] as? [[String: Any]] ?? []).compactMap { item -> String? in
            let from = stringValue(item["from"])
            let to = stringValue(item["to"])
            return from.isEmpty || to.isEmpty ? nil : "\(from)=>\(to)"
        }
        let name = stringValue(dict["bookSourceName"])
        return OfflineSource(
            bookSourceUrl: sourceUrl,
            name: name.isEmpty ? "未命名书源" : name,
            group: stringValue(dict["bookSourceGroup"]),
            html: stringValue(dict["html"]),
            searchUrl: stringValue(dict["searchUrl"]),
            loginUrl: stringValue(dict["loginUrl"]),
            rawJSON: raw,
            rewrites: rewrites,
            fileID: "mcp-draft",
            fileName: "MCP 草稿"
        )
    }

    /// book 参数 → Book（detail / toc / content 用；origin 为空时可用调用方传的书源地址兜底）。
    private static func bookFromArgument(_ arguments: [String: Any], originFallback: String = "") throws -> Book {
        guard let dict = arguments["book"] as? [String: Any] else {
            throw MCPToolError.message("缺少参数：book（app_search / shelf_list 返回的书籍对象）")
        }
        guard let bookUrl = dict["bookUrl"] as? String, !bookUrl.isEmpty else {
            throw MCPToolError.message("book 里缺 bookUrl")
        }
        let string = { (key: String) -> String in (dict[key] as? String) ?? "" }
        let total = (dict["totalChapterNum"] as? NSNumber)?.intValue ?? 0
        let origin = string("origin")
        return Book(bookUrl: bookUrl, name: string("name"), author: string("author"), kind: string("kind"),
                    intro: string("intro"), coverUrl: string("coverUrl"),
                    origin: origin.isEmpty ? originFallback : origin,
                    originName: string("originName"), tocUrl: string("tocUrl"), totalChapterNum: total)
    }

    private static func offlineBookFromArgument(_ arguments: [String: Any], source: OfflineSource) throws -> OfflineSearchBook {
        guard let dict = arguments["book"] as? [String: Any] else {
            throw MCPToolError.message("缺少参数：book（app_search / shelf_list 返回的书籍对象）")
        }
        guard let bookUrl = dict["bookUrl"] as? String, !bookUrl.isEmpty else {
            throw MCPToolError.message("book 里缺 bookUrl")
        }
        let string = { (key: String) -> String in (dict[key] as? String) ?? "" }
        return OfflineSearchBook(
            name: string("name"), author: string("author"), bookUrl: bookUrl,
            tocUrl: string("tocUrl"), coverUrl: string("coverUrl"), intro: string("intro"),
            kind: string("kind"), lastChapter: string("lastChapter"),
            sourceID: source.bookSourceUrl, sourceName: source.name,
            referer: "", mediaType: source.mediaType)
    }

    /// 规则引擎返回的搜索结果 → OfflineSearchBook（字段口径照 OfflineSourceStore.makeBook）。
    private static func offlineBookFromRuntimeObject(_ value: Any, source: OfflineSource) -> OfflineSearchBook? {
        guard let dict = value as? [String: Any] else { return nil }
        let name = firstNonEmpty(dict, ["name", "bookName", "title"])
        let rawURL = firstNonEmpty(dict, ["bookUrl", "url", "bookurl"])
        guard !name.isEmpty, !rawURL.isEmpty else { return nil }
        return OfflineSearchBook(
            name: name, author: firstNonEmpty(dict, ["author", "authorName"]),
            bookUrl: resolveURL(rawURL, base: source.bookSourceUrl),
            tocUrl: resolveURL(firstNonEmpty(dict, ["tocUrl", "toc"]), base: source.bookSourceUrl),
            coverUrl: resolveURL(firstNonEmpty(dict, ["coverUrl", "cover", "img"]), base: source.bookSourceUrl),
            intro: firstNonEmpty(dict, ["intro", "desc", "description"]),
            kind: firstNonEmpty(dict, ["kind", "category", "class"]),
            lastChapter: firstNonEmpty(dict, ["lastChapter", "latestChapter", "latestChapterTitle", "lastChapterName"]),
            sourceID: source.id, sourceName: source.name, referer: "", mediaType: source.mediaType)
    }

    private static func firstNonEmpty(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return ""
    }

    private static func stringValue(_ value: Any?) -> String {
        (value as? String) ?? ""
    }

    private static func resolveURL(_ raw: String, base: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        guard let baseURL = URL(string: base) else { return raw }
        return URL(string: raw, relativeTo: baseURL)?.absoluteString ?? raw
    }

    private static func cappedContent(_ text: String) -> String {
        guard text.count > contentPreviewLimit else { return text }
        return String(text.prefix(contentPreviewLimit))
    }

    /// 带超时的执行：超时后取消任务并报超时错。注意：取消只是发信号，
    /// 正在跑的网络/JS 调用最多再拖一点才会停，不要把超时当成“对方一定停了”。
    private static func runWithTimeout<T>(seconds: TimeInterval, operation: @escaping () async throws -> T) async throws -> T {
        let work = Task { try await operation() }
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(max(1, seconds) * 1_000_000_000))
            work.cancel()
        }
        do {
            let result = try await work.value
            timer.cancel()
            return result
        } catch {
            timer.cancel()
            if error is CancellationError {
                throw MCPToolError.message("测试超时（\(Int(seconds)) 秒）")
            }
            throw error
        }
    }

    // MARK: - 打开页面

    /// app_open 支持清单（报错时列全，不留死路）。
    private static let openPages = ["shelf", "explore", "stats", "me",
        "settings", "read", "search", "sources", "audio", "video",
        "bookmarks", "cache", "backup", "css", "modules", "layout"]

    private static func open(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        guard let page = arguments["page"] as? String else {
            throw MCPToolError.message("缺少参数：page，可选 \(openPages.joined(separator: " / "))")
        }
        let navigator = MCPNavigator.shared
        switch page {
        case "shelf":
            navigator.openTab(0)
            return ["ok": true, "page": "shelf", "status": "displayed"]
        case "explore":
            navigator.openTab(1)
            return ["ok": true, "page": "explore", "status": "displayed"]
        case "stats":
            navigator.openTab(2)
            return ["ok": true, "page": "stats", "status": "displayed"]
        case "me", "settings":
            navigator.openTab(3)
            return ["ok": true, "page": page, "status": "displayed", "note": "「我的」页就是设置入口"]
        case "read":
            return try await openReader(arguments: arguments, server: server)
        case "search", "sources", "audio", "video", "bookmarks",
             "cache", "backup", "css", "modules", "layout":
            // 子页经 Bookshelf sheet 呈现（MCPPageDestinationView
            // 内本地/后端分流）；先切书架 Tab 等它挂载。
            navigator.openTab(0)
            try? await Task.sleep(nanoseconds: 350_000_000)
            navigator.openPage(page)
            return ["ok": true, "page": page, "status": "pending",
                    "mode": server.session?.localMode == true ? "local" : "backend"]
        case "mcp":
            // AI 在线调试设置页已移除，明确报错，不留死路。
            throw MCPToolError.message("AI 在线调试设置页已移除，可选 \(openPages.joined(separator: " / "))")
        default:
            throw MCPToolError.message("未知的页面：\(page)，可选 \(openPages.joined(separator: " / "))")
        }
    }

    private static func openReader(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let chapterIndex = optionalInt(arguments, "chapterIndex", default: -1)
        let chapter = chapterIndex >= 0 ? chapterIndex : nil
        // TabView 是懒加载：先切到书架等它挂载，再发打开请求。
        MCPNavigator.shared.openTab(0)
        try? await Task.sleep(nanoseconds: 350_000_000)
        if let bookUrl = arguments["bookUrl"] as? String, !bookUrl.isEmpty {
            if let ref = server.lastSearchBooks.first(where: { $0.bookUrl == bookUrl }) {
                presentBook(MCPOpenBookRequest(
                    book: ref.book, localBook: ref.localBook, chapterIndex: chapter, title: ref.name))
                return ["ok": true, "page": "read", "status": "pending",
                        "book": ["bookUrl": bookUrl, "name": ref.name]]
            }
            if let book = try await shelfBook(bookUrl: bookUrl, server: server) {
                presentBook(MCPOpenBookRequest(
                    book: book, localBook: nil, chapterIndex: chapter, title: book.name))
                return ["ok": true, "page": "read", "status": "pending",
                        "book": ["bookUrl": bookUrl, "name": book.name]]
            }
            throw MCPToolError.message("书不在搜索结果和书架里，请先用 app_search 搜到它再打开")
        }
        if let book = try await continueBook(server: server) {
            presentBook(MCPOpenBookRequest(
                book: book, localBook: nil, chapterIndex: chapter, title: book.name))
            return ["ok": true, "page": "read", "status": "pending",
                    "book": ["bookUrl": book.bookUrl, "name": book.name]]
        }
        throw MCPToolError.message("书架是空的，请先用 app_search 搜书")
    }

    /// 1.9.91 同款：关掉 fullScreenCover 默认上滑，只留封面放大过渡。
    private static func presentBook(_ request: MCPOpenBookRequest) {
        presentWithoutSlide { MCPNavigator.shared.openBook = request }
    }

    private static func shelfBook(bookUrl: String, server: MCPServer) async throws -> Book? {
        if let session = server.session, !session.localMode, let client = session.client {
            let books = try await client.bookshelf()
            return books.first { $0.bookUrl == bookUrl }
        }
        if server.session?.localMode == true {
            return ShelfBridge.snapshot().books.first { $0.bookUrl == bookUrl }
        }
        return nil
    }

    /// 继续阅读的书：书架第一本有阅读进度（durChapterTime > 0）的，没有就第一本。
    private static func continueBook(server: MCPServer) async throws -> Book? {
        let books: [Book]
        if let session = server.session, !session.localMode, let client = session.client {
            books = try await client.bookshelf()
        } else if server.session?.localMode == true {
            books = ShelfBridge.snapshot().books
        } else {
            return nil
        }
        return books.first { $0.durChapterTime > 0 } ?? books.first
    }

    // MARK: - 状态

    /// 当前日夜模式：app.appearance 三档映射 day/night/system。
    private static var themeMode: String {
        switch UserDefaults.standard.string(forKey: "app.appearance") ?? "system" {
        case "dark": return "night"
        case "light": return "day"
        default: return "system"
        }
    }

    private static func state(server: MCPServer) -> [String: Any] {
        let tab = MCPNavigator.shared.selectedTab
        let tabNames = ["书架", "发现", "统计", "我的"]
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        var mcp: [String: Any] = [
            "on": server.isOn, "listening": server.listening, "status": server.status.text,
            "url": server.mcpURL ?? NSNull(), "lastCall": server.lastCall ?? NSNull(),
        ]
        if let lastCallAt = server.lastCallAt {
            mcp["lastCallAt"] = lastCallAt.timeIntervalSince1970
        }
        let readerRaw = UserDefaults.standard.string(forKey: "reader.theme")
            ?? ReaderTheme.lilac.rawValue
        let appRaw = UserDefaults.standard.string(forKey: "app.theme") ?? readerRaw
        return ["ok": true,
                "mode": server.session?.localMode == true ? "local" : "backend",
                "signedIn": server.session != nil,
                "selectedTab": tab, "tab": tabNames[safe: tab] ?? "?",
                "themeMode": themeMode,
                "appearance": UserDefaults.standard.string(forKey: "app.appearance") ?? "system",
                "nightModeForReader": UserDefaults.standard.bool(forKey: "app.nightModeForReader"),
                "readerTheme": readerRaw,
                "appTheme": appRaw,
                "tools": definitions.count,
                "toolNames": definitions.map(\.name),
                "app": ["version": version, "build": build],
                "mcp": mcp]
    }

    // MARK: - 开关

    /// 约 35 个真实布尔开关：defaultsKey 与默认值逐个核对代码
    /// （@AppStorage / TTSController / VideoPlayerView 读法）。
    private static let boolSwitches: [MCPBoolSwitch] = [
        // appearance
        MCPBoolSwitch(key: "app.nightModeForReader", defaultsKey: "app.nightModeForReader", name: "阅读器跟随夜间模式", defaultValue: false, group: "appearance"),
        MCPBoolSwitch(key: "reader.customBackground", defaultsKey: "reader.customBackground", name: "自定义阅读背景", defaultValue: false, group: "appearance"),
        // reader
        MCPBoolSwitch(key: "reader.keepAwake", defaultsKey: "reader.screen.keepAwake", name: "阅读常亮", defaultValue: false, group: "reader"),
        MCPBoolSwitch(key: "reader.showBrightness", defaultsKey: "reader.screen.showBrightness", name: "阅读时显示亮度条", defaultValue: true, group: "reader"),
        MCPBoolSwitch(key: "reader.followSystemBrightness", defaultsKey: "reader.screen.followSystemBrightness", name: "跟随系统亮度", defaultValue: true, group: "reader"),
        MCPBoolSwitch(key: "reader.hideHomeIndicator", defaultsKey: "reader.screen.hideHomeIndicator", name: "阅读时隐藏 Home 指示条", defaultValue: false, group: "reader"),
        MCPBoolSwitch(key: "reader.hideStatusBar", defaultsKey: "reader.screen.hideStatusBar", name: "阅读时隐藏状态栏", defaultValue: false, group: "reader"),
        MCPBoolSwitch(key: "reader.showPageHUD", defaultsKey: "reader.showPageHUD", name: "显示页码", defaultValue: true, group: "reader"),
        MCPBoolSwitch(key: "reader.showPercentHUD", defaultsKey: "reader.showPercentHUD", name: "显示百分比", defaultValue: true, group: "reader"),
        MCPBoolSwitch(key: "reader.showChapterHUD", defaultsKey: "reader.showChapterHUD", name: "章节名显示", defaultValue: true, group: "reader"),
        MCPBoolSwitch(key: "reader.gesture.swipeUpExit", defaultsKey: "reader.gesture.swipeUpExit", name: "上滑退出阅读", defaultValue: false, group: "reader"),
        MCPBoolSwitch(key: "reader.toc.reversed", defaultsKey: "reader.toc.reversed", name: "目录倒序", defaultValue: false, group: "reader"),
        MCPBoolSwitch(key: "reader.panel.swipeLeftCloseComments", defaultsKey: "reader.panel.swipeLeftCloseComments", name: "左滑关闭评论面板", defaultValue: false, group: "reader"),
        // menu
        MCPBoolSwitch(key: "reader.menu.prevChapter", defaultsKey: "reader.menu.prevChapter", name: "菜单：上一章", defaultValue: true, group: "menu"),
        MCPBoolSwitch(key: "reader.menu.toc", defaultsKey: "reader.menu.toc", name: "菜单：目录", defaultValue: true, group: "menu"),
        MCPBoolSwitch(key: "reader.menu.appearance", defaultsKey: "reader.menu.appearance", name: "菜单：外观", defaultValue: true, group: "menu"),
        MCPBoolSwitch(key: "reader.menu.settings", defaultsKey: "reader.menu.settings", name: "菜单：设置", defaultValue: true, group: "menu"),
        MCPBoolSwitch(key: "reader.menu.nextChapter", defaultsKey: "reader.menu.nextChapter", name: "菜单：下一章", defaultValue: true, group: "menu"),
        // bubble / seamless / keepRead / comment
        MCPBoolSwitch(key: "reader.bubble.followTheme", defaultsKey: "reader.bubble.followTheme", name: "段评气泡颜色跟随主题", defaultValue: true, group: "bubble"),
        MCPBoolSwitch(key: "reader.seamless", defaultsKey: "reader.seamless", name: "无缝接章", defaultValue: true, group: "seamless"),
        MCPBoolSwitch(key: "reader.keepReadSections", defaultsKey: "reader.keepReadSections", name: "保留已读章节", defaultValue: true, group: "keepRead"),
        MCPBoolSwitch(key: "reader.commentsWaitAll", defaultsKey: "reader.commentsWaitAll", name: "评论齐了再显示", defaultValue: false, group: "comment"),
        // search
        MCPBoolSwitch(key: "search.precise", defaultsKey: "search.precise", name: "后端精准搜索", defaultValue: false, group: "search"),
        MCPBoolSwitch(key: "local.search.precise", defaultsKey: "local.search.precise", name: "本地精准搜索", defaultValue: false, group: "search"),
        // tts
        MCPBoolSwitch(key: "tts.followReading", defaultsKey: "tts.followReading", name: "听书：跟读高亮", defaultValue: true, group: "tts"),
        MCPBoolSwitch(key: "tts.dialogueDistinction", defaultsKey: "tts.dialogueDistinction", name: "听书：对话区分音色", defaultValue: true, group: "tts"),
        MCPBoolSwitch(key: "tts.prefetchNext", defaultsKey: "tts.prefetchNext", name: "听书：预载下一段", defaultValue: true, group: "tts"),
        MCPBoolSwitch(key: "tts.skipSilence", defaultsKey: "tts.skipSilence", name: "听书：去静音", defaultValue: true, group: "tts"),
        MCPBoolSwitch(key: "tts.continuousReading", defaultsKey: "tts.continuousReading", name: "听书：连续朗读下一章", defaultValue: true, group: "tts"),
        MCPBoolSwitch(key: "tts.stopAtChapterEnd", defaultsKey: "tts.stopAtChapterEnd", name: "听书：本章结束停止", defaultValue: false, group: "tts"),
        MCPBoolSwitch(key: "tts.multiRole", defaultsKey: "tts.multiRole", name: "听书：多角色片段化", defaultValue: false, group: "tts"),
        MCPBoolSwitch(key: "tts.roleScriptEnabled", defaultsKey: "tts.roleScriptEnabled", name: "听书：角色脚本", defaultValue: false, group: "tts"),
        MCPBoolSwitch(key: "tts.trimSilence", defaultsKey: "tts.trimSilence", name: "听书：片段拼接去静音", defaultValue: true, group: "tts"),
        // video
        MCPBoolSwitch(key: "video.fillScreen", defaultsKey: "video.fillScreen", name: "视频：铺满屏幕", defaultValue: false, group: "video"),
    ]

    private static let switchGroups = ["appearance", "reader", "menu",
        "bubble", "seamless", "keepRead", "comment", "search", "tts", "video"]
    private static let switchScopes = ["app", "readingTheme", "appTheme",
        "hotTemplate", "tab", "source"]

    /// 作用域开关（非 UserDefaults 布尔）：主题 overlay 的
    /// bound/separateNight、热评模板 show* 三项，真读写。
    private static func scopedSwitches(scope: String) -> [[String: Any]] {
        switch scope {
        case "readingTheme", "appTheme":
            let raw = UserDefaults.standard.string(
                forKey: scope == "appTheme" ? "app.theme" : "reader.theme")
                ?? ReaderTheme.lilac.rawValue
            let overlay = ReaderThemeOverlayStore.shared.overlay(for: raw)
            return [
                ["key": "theme.bound", "name": "绑定应用与阅读主题",
                 "value": overlay.bound, "available": true,
                 "group": "appearance", "scope": scope, "theme": raw],
                ["key": "theme.separateNight", "name": "夜间单独样式",
                 "value": overlay.separateNight, "available": true,
                 "group": "appearance", "scope": scope, "theme": raw],
            ]
        case "hotTemplate":
            let template = HotCardTemplateStore.current()
            return [
                ["key": "hotTemplate.showAvatar", "name": "热评卡：头像",
                 "value": template.showAvatar, "available": true,
                 "group": "comment", "scope": scope],
                ["key": "hotTemplate.showUser", "name": "热评卡：用户名",
                 "value": template.showUser, "available": true,
                 "group": "comment", "scope": scope],
                ["key": "hotTemplate.showLabel", "name": "热评卡：标签",
                 "value": template.showLabel, "available": true,
                 "group": "comment", "scope": scope],
            ]
        case "tab", "source":
            // 胖虎没有按 Tab/书源存开关的存储，如实标 unsupported。
            return [[
                "key": "\(scope).*", "name": scope == "tab" ? "按 Tab 开关" : "按书源开关",
                "value": NSNull(), "available": false, "unsupported": true,
                "reason": "胖虎没有按\(scope == "tab" ? " Tab" : "书源")存储开关的机制",
                "group": "appearance", "scope": scope,
            ]]
        default:
            return []
        }
    }

    private static func switches(arguments: [String: Any]) throws -> [String: Any] {
        let group = (arguments["group"] as? String)?
            .trimmingCharacters(in: .whitespaces)
        let scope = (arguments["scope"] as? String)?
            .trimmingCharacters(in: .whitespaces)
        if let group, !group.isEmpty, !switchGroups.contains(group) {
            throw MCPToolError.message("未知的 group：\(group)，可选 \(switchGroups.joined(separator: " / "))")
        }
        if let scope, !scope.isEmpty, !switchScopes.contains(scope) {
            throw MCPToolError.message("未知的 scope：\(scope)，可选 \(switchScopes.joined(separator: " / "))")
        }
        var list: [[String: Any]] = []
        if scope == nil || scope!.isEmpty || scope == "app" {
            list += boolSwitches.map { item -> [String: Any] in
                let value = UserDefaults.standard.object(forKey: item.defaultsKey) as? Bool ?? item.defaultValue
                return ["key": item.key, "name": item.name, "value": value,
                        "available": true, "group": item.group,
                        "scope": "app", "default": item.defaultValue]
            }
        }
        let scopedScopes = (scope == nil || scope!.isEmpty)
            ? ["readingTheme", "appTheme", "hotTemplate", "tab", "source"]
            : (scope == "app" ? [] : [scope!])
        for scopedScope in scopedScopes {
            list += scopedSwitches(scope: scopedScope)
        }
        if let group, !group.isEmpty {
            list = list.filter { ($0["group"] as? String) == group }
        }
        return ["ok": true, "switches": list, "total": list.count,
                "groups": switchGroups, "scopes": switchScopes]
    }

    private static func setSwitch(arguments: [String: Any]) throws -> [String: Any] {
        let key = try requiredString(arguments, "key")
        guard let enabled = arguments["enabled"] as? Bool else {
            throw MCPToolError.message("缺少参数：enabled（true/false）")
        }
        let scope = ((arguments["scope"] as? String) ?? "app")
            .trimmingCharacters(in: .whitespaces)
        guard switchScopes.contains(scope) else {
            throw MCPToolError.message("未知的 scope：\(scope)，可选 \(switchScopes.joined(separator: " / "))")
        }
        if scope == "tab" || scope == "source" {
            throw MCPToolError.message("unsupported：胖虎没有按\(scope == "tab" ? " Tab" : "书源")存储开关的机制，不能设置 \(key)")
        }
        if scope == "readingTheme" || scope == "appTheme" {
            let raw = UserDefaults.standard.string(
                forKey: scope == "appTheme" ? "app.theme" : "reader.theme")
                ?? ReaderTheme.lilac.rawValue
            var overlay = ReaderThemeOverlayStore.shared.overlay(for: raw)
            switch key {
            case "theme.bound", "bound": overlay.bound = enabled
            case "theme.separateNight", "separateNight":
                overlay.separateNight = enabled
            default:
                throw MCPToolError.message("没有这个主题开关：\(key)，可选 theme.bound / theme.separateNight")
            }
            ReaderThemeOverlayStore.shared.update(overlay, for: raw)
            if overlay.bound {
                ReaderThemeOverlayStore.shared.syncBinding(
                    changedTo: raw, isAppSide: scope == "appTheme")
            }
            return ["ok": true, "key": key, "enabled": enabled,
                    "scope": scope, "theme": raw]
        }
        if scope == "hotTemplate" {
            var template = HotCardTemplateStore.current()
            switch key {
            case "hotTemplate.showAvatar", "showAvatar":
                template.showAvatar = enabled
            case "hotTemplate.showUser", "showUser":
                template.showUser = enabled
            case "hotTemplate.showLabel", "showLabel":
                template.showLabel = enabled
            default:
                throw MCPToolError.message("没有这个热评模板开关：\(key)，可选 hotTemplate.showAvatar / showUser / showLabel")
            }
            // 写回自定模板并切到 custom（与设置页同口径）。
            UserDefaults.standard.set(
                HotCardTemplateStore.customJSON(for: template),
                forKey: "reader.hotTemplate.customJSON")
            UserDefaults.standard.set("custom", forKey: "reader.hotTemplate.preset")
            return ["ok": true, "key": key, "enabled": enabled,
                    "scope": scope, "preset": "custom"]
        }
        guard let item = boolSwitches.first(where: { $0.key == key }) else {
            throw MCPToolError.message("没有这个开关：\(key)，先调 app_switches 看实际 key")
        }
        UserDefaults.standard.set(enabled, forKey: item.defaultsKey)
        var result: [String: Any] = ["ok": true, "key": key,
                                     "enabled": enabled, "scope": "app",
                                     "group": item.group]
        if key.hasPrefix("tts.") {
            result["note"] = "听书开关下次开始听书时生效"
        }
        return result
    }

    private static let enumOptions: [String: [String]] = [
        "reader.turnMode": ["curl", "slide", "cover", "fold", "vertical", "ripple", "fade", "scroll", "none"],
        "reader.menu.progressMode": ["book", "chapter", "hidden"],
        "reader.loadingStyle": ["pulse", "none"],
    ]

    private static let numberOptions: [String: (min: Double, max: Double)] = [
        "reader.loadingSize": (0.5, 2.0),
        "reader.loadingSpeed": (0.25, 3.0),
    ]

    private static func setOption(arguments: [String: Any]) throws -> [String: Any] {
        let key = try requiredString(arguments, "key")
        guard let rawValue = arguments["value"] else {
            throw MCPToolError.message("缺少参数：value")
        }
        if let allowed = enumOptions[key] {
            guard let value = rawValue as? String, allowed.contains(value) else {
                throw MCPToolError.message("值不对：\(key) 可选 \(allowed.joined(separator: " / "))")
            }
            UserDefaults.standard.set(value, forKey: key)
            return ["ok": true, "key": key, "value": value]
        }
        if let range = numberOptions[key] {
            guard let number = rawValue as? NSNumber else {
                throw MCPToolError.message("值不对：\(key) 要传数字（\(range.min)–\(range.max)）")
            }
            let value = number.doubleValue
            guard value >= range.min, value <= range.max else {
                throw MCPToolError.message("值超出范围：\(key) 只能是 \(range.min)–\(range.max)")
            }
            UserDefaults.standard.set(value, forKey: key)
            return ["ok": true, "key": key, "value": value]
        }
        throw MCPToolError.message("没有这个选项：\(key)，可选 \(enumOptions.keys.sorted().joined(separator: "、"))、\(numberOptions.keys.sorted().joined(separator: "、"))")
    }

    // MARK: - 主题

    private static func builtinColors(of theme: ReaderTheme) -> [String: String] {
        ["background": theme.hex, "text": theme.text.hexString,
         "title": theme.text.hexString, "hotCard": theme.artCardFill.hexString,
         "bubble": theme.artCardFill.hexString, "footer": theme.text.hexString]
    }

    private static func themeKind(_ arguments: [String: Any]) throws -> String {
        let kind = ((arguments["kind"] as? String) ?? "reader")
            .trimmingCharacters(in: .whitespaces)
        guard kind == "reader" || kind == "app" else {
            throw MCPToolError.message("未知的 kind：\(kind)，可选 reader / app")
        }
        return kind
    }

    private static func currentThemeRaw(kind: String) -> String {
        UserDefaults.standard.string(forKey: kind == "app" ? "app.theme" : "reader.theme")
            ?? ReaderTheme.lilac.rawValue
    }

    /// 15 区域日/夜 CSS 全量（缺键补空串，调用方不用猜区域名）。
    private static func cssMap(_ map: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for region in ReaderCSSRegion.allCases {
            result[region.rawValue] = map[region.rawValue] ?? ""
        }
        return result
    }

    /// 主题完整信息：六色 + 15 区域日/夜 CSS + bound/separateNight/
    /// mode/revision。revision 是内容规范 JSON 的哈希，改前带回防覆盖。
    private static func themeInfo(raw: String, kind: String) -> [String: Any] {
        let overlay = ReaderThemeOverlayStore.shared.overlay(for: raw)
        var info: [String: Any]
        if let id = CustomReaderThemeStore.id(from: raw),
           let custom = CustomReaderThemeStore.shared.theme(id: id) {
            info = ["id": raw, "name": custom.name, "isDark": custom.isDark,
                    "custom": true, "builtin": false,
                    "colors": ["background": custom.background, "text": custom.text,
                               "title": custom.title, "hotCard": custom.hotCard,
                               "bubble": custom.bubble, "footer": custom.footer]]
        } else {
            let theme = ReaderTheme(rawValue: raw) ?? .lilac
            info = ["id": theme.rawValue, "name": theme.name,
                    "isDark": theme.isDark, "custom": false, "builtin": true,
                    "colors": builtinColors(of: theme)]
        }
        info["kind"] = kind
        info["css"] = cssMap(overlay.dayCSS)
        info["nightCSS"] = cssMap(overlay.nightCSS)
        info["separateNight"] = overlay.separateNight
        info["bound"] = overlay.bound
        info["mode"] = themeMode
        info["revision"] = themeRevision(info)
        return info
    }

    private static func themeRevision(_ info: [String: Any]) -> String {
        var copy = info
        copy.removeValue(forKey: "revision")
        copy.removeValue(forKey: "mode")
        copy.removeValue(forKey: "kind")
        return modulesRevision(canonicalJSON([copy]))
    }

    private static func themeExists(_ raw: String) -> Bool {
        if let id = CustomReaderThemeStore.id(from: raw) {
            return CustomReaderThemeStore.shared.theme(id: id) != nil
        }
        return ReaderTheme(rawValue: raw) != nil
    }

    private static func themeGet(arguments: [String: Any]) throws -> [String: Any] {
        let kind = try themeKind(arguments)
        let raw = (arguments["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? currentThemeRaw(kind: kind)
        guard themeExists(raw) else {
            throw MCPToolError.message("没有这个主题：\(raw)，先调 theme_list 看可用的 id")
        }
        return ["ok": true, "theme": themeInfo(raw: raw, kind: kind)]
    }

    private static func themeList(arguments: [String: Any]) throws -> [String: Any] {
        let kind = try themeKind(arguments)
        let current = currentThemeRaw(kind: kind)
        var themes: [[String: Any]] = ReaderTheme.allCases.map {
            ["id": $0.rawValue, "name": $0.name, "isDark": $0.isDark, "builtin": true]
        }
        themes += CustomReaderThemeStore.shared.themes.map {
            ["id": CustomReaderThemeStore.themeRaw(for: $0.id), "name": $0.name,
             "isDark": $0.isDark, "builtin": false]
        }
        return ["ok": true, "kind": kind, "current": current,
                "readerTheme": currentThemeRaw(kind: "reader"),
                "appTheme": currentThemeRaw(kind: "app"),
                "mode": themeMode, "themes": themes]
    }

    private static func selectTheme(arguments: [String: Any]) throws -> [String: Any] {
        let id = try requiredString(arguments, "id")
        let kind = try themeKind(arguments)
        guard themeExists(id) else {
            throw MCPToolError.message("没有这个主题：\(id)，先调 theme_list 看可用的 id")
        }
        UserDefaults.standard.set(id, forKey: kind == "app" ? "app.theme" : "reader.theme")
        // 绑定同步：该主题 overlay 开了 bound，另一边跟随。
        ReaderThemeOverlayStore.shared.syncBinding(
            changedTo: id, isAppSide: kind == "app")
        return ["ok": true, "kind": kind, "current": id,
                "readerTheme": currentThemeRaw(kind: "reader"),
                "appTheme": currentThemeRaw(kind: "app"),
                "bound": ReaderThemeOverlayStore.shared.overlay(for: id).bound]
    }

    private static func setThemeMode(arguments: [String: Any]) throws -> [String: Any] {
        let mode = try requiredString(arguments, "mode").lowercased()
        switch mode {
        case "day", "light":
            UserDefaults.standard.set("light", forKey: "app.appearance")
            UserDefaults.standard.set(false, forKey: "app.nightModeForReader")
        case "night", "dark":
            UserDefaults.standard.set("dark", forKey: "app.appearance")
            UserDefaults.standard.set(true, forKey: "app.nightModeForReader")
        case "system":
            UserDefaults.standard.set("system", forKey: "app.appearance")
            UserDefaults.standard.set(true, forKey: "app.nightModeForReader")
        default:
            throw MCPToolError.message("未知的 mode：\(mode)，可选 day / night / system")
        }
        return ["ok": true, "mode": themeMode,
                "appearance": UserDefaults.standard.string(forKey: "app.appearance") ?? "system",
                "nightModeForReader": UserDefaults.standard.bool(forKey: "app.nightModeForReader")]
    }

    private static func cayGuide(arguments: [String: Any]) throws -> [String: Any] {
        let topic = try requiredString(arguments, "topic").lowercased()
        guard let text = guideTexts[topic], topic != "mcp" else {
            throw MCPToolError.message("未知的 topic：\(topic)，可选 css / source / modules / workflow（mcp 指南用 mcp_help）")
        }
        return ["ok": true, "topic": topic, "text": text]
    }

    /// CSS 区域补丁校验：区域名必须在 15 区内，值是字符串或 null；
    /// 字符串过解析器，errors 非空报错、warnings 随结果返回。
    private static func cleanCSSPatch(
        _ raw: [String: Any], field: String
    ) throws -> (patch: [String: String?], warnings: [String]) {
        var patch: [String: String?] = [:]
        var warnings: [String] = []
        for (region, value) in raw {
            guard ReaderCSSRegion(rawValue: region) != nil else {
                throw MCPToolError.message(
                    "未知的 CSS 区域：\(region)，可选 \(ReaderCSSRegion.allCases.map(\.rawValue).joined(separator: " / "))")
            }
            if value is NSNull {
                patch[region] = .some(nil)
                continue
            }
            guard let css = value as? String else {
                throw MCPToolError.message("\(field).\(region) 要传 CSS 字符串或 null（清空）")
            }
            let sheet = ReaderCSSSheet.parse(
                css, region: ReaderCSSRegion(rawValue: region))
            if let error = sheet.errors.first {
                throw MCPToolError.message("\(field).\(region) CSS 解析出错：\(error)")
            }
            warnings += sheet.warnings.map { "\(field).\(region)：\($0)" }
            patch[region] = css
        }
        return (patch, warnings)
    }

    /// Merge Patch 改主题：只改传了的字段；旧 {colors} 兼容。
    /// 改内置自动复制一份“我的主题”带 overlay 再改，并切为当前。
    private static func updateTheme(arguments: [String: Any]) throws -> [String: Any] {
        let allowed: Set<String> = ["id", "kind", "colors", "css", "nightCSS",
            "separateNight", "bound", "isDark", "name", "dryRun", "revision"]
        for key in arguments.keys where !allowed.contains(key) {
            throw MCPToolError.message("未知字段：\(key)，可选 \(allowed.sorted().joined(separator: " / "))")
        }
        let kind = try themeKind(arguments)
        let dryRun = (arguments["dryRun"] as? Bool) ?? false
        let raw = (arguments["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? currentThemeRaw(kind: kind)
        guard themeExists(raw) else {
            throw MCPToolError.message("没有这个主题：\(raw)，先调 theme_list 看可用的 id")
        }
        let before = themeInfo(raw: raw, kind: kind)
        if let revision = arguments["revision"] as? String, !revision.isEmpty,
           revision != (before["revision"] as? String) {
            throw MCPToolError.message("revision 已过期（主题已被改过），请重新调 theme_get 拿最新 revision")
        }
        var cleanedColors: [String: String] = [:]
        if let colors = arguments["colors"] {
            guard let dict = colors as? [String: String] else {
                throw MCPToolError.message("colors 要传对象，key：background / text / title / hotCard / bubble / footer")
            }
            cleanedColors = try cleanColors(dict)
        }
        var warnings: [String] = []
        var dayPatch: [String: String?] = [:]
        var nightPatch: [String: String?] = [:]
        if let css = arguments["css"] {
            guard let dict = css as? [String: Any] else {
                throw MCPToolError.message("css 要传对象：区域名→CSS 字符串或 null")
            }
            let cleaned = try cleanCSSPatch(dict, field: "css")
            dayPatch = cleaned.patch
            warnings += cleaned.warnings
        }
        if let css = arguments["nightCSS"] {
            guard let dict = css as? [String: Any] else {
                throw MCPToolError.message("nightCSS 要传对象：区域名→CSS 字符串或 null")
            }
            let cleaned = try cleanCSSPatch(dict, field: "nightCSS")
            nightPatch = cleaned.patch
            warnings += cleaned.warnings
        }
        let hasPatch = !cleanedColors.isEmpty || !dayPatch.isEmpty
            || !nightPatch.isEmpty || arguments["separateNight"] != nil
            || arguments["bound"] != nil || arguments["isDark"] != nil
            || arguments["name"] != nil
        guard hasPatch else {
            throw MCPToolError.message("没有要改的字段：传 colors / css / nightCSS / separateNight / bound / isDark / name 至少一项")
        }
        if dryRun {
            return ["ok": true, "dryRun": true, "valid": true,
                    "theme": before, "warnings": warnings]
        }
        // 落地：内置先复制（带 overlay），自定义直接改。
        var theme: CustomReaderTheme
        var copiedFrom: String?
        var targetRaw = raw
        if let id = CustomReaderThemeStore.id(from: raw),
           let existing = CustomReaderThemeStore.shared.theme(id: id) {
            theme = existing
        } else {
            let builtin = ReaderTheme(rawValue: raw) ?? .lilac
            theme = CustomReaderThemeStore.shared.duplicate(builtin)
            targetRaw = CustomReaderThemeStore.themeRaw(for: theme.id)
            let overlay = ReaderThemeOverlayStore.shared.overlay(for: raw)
            if !overlay.isEmpty {
                ReaderThemeOverlayStore.shared.update(overlay, for: targetRaw)
            }
            UserDefaults.standard.set(targetRaw,
                forKey: kind == "app" ? "app.theme" : "reader.theme")
            copiedFrom = builtin.rawValue
        }
        if let value = cleanedColors["background"] { theme.background = value }
        if let value = cleanedColors["text"] { theme.text = value }
        if let value = cleanedColors["title"] { theme.title = value }
        if let value = cleanedColors["hotCard"] { theme.hotCard = value }
        if let value = cleanedColors["bubble"] { theme.bubble = value }
        if let value = cleanedColors["footer"] { theme.footer = value }
        if let isDark = arguments["isDark"] as? Bool { theme.isDark = isDark }
        if let name = arguments["name"] as? String,
           !name.trimmingCharacters(in: .whitespaces).isEmpty {
            theme.name = name.trimmingCharacters(in: .whitespaces)
        }
        CustomReaderThemeStore.shared.update(theme)
        var overlay = ReaderThemeOverlayStore.shared.overlay(for: targetRaw)
        for (region, css) in dayPatch {
            if let css { overlay.dayCSS[region] = css }
            else { overlay.dayCSS.removeValue(forKey: region) }
        }
        for (region, css) in nightPatch {
            if let css { overlay.nightCSS[region] = css }
            else { overlay.nightCSS.removeValue(forKey: region) }
        }
        if let value = arguments["separateNight"] as? Bool {
            overlay.separateNight = value
        }
        if let value = arguments["bound"] as? Bool { overlay.bound = value }
        ReaderThemeOverlayStore.shared.update(overlay, for: targetRaw)
        if overlay.bound {
            ReaderThemeOverlayStore.shared.syncBinding(
                changedTo: targetRaw, isAppSide: kind == "app")
        }
        var result: [String: Any] = [
            "ok": true, "kind": kind,
            "theme": themeInfo(raw: targetRaw, kind: kind),
            "warnings": warnings,
        ]
        if let copiedFrom { result["copiedFrom"] = copiedFrom }
        return result
    }

    /// 颜色校验口径（theme_update 与 theme_test_css 共用）：key 必须是六个元素之一，值必须是 #RRGGBB。
    private static func cleanColors(_ colors: [String: String]) throws -> [String: String] {
        var cleaned: [String: String] = [:]
        for (key, value) in colors {
            guard ["background", "text", "title", "hotCard", "bubble", "footer"].contains(key) else {
                throw MCPToolError.message("未知的颜色字段：\(key)")
            }
            guard Color(hex: value) != nil else {
                throw MCPToolError.message("颜色格式不对：\(key)=\(value)，请用 #RRGGBB")
            }
            cleaned[key] = value.hasPrefix("#") ? value : "#\(value)"
        }
        return cleaned
    }

    /// 复制一个自定义主题（六色 + overlay，名字加“ 副本”），返回新主题 raw。
    private static func duplicateCustomTheme(_ existing: CustomReaderTheme) -> CustomReaderTheme {
        let store = CustomReaderThemeStore.shared
        let base = ReaderTheme(rawValue: existing.sourceTheme) ?? .lilac
        var temp = store.duplicate(base)
        temp.background = existing.background
        temp.text = existing.text
        temp.title = existing.title
        temp.hotCard = existing.hotCard
        temp.bubble = existing.bubble
        temp.footer = existing.footer
        temp.isDark = existing.isDark
        temp.name = existing.name + " 副本"
        store.update(temp)
        let overlay = ReaderThemeOverlayStore.shared.overlay(
            for: CustomReaderThemeStore.themeRaw(for: existing.id))
        if !overlay.isEmpty {
            ReaderThemeOverlayStore.shared.update(
                overlay, for: CustomReaderThemeStore.themeRaw(for: temp.id))
        }
        return temp
    }

    /// 把当前生效主题复制一份“我的主题”出来（带 overlay）。
    private static func duplicateCurrentTheme(kind: String = "reader") -> CustomReaderTheme {
        let store = CustomReaderThemeStore.shared
        let raw = currentThemeRaw(kind: kind)
        if let id = CustomReaderThemeStore.id(from: raw), let existing = store.theme(id: id) {
            return duplicateCustomTheme(existing)
        }
        let builtin = ReaderTheme(rawValue: raw) ?? .lilac
        let created = store.duplicate(builtin)
        let overlay = ReaderThemeOverlayStore.shared.overlay(for: raw)
        if !overlay.isEmpty {
            ReaderThemeOverlayStore.shared.update(
                overlay, for: CustomReaderThemeStore.themeRaw(for: created.id))
        }
        return created
    }

    private static func copyTheme(arguments: [String: Any]) throws -> [String: Any] {
        let id = try requiredString(arguments, "id")
        let kind = try themeKind(arguments)
        let store = CustomReaderThemeStore.shared
        let created: CustomReaderTheme
        if let customId = CustomReaderThemeStore.id(from: id), let existing = store.theme(id: customId) {
            created = duplicateCustomTheme(existing)
        } else if let builtin = ReaderTheme(rawValue: id) {
            created = store.duplicate(builtin)
            let overlay = ReaderThemeOverlayStore.shared.overlay(for: id)
            if !overlay.isEmpty {
                ReaderThemeOverlayStore.shared.update(
                    overlay, for: CustomReaderThemeStore.themeRaw(for: created.id))
            }
        } else {
            throw MCPToolError.message("没有这个主题：\(id)，先调 theme_list 看可用的 id")
        }
        let raw = CustomReaderThemeStore.themeRaw(for: created.id)
        if kind == "app" {
            UserDefaults.standard.set(raw, forKey: "app.theme")
            ReaderThemeOverlayStore.shared.syncBinding(
                changedTo: raw, isAppSide: true)
        }
        return ["ok": true, "kind": kind,
                "theme": themeInfo(raw: raw, kind: kind)]
    }

    /// 主题预览：colors 和/或 css + variables 临时生成主题并应用，
    /// 引擎展开各区域求值（警告随截图返回），截图后恢复原主题、
    /// 删临时主题与临时 overlay，不改用户当前选中。
    private static func testThemeCSS(arguments: [String: Any]) async throws -> MCPToolResult {
        var cleaned: [String: String] = [:]
        if let colors = arguments["colors"] {
            guard let dict = colors as? [String: String] else {
                throw MCPToolError.message("colors 要传对象，key：background / text / title / hotCard / bubble / footer")
            }
            cleaned = try cleanColors(dict)
        }
        var cssPatch: [String: String] = [:]
        var warnings: [String] = []
        if let css = arguments["css"] {
            guard let dict = css as? [String: Any] else {
                throw MCPToolError.message("css 要传对象：区域名→CSS 字符串")
            }
            let cleanedPatch = try cleanCSSPatch(dict, field: "css")
            for (region, value) in cleanedPatch.patch {
                if let value { cssPatch[region] = value }
            }
            warnings += cleanedPatch.warnings
        }
        guard !cleaned.isEmpty || !cssPatch.isEmpty else {
            throw MCPToolError.message("缺少参数：colors 和/或 css 至少传一项")
        }
        var variables: [String: String] = [:]
        if let rawVariables = arguments["variables"] as? [String: Any] {
            for (key, value) in rawVariables {
                if let text = value as? String { variables[key] = text }
                else if let number = value as? NSNumber {
                    variables[key] = number.stringValue
                } else if let bool = value as? Bool {
                    variables[key] = bool ? "1" : "0"
                }
            }
        }
        // 引擎展开各区域求值：整体样式 + 警告，证明 CSS 真被消费求值。
        var evaluated: [String: Any] = [:]
        var evaluatedParts: [String: Any] = [:]
        let dark = themeMode == "night"
        for (regionRaw, css) in cssPatch {
            guard let region = ReaderCSSRegion(rawValue: regionRaw) else { continue }
            let sheet = ReaderCSSSheet.parse(css, region: region)
            warnings += sheet.warnings.map { "\(regionRaw)：\($0)" }
            let context = ReaderCSSContext(
                text: variables["text"] ?? "",
                count: Int(variables["count"] ?? "") ?? 0,
                index: Int(variables["index"] ?? "") ?? 0,
                total: Int(variables["total"] ?? "") ?? 1,
                dark: dark,
                width: Double(UIScreen.main.bounds.width),
                height: Double(UIScreen.main.bounds.height),
                pageMode: variables["pageMode"] ?? "curl",
                extra: variables,
                region: region.rawValue, part: "")
            let style = sheet.resolve(part: nil, context: context,
                                      baseFontSize: 16)
            evaluated[regionRaw] = style.values.filter {
                !$0.key.hasPrefix("-panghu-")
            }
            // 优化4：注册表子选择器逐个求值（只报非空），
            // .menu .item/[part=item] 这类分区域写法在
            // evaluatedParts 里能核对，不只看整体。
            var partStyles: [String: Any] = [:]
            for partName in region.partNames {
                let partStyle = sheet.resolve(part: partName,
                                              context: context,
                                              baseFontSize: 16)
                let values = partStyle.values.filter {
                    !$0.key.hasPrefix("-panghu-")
                }
                if !values.isEmpty { partStyles[partName] = values }
            }
            if !partStyles.isEmpty {
                evaluatedParts[regionRaw] = partStyles
            }
        }
        let previousRaw = currentThemeRaw(kind: "reader")
        var temp = duplicateCurrentTheme()
        temp.name = "MCP 预览"
        if let value = cleaned["background"] { temp.background = value }
        if let value = cleaned["text"] { temp.text = value }
        if let value = cleaned["title"] { temp.title = value }
        if let value = cleaned["hotCard"] { temp.hotCard = value }
        if let value = cleaned["bubble"] { temp.bubble = value }
        if let value = cleaned["footer"] { temp.footer = value }
        CustomReaderThemeStore.shared.update(temp)
        let tempRaw = CustomReaderThemeStore.themeRaw(for: temp.id)
        if !cssPatch.isEmpty {
            var overlay = ReaderThemeOverlayStore.shared.overlay(for: tempRaw)
            for (region, css) in cssPatch { overlay.dayCSS[region] = css }
            ReaderThemeOverlayStore.shared.update(overlay, for: tempRaw)
        }
        UserDefaults.standard.set(tempRaw, forKey: "reader.theme")
        defer {
            // 先恢复选中，再删临时主题与 overlay（顺序不能反）。
            UserDefaults.standard.set(previousRaw, forKey: "reader.theme")
            ReaderThemeOverlayStore.shared.deleteOverlay(for: tempRaw)
            CustomReaderThemeStore.shared.delete(id: temp.id)
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        let shot = try screenshot()
        var content = shot.content
        let report: [String: Any] = [
            "colors": cleaned, "cssRegions": Array(cssPatch.keys).sorted(),
            "evaluated": evaluated, "evaluatedParts": evaluatedParts,
            "warnings": warnings,
            "restoredTheme": previousRaw,
        ]
        if let index = content.firstIndex(where: { ($0["type"] as? String) == "text" }) {
            content[index] = ["type": "text",
                "text": "主题预览截图（已恢复原主题 \(previousRaw)，预览没有保存；要保存请调 theme_update）：\(businessJSON(report))"]
        }
        return MCPToolResult(content: content, isError: false)
    }

    // MARK: - 书源

    private static func sourceList(server: MCPServer) async throws -> [String: Any] {
        if let session = server.session, !session.localMode, let client = session.client {
            let rows = try await client.sourceList()
            let list = rows.map { row -> [String: Any] in
                ["id": row.bookSourceUrl, "name": row.bookSourceName, "group": row.bookSourceGroup,
                 "bundle": row.bundle, "enabled": row.enabled, "type": row.type,
                 "invalid": row.invalid, "hasKey": row.hasKey, "requiresKey": row.requiresKey]
            }
            return ["ok": true, "mode": "backend", "sources": list, "total": list.count]
        }
        if server.session?.localMode == true {
            let store = OfflineSourceStore.shared
            let list = store.sources.map { source -> [String: Any] in
                ["id": source.bookSourceUrl, "name": source.name, "group": source.group,
                 "enabled": store.isEnabled(source),
                 "type": source.isWebViewSource ? "webview" : "rule",
                 "mediaType": source.mediaType]
            }
            return ["ok": true, "mode": "local", "sources": list, "total": list.count]
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    /// 书源 revision：定义规范 JSON 的哈希，source_put 带回防覆盖。
    private static func sourceRevision(_ source: Any) -> String {
        if let dict = source as? [String: Any] {
            return modulesRevision(canonicalJSON([dict]))
        }
        if let text = source as? String {
            return modulesRevision(text)
        }
        return modulesRevision(String(describing: source))
    }

    private static func currentSourceObject(
        id: String, server: MCPServer
    ) async throws -> (mode: String, object: Any) {
        if let session = server.session, !session.localMode, let client = session.client {
            return ("backend", try await client.bookSourceRaw(url: id))
        }
        if server.session?.localMode == true {
            guard let source = OfflineSourceStore.shared.sources.first(where: { $0.bookSourceUrl == id }) else {
                throw MCPToolError.message("本地没有这个书源：\(id)")
            }
            if let data = source.rawJSON.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) {
                return ("local", object)
            }
            return ("local", source.rawJSON)
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    private static func sourceGet(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let id = try requiredString(arguments, "id")
        let (mode, object) = try await currentSourceObject(id: id, server: server)
        var result: [String: Any] = ["ok": true, "mode": mode, "id": id,
                                     "revision": sourceRevision(object)]
        if object is String {
            result["sourceText"] = object
        } else {
            result["source"] = object
        }
        return result
    }

    private static func sourcePut(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let dryRun = (arguments["dryRun"] as? Bool) ?? false
        // 开关：{id, enabled}，两种模式都支持。
        if let enabled = arguments["enabled"] as? Bool,
           let id = arguments["id"] as? String, !id.isEmpty {
            if dryRun {
                return ["ok": true, "dryRun": true, "valid": true,
                        "id": id, "enabled": enabled]
            }
            if let session = server.session, !session.localMode, let client = session.client {
                try await client.setSourceEnabled(url: id, enabled: enabled)
                return ["ok": true, "mode": "backend", "id": id, "enabled": enabled]
            }
            if server.session?.localMode == true {
                guard let source = OfflineSourceStore.shared.sources.first(where: { $0.bookSourceUrl == id }) else {
                    throw MCPToolError.message("本地没有这个书源：\(id)")
                }
                OfflineSourceStore.shared.setEnabled(source, enabled: enabled)
                return ["ok": true, "mode": "local", "id": id, "enabled": enabled]
            }
            throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
        }
        // 完整定义：{source, revision?, dryRun?}。带 id 时先核 revision
        // 防覆盖；后端直接保存，本地按导入处理为新书源（边界如实 note）。
        if let source = arguments["source"] as? [String: Any] {
            guard let sourceUrl = source["bookSourceUrl"] as? String,
                  !sourceUrl.isEmpty else {
                throw MCPToolError.message("书源定义缺 bookSourceUrl")
            }
            let targetId = (arguments["id"] as? String).flatMap {
                $0.isEmpty ? nil : $0
            } ?? sourceUrl
            if let revision = arguments["revision"] as? String,
               !revision.isEmpty {
                let (_, current) = try await currentSourceObject(
                    id: targetId, server: server)
                guard revision == sourceRevision(current) else {
                    throw MCPToolError.message("revision 已过期（书源已被改过），请重新调 source_get 拿最新 revision")
                }
            }
            if dryRun {
                return ["ok": true, "dryRun": true, "valid": true,
                        "id": targetId,
                        "revision": sourceRevision(source),
                        "note": server.session?.localMode == true
                            ? "本地模式保存时按导入处理为新书源，不覆盖已有书源"
                            : "后端模式保存时直接覆盖该书源定义"]
            }
            if let session = server.session, !session.localMode, let client = session.client {
                try await client.saveBookSourceRaw(json: source)
                return ["ok": true, "mode": "backend", "saved": true,
                        "id": targetId, "revision": sourceRevision(source)]
            }
            if server.session?.localMode == true {
                guard let data = try? JSONSerialization.data(withJSONObject: source),
                      let text = String(data: data, encoding: .utf8) else {
                    throw MCPToolError.message("书源定义转不成 JSON")
                }
                let item = try LocalSourcesStore.shared.importText(text)
                OfflineSourceStore.shared.reload()
                return ["ok": true, "mode": "local", "imported": item.name,
                        "id": targetId, "revision": sourceRevision(source),
                        "note": "本地模式下以导入方式保存为新书源，不覆盖已有书源；revision 只防误覆盖校验，不保证原地更新"]
            }
            throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
        }
        throw MCPToolError.message("请传 {id, enabled} 开关书源，或 {source, revision} 保存完整书源定义")
    }

    // MARK: - 模块（替换规则 / RSS 订阅源）

    /// 五期真模块为默认 kind；replaceRules / rssSources 保留旧映射兼容。
    /// revision 是列表规范 JSON 的 SHA-256 前 16 位，内容一变就变；保存时对不上就拒绝（防覆盖）。
    private enum ModuleKind: String {
        case sourceModules, replaceRules, rssSources
    }

    private struct ModuleReplaceRule {
        var name: String
        var pattern: String
        var replacement: String
        var isRegex: Bool

        var json: [String: Any] {
            ["name": name, "pattern": pattern, "replacement": replacement, "isRegex": isRegex]
        }
    }

    private struct ModuleRssSource {
        var url: String
        var name: String
        var group: String

        var json: [String: Any] {
            ["url": url, "name": name, "group": group]
        }
    }

    private static func moduleKind(_ arguments: [String: Any]) throws -> ModuleKind {
        let kind = ((arguments["kind"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case "", "modules", "sourceModules", "cay":
            return .sourceModules
        case "replaceRules":
            return .replaceRules
        case "rssSources":
            return .rssSources
        default:
            throw MCPToolError.message("未知的 kind：\(kind)，可选 modules（真模块，默认）/ replaceRules（替换规则）/ rssSources（RSS 订阅源）")
        }
    }

    private static func canonicalJSON(_ items: [[String: Any]]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: items, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    private static func modulesRevision(_ canonical: String) -> String {
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    private static func modulesGet(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        switch try moduleKind(arguments) {
        case .sourceModules:
            let store = SourceModuleStore.shared
            let items = store.modules.map(\.jsonObject)
            return ["ok": true, "kind": "modules", "modules": items, "total": items.count,
                    "revision": store.listRevision]
        case .replaceRules:
            let rules = try await currentReplaceRules(server: server)
            let items = rules.map(\.json)
            return ["ok": true, "kind": "replaceRules", "modules": items, "total": items.count,
                    "revision": modulesRevision(canonicalJSON(items))]
        case .rssSources:
            let feeds = try await currentRssSources(server: server)
            let items = feeds.map(\.json)
            return ["ok": true, "kind": "rssSources", "modules": items, "total": items.count,
                    "revision": modulesRevision(canonicalJSON(items))]
        }
    }

    private static func currentReplaceRules(server: MCPServer) async throws -> [ModuleReplaceRule] {
        if let session = server.session, !session.localMode, let client = session.client {
            return try await client.replaceRules().map {
                ModuleReplaceRule(name: $0.name, pattern: $0.pattern, replacement: $0.replacement, isRegex: $0.isRegex)
            }
        }
        if server.session?.localMode == true {
            return LocalReplaceRulesStore.shared.rules.map {
                ModuleReplaceRule(name: $0.name, pattern: $0.pattern, replacement: $0.replacement, isRegex: $0.isRegex)
            }
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    private static func currentRssSources(server: MCPServer) async throws -> [ModuleRssSource] {
        if let session = server.session, !session.localMode, let client = session.client {
            return try await client.rssSources().map {
                ModuleRssSource(url: $0.sourceUrl, name: $0.sourceName, group: $0.sourceGroup)
            }
        }
        if server.session?.localMode == true {
            let store = LocalRssStore.shared
            return store.feedURLs.map { ModuleRssSource(url: $0, name: "", group: store.group(for: $0)) }
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    private static func modulesPut(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let kind = try moduleKind(arguments)
        let dryRun = (arguments["dryRun"] as? Bool) ?? false
        guard let rawModules = arguments["modules"] as? [[String: Any]] else {
            throw MCPToolError.message("缺少参数：modules（完整数组，[] 表示清空）")
        }
        switch kind {
        case .sourceModules:
            let modules = try validateSourceModules(rawModules)
            let store = SourceModuleStore.shared
            if !dryRun { try checkRevision(arguments, current: store.listRevision) }
            if dryRun {
                return ["ok": true, "kind": "modules", "dryRun": true, "valid": true,
                        "checked": modules.count]
            }
            store.replaceAll(modules)
            return ["ok": true, "kind": "modules", "saved": modules.count,
                    "revision": store.listRevision]
        case .replaceRules:
            let rules = try validateReplaceRules(rawModules)
            let current = try await currentReplaceRules(server: server)
            let currentRevision = modulesRevision(canonicalJSON(current.map(\.json)))
            if !dryRun { try checkRevision(arguments, current: currentRevision) }
            if dryRun {
                return ["ok": true, "kind": "replaceRules", "dryRun": true, "valid": true, "checked": rules.count]
            }
            try await saveReplaceRules(rules, previous: current, server: server)
            let revision = modulesRevision(canonicalJSON(rules.map(\.json)))
            return ["ok": true, "kind": "replaceRules", "saved": rules.count, "revision": revision]
        case .rssSources:
            let feeds = try validateRssSources(rawModules)
            let current = try await currentRssSources(server: server)
            let currentRevision = modulesRevision(canonicalJSON(current.map(\.json)))
            if !dryRun { try checkRevision(arguments, current: currentRevision) }
            if dryRun {
                return ["ok": true, "kind": "rssSources", "dryRun": true, "valid": true, "checked": feeds.count]
            }
            try await saveRssSources(feeds, previous: current, server: server)
            let revision = modulesRevision(canonicalJSON(feeds.map(\.json)))
            return ["ok": true, "kind": "rssSources", "saved": feeds.count, "revision": revision]
        }
    }

    private static func validateSourceModules(_ raw: [[String: Any]]) throws -> [SourceModule] {
        guard raw.count <= 200 else {
            throw MCPToolError.message("模块太多（最多 200 个）")
        }
        let data = try JSONSerialization.data(withJSONObject: raw)
        guard data.count <= SourceModuleStore.maxImportBytes else {
            throw MCPToolError.message("模块列表超过 2MB")
        }
        let modules: [SourceModule]
        do {
            modules = try JSONDecoder().decode([SourceModule].self, from: data)
        } catch {
            throw MCPToolError.message("模块格式不对：\(error.localizedDescription)")
        }
        let errors = SourceModule.validationErrors(for: modules)
        if let first = errors.first {
            throw MCPToolError.message(first)
        }
        return modules
    }

    private static func checkRevision(_ arguments: [String: Any], current: String) throws {
        guard let revision = arguments["revision"] as? String, !revision.isEmpty else {
            throw MCPToolError.message("缺少参数：revision，请先调 modules_get 拿当前 revision 再保存（防覆盖）")
        }
        guard revision == current else {
            throw MCPToolError.message("revision 已过期（内容已被改过），请重新调 modules_get 拿最新 revision")
        }
    }

    private static func validateReplaceRules(_ raw: [[String: Any]]) throws -> [ModuleReplaceRule] {
        guard raw.count <= 500 else {
            throw MCPToolError.message("规则太多（最多 500 条）")
        }
        var seen = Set<String>()
        return try raw.map { item in
            guard let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                throw MCPToolError.message("替换规则缺名字（name）")
            }
            guard seen.insert(name).inserted else {
                throw MCPToolError.message("替换规则名字重复：\(name)")
            }
            guard let pattern = item["pattern"] as? String, !pattern.isEmpty else {
                throw MCPToolError.message("替换规则「\(name)」缺 pattern")
            }
            let replacement = (item["replacement"] as? String) ?? ""
            let isRegex = (item["isRegex"] as? Bool) ?? true
            if isRegex {
                do {
                    _ = try NSRegularExpression(pattern: pattern)
                } catch {
                    throw MCPToolError.message("替换规则「\(name)」的正则编不过：\(error.localizedDescription)")
                }
            }
            return ModuleReplaceRule(name: name, pattern: pattern, replacement: replacement, isRegex: isRegex)
        }
    }

    private static func validateRssSources(_ raw: [[String: Any]]) throws -> [ModuleRssSource] {
        guard raw.count <= 200 else {
            throw MCPToolError.message("订阅源太多（最多 200 个）")
        }
        var seen = Set<String>()
        return try raw.map { item in
            var url = ((item["url"] as? String) ?? (item["sourceUrl"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else {
                throw MCPToolError.message("RSS 订阅源缺 url")
            }
            if !url.contains("://") { url = "https://" + url }
            guard let parsed = URL(string: url),
                  let scheme = parsed.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  parsed.host != nil else {
                throw MCPToolError.message("RSS 地址不对：\(url)，请用 http/https 地址")
            }
            guard seen.insert(url).inserted else {
                throw MCPToolError.message("RSS 地址重复：\(url)")
            }
            let name = ((item["name"] as? String) ?? (item["sourceName"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let group = ((item["group"] as? String) ?? (item["sourceGroup"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return ModuleRssSource(url: url, name: name, group: group)
        }
    }

    private static func saveReplaceRules(_ rules: [ModuleReplaceRule], previous: [ModuleReplaceRule], server: MCPServer) async throws {
        if let session = server.session, !session.localMode, let client = session.client {
            // 后端 saveReplaceRules 是逐条 upsert，不是全量替换：先删掉不在新列表里的，再逐条保存。
            let removed = Set(previous.map(\.name)).subtracting(rules.map(\.name))
            if !removed.isEmpty {
                try await client.deleteReplaceRules(names: Array(removed))
            }
            for rule in rules {
                try await client.saveReplaceRule(name: rule.name, pattern: rule.pattern,
                                                 replacement: rule.replacement, isRegex: rule.isRegex)
            }
            return
        }
        if server.session?.localMode == true {
            LocalReplaceRulesStore.shared.replaceAll(rules.map {
                LocalReplaceRule(id: $0.name, name: $0.name, pattern: $0.pattern,
                                 replacement: $0.replacement, isRegex: $0.isRegex)
            })
            return
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    private static func saveRssSources(_ feeds: [ModuleRssSource], previous: [ModuleRssSource], server: MCPServer) async throws {
        if let session = server.session, !session.localMode, let client = session.client {
            let removed = Set(previous.map(\.url)).subtracting(feeds.map(\.url))
            if !removed.isEmpty {
                try await client.deleteRssSources(Array(removed))
            }
            for feed in feeds {
                try await client.saveRssSource(sourceUrl: feed.url,
                                               name: feed.name.isEmpty ? feed.url : feed.name,
                                               group: feed.group)
            }
            return
        }
        if server.session?.localMode == true {
            // 本地只存地址 + 分组（名字是拉取后从订阅内容里来的，不存）：先清掉删掉的地址的分组，
            // 再写新分组、换地址，replaceFeedURLs 只刷新一次。
            let store = LocalRssStore.shared
            let removed = Set(previous.map(\.url)).subtracting(feeds.map(\.url))
            for url in removed {
                store.setGroup("", for: url)
            }
            for feed in feeds {
                store.setGroup(feed.group, for: feed.url)
            }
            store.replaceFeedURLs(feeds.map(\.url))
            return
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    // MARK: - 素材与截图

    private static func putAsset(arguments: [String: Any]) throws -> [String: Any] {
        let name = try requiredString(arguments, "name")
        let data = try requiredString(arguments, "data")
        // 先解一次：既验 base64，也给 useAs=readerBackground 复用同一份字节。
        let cleaned = data.trimmingCharacters(in: .whitespacesAndNewlines)
        let base64Part: String
        if let comma = cleaned.firstIndex(of: ","),
           cleaned.hasPrefix("data:"),
           cleaned[..<comma].contains(";base64") {
            base64Part = String(cleaned[cleaned.index(after: comma)...])
        } else {
            base64Part = cleaned
        }
        let bytes = Data(base64Encoded: base64Part, options: [.ignoreUnknownCharacters])
        if (arguments["useAs"] as? String) == "readerBackground" {
            guard let bytes, UIImage(data: bytes) != nil else {
                throw MCPToolError.message("这张图解不出来，不能当阅读背景")
            }
        }
        let saved = try MCPAssetStore.put(name: name, data: data)
        var result: [String: Any] = ["ok": true, "name": saved.name, "size": saved.size,
                                     "reference": saved.reference,
                                     "renamed": saved.name != name]
        if saved.name != name {
            result["requestedName"] = name
            result["note"] = "同名素材已存在，已改名保存，引用请用 reference"
        }
        if (arguments["useAs"] as? String) == "readerBackground", let bytes {
            result["appliedAsReaderBackground"] = ReaderBackgroundStore.shared.save(bytes)
        }
        return result
    }

    private static func screenshot() throws -> MCPToolResult {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) else {
            throw MCPToolError.message("找不到当前窗口（App 可能在后台）")
        }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let data = image.pngData() else {
            throw MCPToolError.message("截图编码失败")
        }
        return .image(pngBase64: data.base64EncodedString(),
                      text: "当前界面截图（\(Int(window.bounds.width))×\(Int(window.bounds.height))）")
    }
}
