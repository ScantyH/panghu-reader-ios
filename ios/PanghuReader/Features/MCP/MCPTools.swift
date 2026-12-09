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
}

/// MCP 工具层（1.9.105，第 21 条）：16 个工具，先做最有用的子集。
/// 模块读写、书源测试等模板工具不在这一版，留给后面版本。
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
        Definition(name: "app_open", description: "打开指定页面。page：shelf（书架）/ explore（发现）/ stats（统计）/ me（我的）/ settings（设置，即我的页）/ mcp（AI 在线调试页）/ read（阅读器）。read 传 bookUrl 打开那本书，不传打开继续阅读的书；chapterIndex 从 0 开始。",
                   inputSchema: ["type": "object",
                                 "properties": ["page": ["type": "string", "description": "页面名"],
                                                "bookUrl": ["type": "string", "description": "要打开的书（app_search 返回的 bookUrl）"],
                                                "chapterIndex": ["type": "integer", "description": "指定章节，从 0 开始"]],
                                 "required": ["page"]]),
        Definition(name: "app_state", description: "读取当前状态：后端/本地模式、选中 Tab、MCP 状态、版本。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "app_switches", description: "列出可控制的布尔开关：阅读常亮、亮度条、页码、菜单项、听书开关等。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "app_set_switch", description: "按 key 设置一个布尔开关。听书开关下次开始听书时生效。",
                   inputSchema: ["type": "object",
                                 "properties": ["key": ["type": "string", "description": "开关 key（先调 app_switches 看实际 key）"],
                                                "enabled": ["type": "boolean", "description": "true 开 / false 关"]],
                                 "required": ["key", "enabled"]]),
        Definition(name: "app_set_option", description: "设置枚举/数值选项：翻页方式 reader.turnMode（curl/slide/cover/fold/vertical/ripple/fade/scroll/none）、进度显示 reader.menu.progressMode（book/chapter/hidden）、加载动画 reader.loadingStyle（pulse/none）、加载大小 reader.loadingSize（0.5–2）、加载速度 reader.loadingSpeed（0.25–3）。",
                   inputSchema: ["type": "object",
                                 "properties": ["key": ["type": "string"], "value": ["type": ["string", "number"], "description": "选项值"]],
                                 "required": ["key", "value"]]),
        Definition(name: "theme_list", description: "列出阅读主题：19 套成品 + 我的主题，含当前选中。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "theme_get", description: "读取当前阅读主题的六个颜色（背景/正文/标题/热评卡/段评气泡/页脚·进度）。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "theme_update", description: "改当前阅读主题的颜色（#RRGGBB）。改内置主题时会自动复制一份“我的主题”再改；颜色立即生效。",
                   inputSchema: ["type": "object",
                                 "properties": ["colors": ["type": "object", "description": "要改的颜色，key：background / text / title / hotCard / bubble / footer"]],
                                 "required": ["colors"]]),
        Definition(name: "theme_select", description: "切换阅读主题：传成品 rawValue 或自定义主题的 custom:<id>。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "主题 id"]],
                                 "required": ["id"]]),
        Definition(name: "source_list", description: "列出书源：id（书源地址）、名称、分组、是否启用、类型。",
                   inputSchema: ["type": "object", "properties": [:]]),
        Definition(name: "source_get", description: "读取一个书源的完整定义。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "书源地址"]],
                                 "required": ["id"]]),
        Definition(name: "source_put", description: "写书源：传 {id, enabled} 开关书源；传 {source} 保存完整书源定义（后端模式直接保存，本地模式按导入处理为新书源）。",
                   inputSchema: ["type": "object",
                                 "properties": ["id": ["type": "string", "description": "书源地址"],
                                                "enabled": ["type": "boolean", "description": "启用/停用"],
                                                "source": ["type": "object", "description": "完整书源定义 JSON"]]]),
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
    ]

    static func isKnownTool(_ name: String) -> Bool {
        definitions.contains { $0.name == name }
    }

    static func businessJSON(_ json: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    // MARK: - 调试指南（resources/read 与 mcp_help 共用）

    static let guideText = """
    # 胖虎阅读 MCP 调试指南

    胖虎阅读 1.9.105 内置 MCP 服务（局域网 HTTP，Streamable HTTP，无会话 JSON 响应）。

    ## 连接
    - 入口：App「我的」→「服务器」→「AI 在线调试」，打开「允许 AI 连接」。
    - 地址：http://<本机局域网 IP>:8765/mcp，请求头 Authorization: Bearer <令牌>。
    - 令牌每次开启重新生成，关闭即失效；重置后旧配置立即失效。
    - 只在局域网监听，不上公网；调试时保持 App 在前台；进后台会暂停监听，回到前台恢复。

    ## 协议
    - JSON-RPC 2.0 over HTTP POST /mcp；支持 2025-11-25 / 2025-06-18 / 2025-03-26。
    - 通知（无 id）回 HTTP 202；GET/DELETE 回 405；令牌不对回 401；带 Origin 的浏览器请求回 403。
    - 工具结果在 result.content 里 type:"text" 的 text 字符串中，是业务 JSON（再解析一次）；app_screenshot 返回 PNG 图片块。
    - 工具串行执行：已有工具在跑时新调用返回“请稍后再试”；initialize / tools/list / ping 不受影响。

    ## 工具
    - app_search {query, sourceId?, limit?}：搜书（后端走 SSE，本地走规则源快速通道）。结果会记下来，供 app_open 用 bookUrl 打开。
    - app_open {page, bookUrl?, chapterIndex?}：打开页面。page：shelf / explore / stats / me / settings / mcp / read。read 不传 bookUrl 时打开继续阅读的书。
    - app_state {}：当前模式、选中 Tab、MCP 状态、版本。
    - app_switches {} / app_set_switch {key, enabled}：布尔开关（阅读常亮、亮度条、页码、菜单项、听书跟读等）。听书开关下次开始听书时生效。
    - app_set_option {key, value}：翻页方式（curl/slide/cover/fold/vertical/ripple/fade/scroll/none）、进度显示（book/chapter/hidden）、加载动画（pulse/none、大小、速度）。
    - theme_list {} / theme_get {} / theme_select {id} / theme_update {colors}：阅读主题。改内置主题的颜色会自动复制一份“我的主题”再改；颜色用 #RRGGBB。
    - source_list {} / source_get {id} / source_put {id, enabled} 或 {source}：书源列表、详情、开关、保存完整定义（本地模式下传完整定义按导入处理）。
    - asset_put {name, data, useAs?}：上传素材（base64 或 data: 地址，≤5 MiB），返回 url(asset:名称)；useAs 传 readerBackground 时同时设为阅读背景。
    - app_screenshot {}：当前界面 PNG。
    - mcp_help {}：本指南。

    ## 不支持的操作
    - 没有任意点击、滑动、输入、读界面控件树、增删书架、发评论、登录、控制播放的操作；没有模块读写与书源测试（后续版本补）。
    """

    // MARK: - 分发

    static func call(name: String, arguments: [String: Any], server: MCPServer) async throws -> MCPToolResult {
        switch name {
        case "app_search": return .text(try await search(arguments: arguments, server: server))
        case "app_open": return .text(try await open(arguments: arguments, server: server))
        case "app_state": return .text(state(server: server))
        case "app_switches": return .text(switches())
        case "app_set_switch": return .text(try setSwitch(arguments: arguments))
        case "app_set_option": return .text(try setOption(arguments: arguments))
        case "theme_list": return .text(themeList())
        case "theme_get": return .text(["ok": true, "theme": currentThemeInfo()])
        case "theme_update": return .text(try updateTheme(arguments: arguments))
        case "theme_select": return .text(try selectTheme(arguments: arguments))
        case "source_list": return .text(try await sourceList(server: server))
        case "source_get": return .text(try await sourceGet(arguments: arguments, server: server))
        case "source_put": return .text(try await sourcePut(arguments: arguments, server: server))
        case "asset_put": return .text(try putAsset(arguments: arguments))
        case "app_screenshot": return try screenshot()
        case "mcp_help": return .text(["ok": true, "text": guideText])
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
        let deadline = Date().addingTimeInterval(60)
        while !finished, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        // 去重（同一书源同一地址只留一条），截断到 limit。
        var seen = Set<String>()
        let unique = collected.filter { seen.insert("\($0.origin)::\($0.bookUrl)").inserted }
        let page = Array(unique.prefix(limit))
        server.lastSearchBooks = page.map {
            MCPBookRef(book: $0.asBook, localBook: nil, bookUrl: $0.bookUrl, name: $0.name)
        }
        return ["ok": true, "mode": "backend",
                "books": page.map { searchHitJSON($0) },
                "total": page.count, "truncated": unique.count > limit,
                "timedOut": !finished, "sourceErrors": sourceErrors]
    }

    /// 本地模式：规则源快速通道（只支持 JSON API 类书源，其余返回空）。
    /// 顺序跑、45 秒总预算，避免多源并发把主线程占满。
    private static func searchLocal(query: String, sourceId: String?, limit: Int, server: MCPServer) async -> [String: Any] {
        var sources = OfflineSourceStore.shared.enabledSources
        if let sourceId {
            sources = sources.filter { $0.bookSourceUrl == sourceId }
        }
        guard !sources.isEmpty else {
            return ["ok": false, "error": sourceId == nil ? "本地没有可用的书源" : "本地没有这个书源：\(sourceId!)"]
        }
        var collected: [OfflineSearchBook] = []
        let deadline = Date().addingTimeInterval(45)
        for source in sources.prefix(6) {
            if Date() > deadline || collected.count >= limit { break }
            if let found = await NativeRuleSearch.search(source: source, keyword: query) {
                collected.append(contentsOf: found)
            }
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

    // MARK: - 打开页面

    private static func open(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        guard let page = arguments["page"] as? String else {
            throw MCPToolError.message("缺少参数：page，可选 shelf / explore / stats / me / settings / mcp / read")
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
        case "mcp":
            navigator.openMCPSettings()
            return ["ok": true, "page": "mcp", "status": "displayed"]
        case "read":
            return try await openReader(arguments: arguments, server: server)
        default:
            throw MCPToolError.message("未知的页面：\(page)，可选 shelf / explore / stats / me / settings / mcp / read")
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
        return ["ok": true,
                "mode": server.session?.localMode == true ? "local" : "backend",
                "signedIn": server.session != nil,
                "selectedTab": tab, "tab": tabNames[safe: tab] ?? "?",
                "app": ["version": version, "build": build],
                "mcp": mcp]
    }

    // MARK: - 开关

    private static let boolSwitches: [MCPBoolSwitch] = [
        MCPBoolSwitch(key: "reader.keepAwake", defaultsKey: "reader.screen.keepAwake", name: "阅读常亮", defaultValue: false),
        MCPBoolSwitch(key: "reader.showBrightness", defaultsKey: "reader.screen.showBrightness", name: "阅读时显示亮度条", defaultValue: true),
        MCPBoolSwitch(key: "reader.followSystemBrightness", defaultsKey: "reader.screen.followSystemBrightness", name: "跟随系统亮度", defaultValue: true),
        MCPBoolSwitch(key: "reader.hideHomeIndicator", defaultsKey: "reader.screen.hideHomeIndicator", name: "阅读时隐藏 Home 指示条", defaultValue: false),
        MCPBoolSwitch(key: "reader.hideStatusBar", defaultsKey: "reader.screen.hideStatusBar", name: "阅读时隐藏状态栏", defaultValue: false),
        MCPBoolSwitch(key: "reader.showPageHUD", defaultsKey: "reader.showPageHUD", name: "显示页码", defaultValue: true),
        MCPBoolSwitch(key: "reader.showPercentHUD", defaultsKey: "reader.showPercentHUD", name: "显示百分比", defaultValue: true),
        MCPBoolSwitch(key: "reader.menu.prevChapter", defaultsKey: "reader.menu.prevChapter", name: "菜单：上一章", defaultValue: true),
        MCPBoolSwitch(key: "reader.menu.toc", defaultsKey: "reader.menu.toc", name: "菜单：目录", defaultValue: true),
        MCPBoolSwitch(key: "reader.menu.appearance", defaultsKey: "reader.menu.appearance", name: "菜单：外观", defaultValue: true),
        MCPBoolSwitch(key: "reader.menu.settings", defaultsKey: "reader.menu.settings", name: "菜单：设置", defaultValue: true),
        MCPBoolSwitch(key: "reader.menu.nextChapter", defaultsKey: "reader.menu.nextChapter", name: "菜单：下一章", defaultValue: true),
        MCPBoolSwitch(key: "tts.followReading", defaultsKey: "tts.followReading", name: "听书：跟读高亮", defaultValue: true),
        MCPBoolSwitch(key: "tts.dialogueDistinction", defaultsKey: "tts.dialogueDistinction", name: "听书：对话区分音色", defaultValue: true),
        MCPBoolSwitch(key: "tts.prefetchNext", defaultsKey: "tts.prefetchNext", name: "听书：预载下一段", defaultValue: true),
        MCPBoolSwitch(key: "tts.skipSilence", defaultsKey: "tts.skipSilence", name: "听书：去静音", defaultValue: true),
        MCPBoolSwitch(key: "tts.continuousReading", defaultsKey: "tts.continuousReading", name: "听书：连续朗读下一章", defaultValue: true),
        MCPBoolSwitch(key: "tts.stopAtChapterEnd", defaultsKey: "tts.stopAtChapterEnd", name: "听书：本章结束停止", defaultValue: false),
    ]

    private static func switches() -> [String: Any] {
        let list = boolSwitches.map { item -> [String: Any] in
            let value = UserDefaults.standard.object(forKey: item.defaultsKey) as? Bool ?? item.defaultValue
            return ["key": item.key, "name": item.name, "value": value, "available": true]
        }
        return ["ok": true, "switches": list]
    }

    private static func setSwitch(arguments: [String: Any]) throws -> [String: Any] {
        let key = try requiredString(arguments, "key")
        guard let enabled = arguments["enabled"] as? Bool else {
            throw MCPToolError.message("缺少参数：enabled（true/false）")
        }
        guard let item = boolSwitches.first(where: { $0.key == key }) else {
            throw MCPToolError.message("没有这个开关：\(key)，先调 app_switches 看实际 key")
        }
        UserDefaults.standard.set(enabled, forKey: item.defaultsKey)
        var result: [String: Any] = ["ok": true, "key": key, "enabled": enabled]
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

    private static func themeInfo(of theme: CustomReaderTheme) -> [String: Any] {
        ["id": CustomReaderThemeStore.themeRaw(for: theme.id), "name": theme.name,
         "isDark": theme.isDark, "custom": true,
         "colors": ["background": theme.background, "text": theme.text, "title": theme.title,
                    "hotCard": theme.hotCard, "bubble": theme.bubble, "footer": theme.footer]]
    }

    private static func currentThemeInfo() -> [String: Any] {
        let raw = UserDefaults.standard.string(forKey: "reader.theme") ?? ReaderTheme.lilac.rawValue
        if let id = CustomReaderThemeStore.id(from: raw),
           let custom = CustomReaderThemeStore.shared.theme(id: id) {
            return themeInfo(of: custom)
        }
        let theme = ReaderTheme(rawValue: raw) ?? .lilac
        return ["id": theme.rawValue, "name": theme.name, "isDark": theme.isDark,
                "custom": false, "colors": builtinColors(of: theme)]
    }

    private static func themeList() -> [String: Any] {
        let current = UserDefaults.standard.string(forKey: "reader.theme") ?? ReaderTheme.lilac.rawValue
        var themes: [[String: Any]] = ReaderTheme.allCases.map {
            ["id": $0.rawValue, "name": $0.name, "isDark": $0.isDark, "builtin": true]
        }
        themes += CustomReaderThemeStore.shared.themes.map {
            ["id": CustomReaderThemeStore.themeRaw(for: $0.id), "name": $0.name,
             "isDark": $0.isDark, "builtin": false]
        }
        return ["ok": true, "current": current, "themes": themes]
    }

    private static func selectTheme(arguments: [String: Any]) throws -> [String: Any] {
        let id = try requiredString(arguments, "id")
        if let customId = CustomReaderThemeStore.id(from: id) {
            guard CustomReaderThemeStore.shared.theme(id: customId) != nil else {
                throw MCPToolError.message("没有这个自定义主题：\(id)")
            }
            UserDefaults.standard.set(id, forKey: "reader.theme")
            return ["ok": true, "current": id]
        }
        guard ReaderTheme(rawValue: id) != nil else {
            throw MCPToolError.message("没有这个主题：\(id)，先调 theme_list 看可用的 id")
        }
        UserDefaults.standard.set(id, forKey: "reader.theme")
        return ["ok": true, "current": id]
    }

    /// 改当前主题颜色；改内置主题时先复制一份“我的主题”再改（模板同款规矩）。
    private static func updateTheme(arguments: [String: Any]) throws -> [String: Any] {
        guard let colors = arguments["colors"] as? [String: String], !colors.isEmpty else {
            throw MCPToolError.message("缺少参数：colors（至少传一个颜色，key：background / text / title / hotCard / bubble / footer）")
        }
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
        let raw = UserDefaults.standard.string(forKey: "reader.theme") ?? ReaderTheme.lilac.rawValue
        var theme: CustomReaderTheme
        var copiedFrom: String?
        if let id = CustomReaderThemeStore.id(from: raw),
           let existing = CustomReaderThemeStore.shared.theme(id: id) {
            theme = existing
        } else {
            let builtin = ReaderTheme(rawValue: raw) ?? .lilac
            theme = CustomReaderThemeStore.shared.duplicate(builtin)
            UserDefaults.standard.set(CustomReaderThemeStore.themeRaw(for: theme.id), forKey: "reader.theme")
            copiedFrom = builtin.rawValue
        }
        if let value = cleaned["background"] { theme.background = value }
        if let value = cleaned["text"] { theme.text = value }
        if let value = cleaned["title"] { theme.title = value }
        if let value = cleaned["hotCard"] { theme.hotCard = value }
        if let value = cleaned["bubble"] { theme.bubble = value }
        if let value = cleaned["footer"] { theme.footer = value }
        CustomReaderThemeStore.shared.update(theme)
        var result: [String: Any] = ["ok": true, "theme": themeInfo(of: theme)]
        if let copiedFrom { result["copiedFrom"] = copiedFrom }
        return result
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

    private static func sourceGet(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        let id = try requiredString(arguments, "id")
        if let session = server.session, !session.localMode, let client = session.client {
            let raw = try await client.bookSourceRaw(url: id)
            return ["ok": true, "mode": "backend", "id": id, "source": raw]
        }
        if server.session?.localMode == true {
            guard let source = OfflineSourceStore.shared.sources.first(where: { $0.bookSourceUrl == id }) else {
                throw MCPToolError.message("本地没有这个书源：\(id)")
            }
            if let data = source.rawJSON.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) {
                return ["ok": true, "mode": "local", "id": id, "source": object]
            }
            return ["ok": true, "mode": "local", "id": id, "sourceText": source.rawJSON]
        }
        throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
    }

    private static func sourcePut(arguments: [String: Any], server: MCPServer) async throws -> [String: Any] {
        // 开关：{id, enabled}，两种模式都支持。
        if let enabled = arguments["enabled"] as? Bool,
           let id = arguments["id"] as? String, !id.isEmpty {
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
        // 完整定义：{source}，后端直接保存；本地按导入处理为新书源。
        if let source = arguments["source"] as? [String: Any] {
            if let session = server.session, !session.localMode, let client = session.client {
                try await client.saveBookSourceRaw(json: source)
                return ["ok": true, "mode": "backend", "saved": true]
            }
            if server.session?.localMode == true {
                guard let data = try? JSONSerialization.data(withJSONObject: source),
                      let text = String(data: data, encoding: .utf8) else {
                    throw MCPToolError.message("书源定义转不成 JSON")
                }
                let item = try LocalSourcesStore.shared.importText(text)
                OfflineSourceStore.shared.reload()
                return ["ok": true, "mode": "local", "imported": item.name,
                        "note": "本地模式下以导入方式保存为新书源，不覆盖已有书源"]
            }
            throw MCPToolError.message("请先在 App 内登录后端或进入本地模式")
        }
        throw MCPToolError.message("请传 {id, enabled} 开关书源，或 {source} 保存完整书源定义")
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
        var result: [String: Any] = ["ok": true, "name": saved.name, "size": saved.size, "reference": saved.reference]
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
