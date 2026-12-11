import Foundation
import SwiftUI

/// 六期：HTML 布局容器（照抄孤岛 §2.1 的行为面，皮走胖虎）。
///
/// 口径（与方案逐点对齐）：
/// - 25 个区域键，分应用组 / 阅读组；日 / 夜两套 documents。
/// - 区域值是 HTML 字符串；null（无此键）= 原生界面，空字符串 = 移除该
///   区域组件；「使用自定义布局」总开关关掉时全部回原生。
/// - HTML 是子集：容器 div/section/main/header/footer/article/aside、
///   文字 p/span/h1/h2/h3/label、hr、cay-spacer/br、cay-slot(name)、
///   cay-image、cay-book、数据容器 cay-data（内嵌 JS / script-src 远程
///   JS / 书源模块函数）+ 子组件 data/each/if/unless/{{绑定}}。
///   不跑网页 DOM / onclick / 普通 script；正文分页与系统导航沿用原生。
/// - 限制：单区域 ≤64KB、≤128 元素、≤8 层，超限校验报错且不保存；
///   解析失败 / 数据损坏一律回退原生界面，不白屏不崩。
/// - 插槽：同名插槽只出现一次（第二次起不渲染），未放入布局或
///   display:none 的插槽不显示，宿主传空内容的插槽不强显。
///
/// 本文件只放模型 / 解析 / 样式 / 数据提供器；渲染与编辑器在
/// Features/Layout/。新增类型一律 internal（跨文件引用，勿加 private，
/// 1.9.142 教训）；节点视图独立 struct 递归，防类型嵌套栈溢出。

// MARK: - 区域

enum LayoutArea: String, CaseIterable, Identifiable, Hashable {
    case shelf
    case shelfBooks
    case detail
    case detailSummary
    case explore
    case search
    case audio
    case audioMini
    case modulePage
    case bookRow
    case detailActions
    case detailDirectory
    case audioDirectory
    case videoDirectory
    case readerDirectory
    case detailChapter
    case audioChapter
    case videoChapter
    case readerChapter
    case directoryVolume
    case readerVolume
    case readerTop
    case readerBottom
    case comment
    case listenControls

    var id: String { rawValue }

    /// 阅读组（孤岛 readerLayouts）与应用组（layouts）的划分：
    /// 阅读器内出现的区域归阅读组，其余归应用组。两组共用同一份
    /// 日/夜 documents 存储，划分只用于编辑器分组展示。
    var isReaderGroup: Bool {
        switch self {
        case .readerDirectory, .readerChapter, .readerVolume,
             .readerTop, .readerBottom, .comment, .listenControls:
            return true
        default:
            return false
        }
    }

    var title: String {
        switch self {
        case .shelf: return "书架"
        case .shelfBooks: return "书架书籍区"
        case .detail: return "书籍详情"
        case .detailSummary: return "详情摘要"
        case .explore: return "发现"
        case .search: return "搜索"
        case .audio: return "有声书播放页"
        case .audioMini: return "有声书迷你卡"
        case .modulePage: return "模块页面"
        case .bookRow: return "书籍行/卡"
        case .detailActions: return "详情操作区"
        case .detailDirectory: return "详情目录"
        case .audioDirectory: return "有声书分集目录"
        case .videoDirectory: return "视频选集目录"
        case .readerDirectory: return "阅读器目录"
        case .detailChapter: return "详情章节行"
        case .audioChapter: return "有声书分集行"
        case .videoChapter: return "视频分集行"
        case .readerChapter: return "阅读器章节行"
        case .directoryVolume: return "目录分卷行"
        case .readerVolume: return "阅读器分卷行"
        case .readerTop: return "阅读器顶栏"
        case .readerBottom: return "阅读器底栏"
        case .comment: return "段评面板"
        case .listenControls: return "听书控制"
        }
    }

    /// 该区域宿主提供的插槽名（编辑器插入与预览示例共用一份口径；
    /// 宿主实际传的插槽以各页面 LayoutAreaHost 调用点为准）。
    var slotNames: [String] {
        switch self {
        case .shelf: return ["header", "continue", "groups", "books"]
        case .shelfBooks: return ["list"]
        case .detail: return ["header", "actions", "meta", "summary"]
        case .detailSummary: return ["summary"]
        case .explore: return ["header", "feed"]
        case .search: return ["results", "history", "footer"]
        case .audio: return ["cover", "progress", "controls", "directory"]
        case .audioMini: return ["card"]
        case .modulePage: return ["sections", "actions"]
        case .bookRow: return ["card", "cover", "title", "author", "progress"]
        case .detailActions: return ["actions"]
        case .detailDirectory, .audioDirectory, .videoDirectory,
             .readerDirectory:
            return ["list"]
        case .detailChapter, .audioChapter, .videoChapter, .readerChapter:
            return ["row", "title", "download"]
        case .directoryVolume, .readerVolume:
            return ["row", "title"]
        case .readerTop: return ["title", "bookmark", "more"]
        case .readerBottom: return ["progress", "menu"]
        case .comment: return ["header", "quote", "list"]
        case .listenControls: return ["paragraph", "progress", "controls"]
        }
    }

    static var appGroup: [LayoutArea] { allCases.filter { !$0.isReaderGroup } }
    static var readerGroup: [LayoutArea] { allCases.filter { $0.isReaderGroup } }
}

// MARK: - 文档与持久化

/// 一份布局配置：总开关 + 日/夜两套 documents。
/// 内部表示：字典里没有该键 = null = 原生；值为空串 = 移除组件；
/// 非空 = 自定义 HTML。导出 JSON 时把 25 个键全写出（null 明写），
/// 与孤岛 documents 形态一致，导入时缺键按 null 处理。
struct LayoutDocuments: Equatable {
    var enabled: Bool = true
    var day: [String: String] = [:]
    var night: [String: String] = [:]

    func document(area: LayoutArea, night: Bool) -> String? {
        guard enabled else { return nil }
        return (night ? self.night : day)[area.rawValue]
    }

    /// 夜间没单独设置时是否回落日间：不回落。孤岛日/夜是两套独立
    /// documents，夜间 null 就是夜间原生；要两边一样就两边都存。
    /// （编辑器提供「复制到另一套」。）
    mutating func setDocument(_ value: String?, area: LayoutArea, night: Bool) {
        if night {
            if let value { self.night[area.rawValue] = value }
            else { self.night.removeValue(forKey: area.rawValue) }
        } else {
            if let value { day[area.rawValue] = value }
            else { day.removeValue(forKey: area.rawValue) }
        }
    }

    var customizedCount: Int {
        Set(day.keys).union(night.keys).count
    }
}

enum LayoutContainerError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 布局配置存储：Application Support/PanghuReader/LayoutContainer/
/// layout.json，原子写；损坏时坏文件改名备份并回退原生（不崩）。
/// 备份恢复接口 exportData() / restore(data:) 与导入导出共用同一
/// JSON 形态：{format, version, enabled, day:{25键}, night:{25键}}。
@MainActor
final class LayoutContainerStore: ObservableObject {
    static let shared = LayoutContainerStore()

    static let formatName = "panghu-layout"
    static let formatVersion = 1
    /// 导入文件上限：25 区 × 日夜 × 64KB ≈ 3.2MB，留余量取 8MB。
    static let maxImportBytes = 8 * 1024 * 1024

    @Published private(set) var documents = LayoutDocuments()
    /// 最近一次保存/导入的提示（编辑器展示用），成功为 nil。
    @Published var lastMessage: String?

    private var folder: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(
            "PanghuReader/LayoutContainer", isDirectory: true)
    }
    private var fileURL: URL { folder.appendingPathComponent("layout.json") }

    private init() {
        load()
    }

    private func load() {
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return
        }
        do {
            documents = try Self.parse(data)
        } catch {
            // 损坏：备份坏文件、回退原生，不白屏不崩。
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = folder.appendingPathComponent(
                "layout-corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            documents = LayoutDocuments()
            Diagnostics.shared.record(
                "布局容器",
                "layout.json 损坏（\(error.localizedDescription)），已备份为 \(backup.lastPathComponent) 并回退原生")
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        let data = Self.encode(documents)
        do {
            try data.write(to: fileURL, options: .atomic)
            lastMessage = nil
        } catch {
            lastMessage = "布局保存失败：\(error.localizedDescription)"
            Diagnostics.shared.record("布局容器", lastMessage ?? "")
        }
    }

    // MARK: 读写入口

    func document(area: LayoutArea, night: Bool) -> String? {
        documents.document(area: area, night: night)
    }

    func setEnabled(_ enabled: Bool) {
        guard documents.enabled != enabled else { return }
        documents.enabled = enabled
        save()
    }

    /// 保存单个区域文档。value=nil 恢复原生，"" 移除组件，
    /// 非空 HTML 先校验（限额/标签/嵌套），校验不过抛错且不保存。
    func setDocument(_ value: String?, area: LayoutArea, night: Bool) throws {
        if let value, !value.isEmpty {
            let errors = LayoutHTMLParser.validate(html: value)
            if let first = errors.first {
                throw LayoutContainerError.message(
                    "「\(area.title)」布局未保存：\(first)")
            }
        }
        documents.setDocument(value, area: area, night: night)
        save()
    }

    /// 备份/导出：含日夜两套 + 总开关的完整 JSON。
    func exportData() -> Data {
        Self.encode(documents)
    }

    /// 备份恢复/导入：整份替换。任一区域校验不过整份拒绝，
    /// 现有配置原样保留（不落半成品）。
    func restore(data: Data) throws {
        guard data.count <= Self.maxImportBytes else {
            throw LayoutContainerError.message(
                "布局文件过大（\(data.count) 字节，上限 8MB）")
        }
        let parsed = try Self.parse(data)
        for (night, table) in [(false, parsed.day), (true, parsed.night)] {
            for area in LayoutArea.allCases {
                guard let html = table[area.rawValue], !html.isEmpty else {
                    continue
                }
                let errors = LayoutHTMLParser.validate(html: html)
                if let first = errors.first {
                    throw LayoutContainerError.message(
                        "导入未生效：「\(area.title)」\(night ? "夜间" : "日间")布局不合法：\(first)")
                }
            }
        }
        documents = parsed
        save()
    }

    // MARK: 编解码（null 明写、缺键=null、未知键忽略）

    static func encode(_ documents: LayoutDocuments) -> Data {
        func table(_ source: [String: String]) -> [String: Any] {
            var result: [String: Any] = [:]
            for area in LayoutArea.allCases {
                if let value = source[area.rawValue] {
                    result[area.rawValue] = value
                } else {
                    result[area.rawValue] = NSNull()
                }
            }
            return result
        }
        let object: [String: Any] = [
            "format": formatName,
            "version": formatVersion,
            "enabled": documents.enabled,
            "day": table(documents.day),
            "night": table(documents.night),
        ]
        return (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    }

    static func parse(_ data: Data) throws -> LayoutDocuments {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            throw LayoutContainerError.message("不是布局 JSON 文件")
        }
        // 兼容孤岛形态：{layouts:{documents:{...}}, night:{...}} 与
        // {documents:{...}} 只取 documents 表，其余字段忽略。
        func table(_ keys: [String]) -> [String: String] {
            var current: Any? = dict
            for key in keys {
                current = (current as? [String: Any])?[key]
                if current == nil { break }
            }
            guard let raw = current as? [String: Any] else { return [:] }
            var result: [String: String] = [:]
            for area in LayoutArea.allCases {
                if let value = raw[area.rawValue] as? String {
                    result[area.rawValue] = value
                }
            }
            return result
        }
        var documents = LayoutDocuments()
        if let enabled = dict["enabled"] as? Bool {
            documents.enabled = enabled
        }
        documents.day = table(["day"])
        if documents.day.isEmpty {
            documents.day = table(["layouts", "documents"])
        }
        if documents.day.isEmpty {
            documents.day = table(["documents"])
        }
        documents.night = table(["night"])
        if documents.night.isEmpty {
            documents.night = table(["nightLayouts", "documents"])
        }
        return documents
    }
}

// MARK: - HTML 子集节点

/// 解析后的布局节点。id 在一次解析内稳定（n1、n2…），编辑器树操作与
/// 数据提供器结果都按 id 对齐；序列化回 HTML 时不写 id。
struct LayoutNode: Identifiable, Equatable, Hashable {
    var id: String
    var tag: String
    var attributes: [String: String] = [:]
    /// 文字标签（p/span/h1/h2/h3/label）的文本，或 cay-data 内
    /// script 子节点的脚本原文（script 节点只出现在 cay-data 下）。
    var text: String = ""
    var children: [LayoutNode] = []

    var isTextTag: Bool {
        ["p", "span", "h1", "h2", "h3", "label"].contains(tag)
    }
    var isContainerTag: Bool {
        ["div", "section", "main", "header", "footer", "article", "aside"]
            .contains(tag)
    }
    var slotName: String? {
        guard tag == "cay-slot" else { return nil }
        let name = (attributes["name"] ?? "")
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
    var isHidden: Bool {
        attributes["hidden"] != nil
    }
    /// 编辑器树里的一行摘要。
    var summary: String {
        switch tag {
        case "cay-slot": return "插槽 \(slotName ?? "（未命名）")"
        case "cay-spacer": return "留白"
        case "br": return "换行"
        case "hr": return "分隔线"
        case "cay-image": return "图片"
        case "cay-book": return "书籍卡"
        case "cay-data": return "数据容器"
        case "script": return "脚本"
        default:
            if isTextTag {
                let trimmed = text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "文字" : "文字：\(trimmed.prefix(18))"
            }
            return "容器 \(tag)"
        }
    }
}

// MARK: - HTML 子集解析

enum LayoutHTMLParser {
    static let maxBytes = 64 * 1024
    static let maxElements = 128
    static let maxDepth = 8

    static let containerTags: Set<String> = [
        "div", "section", "main", "header", "footer", "article", "aside",
    ]
    static let textTags: Set<String> = ["p", "span", "h1", "h2", "h3", "label"]
    /// 无子节点的标签：写成 <hr> 或 <hr/> 都行，配对闭合也容忍。
    static let voidTags: Set<String> = [
        "hr", "br", "cay-spacer", "cay-image", "cay-book",
    ]
    static let knownTags: Set<String> =
        containerTags.union(textTags).union(voidTags)
            .union(["cay-slot", "cay-data", "script"])

    struct ParseError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// 校验一份区域 HTML，返回错误列表（空 = 可保存）。
    /// 空串（移除组件）与纯空白视为合法。
    static func validate(html: String) -> [String] {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        do {
            _ = try parse(html: html)
            return []
        } catch {
            return [error.localizedDescription]
        }
    }

    /// 解析为根节点列表。任一问题抛错，调用方回退原生/保留草稿。
    static func parse(html: String) throws -> [LayoutNode] {
        let byteCount = html.utf8.count
        guard byteCount <= maxBytes else {
            throw ParseError(message:
                "布局过大（\(byteCount) 字节，上限 64KB）")
        }
        var scanner = Scanner(html: html)
        let roots = try scanner.parseDocument()
        let count = elementCount(roots)
        guard count <= maxElements else {
            throw ParseError(message:
                "元素过多（\(count) 个，上限 \(maxElements) 个）")
        }
        let depth = maxDepthOf(roots)
        guard depth <= maxDepth else {
            throw ParseError(message:
                "嵌套过深（\(depth) 层，上限 \(maxDepth) 层）")
        }
        try validateTree(roots, insideData: false)
        return roots
    }

    static func elementCount(_ nodes: [LayoutNode]) -> Int {
        nodes.reduce(0) { $0 + 1 + elementCount($1.children) }
    }

    static func maxDepthOf(_ nodes: [LayoutNode]) -> Int {
        guard !nodes.isEmpty else { return 0 }
        return 1 + (nodes.map { maxDepthOf($0.children) }.max() ?? 0)
    }

    private static func validateTree(
        _ nodes: [LayoutNode], insideData: Bool
    ) throws {
        for node in nodes {
            if node.tag == "script", !insideData {
                throw ParseError(message:
                    "script 只能放在 cay-data 数据容器里")
            }
            if node.tag == "cay-slot", node.slotName == nil {
                throw ParseError(message: "cay-slot 缺少 name 属性")
            }
            if node.tag == "cay-data" {
                try validateDataNode(node)
            }
            if let limit = node.attributes["limit"],
               let value = Int(limit), !(1...50).contains(value) {
                throw ParseError(message: "each 的 limit 须在 1–50 之间")
            }
            try validateTree(
                node.children, insideData: node.tag == "cay-data")
        }
    }

    private static func validateDataNode(_ node: LayoutNode) throws {
        let script = node.children.first { $0.tag == "script" }?.text ?? ""
        let hasInline = !script.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty
        let hasRemote = !(node.attributes["script-src"] ?? "").isEmpty
        let hasModule = !(node.attributes["module"] ?? "").isEmpty
            || !(node.attributes["source"] ?? "").isEmpty
        if !hasInline, !hasRemote, !hasModule {
            throw ParseError(message:
                "cay-data 缺少数据来源（内嵌 script / script-src / source+module）")
        }
        if script.utf8.count > LayoutProviderLimits.maxInlineScriptBytes {
            throw ParseError(message: "内嵌 JS 过大（上限 48KB）")
        }
        if hasModule, (node.attributes["call"] ?? "").isEmpty {
            throw ParseError(message:
                "书源/模块数据容器缺少 call 函数名")
        }
    }

    // MARK: 序列化（编辑器树 → HTML，与解析互逆）

    static func serialize(_ nodes: [LayoutNode]) -> String {
        nodes.map { serializeNode($0, indent: 0) }
            .joined(separator: "\n")
    }

    private static func serializeNode(
        _ node: LayoutNode, indent: Int
    ) -> String {
        let pad = String(repeating: "  ", count: indent)
        var attrs = ""
        for key in node.attributes.keys.sorted() {
            let value = node.attributes[key] ?? ""
            if key == "hidden", value.isEmpty {
                attrs += " hidden"
            } else {
                attrs += " \(key)=\"\(escapeAttribute(value))\""
            }
        }
        if voidTags.contains(node.tag) {
            return "\(pad)<\(node.tag)\(attrs) />"
        }
        if node.tag == "script" {
            return "\(pad)<script\(attrs)>\(node.text)</script>"
        }
        if node.isTextTag {
            return "\(pad)<\(node.tag)\(attrs)>\(escapeText(node.text))</\(node.tag)>"
        }
        if node.children.isEmpty {
            return "\(pad)<\(node.tag)\(attrs)></\(node.tag)>"
        }
        let inner = node.children
            .map { serializeNode($0, indent: indent + 1) }
            .joined(separator: "\n")
        return "\(pad)<\(node.tag)\(attrs)>\n\(inner)\n\(pad)</\(node.tag)>"
    }

    static func escapeText(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func escapeAttribute(_ text: String) -> String {
        escapeText(text).replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
        let table: [(String, String)] = [
            ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "),
            ("&amp;", "&"),
        ]
        for (entity, replacement) in table {
            result = result.replacingOccurrences(
                of: entity, with: replacement)
        }
        return result
    }

    // MARK: 扫描器

    private struct Scanner {
        let chars: [Character]
        var index = 0
        var nextID = 1

        init(html: String) {
            chars = Array(html)
        }

        var atEnd: Bool { index >= chars.count }

        func peek(_ offset: Int = 0) -> Character? {
            let i = index + offset
            return i < chars.count ? chars[i] : nil
        }

        func startsWith(_ text: String) -> Bool {
            let target = Array(text)
            guard index + target.count <= chars.count else { return false }
            for (offset, char) in target.enumerated() {
                if chars[index + offset] != char { return false }
            }
            return true
        }

        mutating func makeID() -> String {
            defer { nextID += 1 }
            return "n\(nextID)"
        }

        mutating func parseDocument() throws -> [LayoutNode] {
            try parseChildren(parentTag: nil, depth: 1)
        }

        /// 解析一串兄弟节点，直到父标签闭合或文档结束。
        mutating func parseChildren(
            parentTag: String?, depth: Int
        ) throws -> [LayoutNode] {
            var nodes: [LayoutNode] = []
            while !atEnd {
                if startsWith("<!--") {
                    try skipComment()
                    continue
                }
                if startsWith("</") {
                    let name = try parseClosingTag()
                    if let parentTag {
                        if name == parentTag { return nodes }
                        // void 标签的配对闭合（如 <hr></hr>）容忍跳过。
                        if voidTags.contains(name) { continue }
                        throw ParseError(message:
                            "标签不匹配：</\(name)> 出现在 <\(parentTag)> 内")
                    }
                    if voidTags.contains(name) { continue }
                    throw ParseError(message: "多余的闭合标签 </\(name)>")
                }
                if peek() == "<" {
                    if startsWith("<!") {
                        try skipDeclaration()
                        continue
                    }
                    let node = try parseElement(depth: depth)
                    nodes.append(node)
                    continue
                }
                // 裸文字：容器内直接写的文字包成 span（文字须包标签内
                // 的口径在渲染层成立，写法上宽容）。
                let text = parseText()
                let trimmed = text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    nodes.append(LayoutNode(
                        id: makeID(), tag: "span", text: trimmed))
                }
            }
            if let parentTag {
                throw ParseError(message: "标签 <\(parentTag)> 没有闭合")
            }
            return nodes
        }

        mutating func parseElement(depth: Int) throws -> LayoutNode {
            // 当前字符是 '<'
            index += 1
            let name = parseName()
            guard !name.isEmpty else {
                throw ParseError(message: "标签名为空（位置 \(index)）")
            }
            let tag = name.lowercased()
            guard knownTags.contains(tag) else {
                throw ParseError(message: "不支持的标签 <\(tag)>")
            }
            var attributes: [String: String] = [:]
            var selfClosing = false
            while !atEnd {
                skipWhitespace()
                if startsWith("/>") {
                    index += 2
                    selfClosing = true
                    break
                }
                if peek() == ">" {
                    index += 1
                    break
                }
                let attrName = parseName()
                guard !attrName.isEmpty else {
                    throw ParseError(message:
                        "<\(tag)> 属性写法不合法（位置 \(index)）")
                }
                skipWhitespace()
                var value = ""
                if peek() == "=" {
                    index += 1
                    skipWhitespace()
                    value = try parseAttributeValue(tag: tag)
                }
                attributes[attrName.lowercased()] =
                    LayoutHTMLParser.decodeEntities(value)
            }
            var node = LayoutNode(
                id: makeID(), tag: tag, attributes: attributes)
            if selfClosing || voidTags.contains(tag) {
                return node
            }
            if tag == "script" {
                node.text = try parseScriptBody()
                return node
            }
            if textTags.contains(tag) {
                node.text = try parseTextContent(tag: tag)
                return node
            }
            node.children = try parseChildren(
                parentTag: tag, depth: depth + 1)
            return node
        }

        /// 文字标签内容：纯文本到闭合标签为止，内部不嵌套标签。
        mutating func parseTextContent(tag: String) throws -> String {
            var text = ""
            while !atEnd {
                if startsWith("</") {
                    let name = try parseClosingTag()
                    guard name == tag else {
                        throw ParseError(message:
                            "标签不匹配：</\(name)> 出现在 <\(tag)> 内")
                    }
                    return LayoutHTMLParser.decodeEntities(
                        text.trimmingCharacters(
                            in: .whitespacesAndNewlines))
                }
                if peek() == "<" {
                    throw ParseError(message:
                        "文字标签 <\(tag)> 内不能再嵌套标签")
                }
                text.append(chars[index])
                index += 1
            }
            throw ParseError(message: "标签 <\(tag)> 没有闭合")
        }

        /// script 原文：到 </script> 为止，内部的 < 不解析。
        mutating func parseScriptBody() throws -> String {
            var text = ""
            while !atEnd {
                if startsWith("</script") {
                    let name = try parseClosingTag()
                    guard name == "script" else {
                        throw ParseError(message: "script 标签不匹配")
                    }
                    return text
                }
                text.append(chars[index])
                index += 1
            }
            throw ParseError(message: "script 标签没有闭合")
        }

        mutating func parseClosingTag() throws -> String {
            // 当前是 "</"
            index += 2
            let name = parseName().lowercased()
            skipWhitespace()
            guard peek() == ">" else {
                throw ParseError(message: "闭合标签 </\(name)> 写法不合法")
            }
            index += 1
            return name
        }

        mutating func parseAttributeValue(tag: String) throws -> String {
            guard let quote = peek(), quote == "\"" || quote == "'" else {
                // 无引号值：读到空白或 > 或 />
                var value = ""
                while let char = peek(),
                      !char.isWhitespace, char != ">",
                      !startsWith("/>") {
                    value.append(char)
                    index += 1
                }
                return value
            }
            index += 1
            var value = ""
            while let char = peek(), char != quote {
                value.append(char)
                index += 1
            }
            guard peek() == quote else {
                throw ParseError(message: "<\(tag)> 属性引号没有闭合")
            }
            index += 1
            return value
        }

        mutating func parseText() -> String {
            var text = ""
            while let char = peek(), char != "<" {
                text.append(char)
                index += 1
            }
            return LayoutHTMLParser.decodeEntities(text)
        }

        mutating func parseName() -> String {
            var name = ""
            while let char = peek(),
                  char.isLetter || char.isNumber
                    || char == "-" || char == "_" || char == ":" {
                name.append(char)
                index += 1
            }
            return name
        }

        mutating func skipWhitespace() {
            while let char = peek(), char.isWhitespace {
                index += 1
            }
        }

        mutating func skipComment() throws {
            // <!-- ... -->
            index += 4
            while !atEnd {
                if startsWith("-->") {
                    index += 3
                    return
                }
                index += 1
            }
            throw ParseError(message: "注释没有闭合")
        }

        mutating func skipDeclaration() throws {
            // <!DOCTYPE ...> 等声明整段跳过。
            while let char = peek(), char != ">" {
                index += 1
            }
            if peek() == ">" { index += 1 }
        }
    }
}

// MARK: - 容器样式（style 属性子集）

/// style 属性解析结果。只认方案列出的属性，未知属性忽略不报错
/// （与孤岛「不支持的属性提示并忽略」同口径，编辑器另行提示）。
struct LayoutStyle: Equatable {
    var display: String = ""            // block / flex / grid / none
    var flexDirection: String = ""      // row / column / row-reverse / column-reverse
    var gap: CGFloat?
    var gridColumns: Int?
    var width: CGFloat?
    var widthPercent: CGFloat?
    var maxWidth: CGFloat?
    var height: CGFloat?
    var minHeight: CGFloat?
    var paddingTop: CGFloat?
    var paddingLeading: CGFloat?
    var paddingBottom: CGFloat?
    var paddingTrailing: CGFloat?
    var marginTop: CGFloat?
    var marginLeading: CGFloat?
    var marginBottom: CGFloat?
    var marginTrailing: CGFloat?
    var borderRadius: CGFloat?
    var shape: String = ""              // -cay-shape: rounded / capsule / circle / rect
    var background: String = ""         // 颜色值或 glass
    var color: String = ""
    var borderColor: String = ""
    var glassVariant: String = ""       // -cay-glass-variant: regular / clear
    var glassTint: String = ""          // -cay-glass-tint
    var backgroundOpacity: Double?      // -cay-background-opacity
    var borderWidth: CGFloat?
    var opacity: Double?
    var fontSize: CGFloat?
    var alignItems: String = ""         // start / center / end / stretch
    var textAlign: String = ""          // left / center / right
    var overflow: String = ""           // hidden / visible / scroll

    var isDisplayNone: Bool { display == "none" }
    var isGlass: Bool { background == "glass" }

    static func parse(_ raw: String?) -> LayoutStyle {
        var style = LayoutStyle()
        guard let raw, !raw.isEmpty else { return style }
        for declaration in raw.split(separator: ";") {
            let parts = declaration.split(
                separator: ":", maxSplits: 1,
                omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(
                in: .whitespaces).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            let lower = value.lowercased()
            switch key {
            case "display": style.display = lower
            case "flex-direction": style.flexDirection = lower
            case "gap": style.gap = length(value)
            case "grid-template-columns":
                style.gridColumns = gridColumnCount(value)
            case "width":
                if lower.hasSuffix("%") {
                    style.widthPercent = number(String(lower.dropLast()))
                } else {
                    style.width = length(value)
                }
            case "max-width": style.maxWidth = length(value)
            case "height": style.height = length(value)
            case "min-height": style.minHeight = length(value)
            case "padding":
                let edges = edgeValues(value)
                style.paddingTop = edges.0
                style.paddingTrailing = edges.1
                style.paddingBottom = edges.2
                style.paddingLeading = edges.3
            case "padding-top": style.paddingTop = length(value)
            case "padding-bottom": style.paddingBottom = length(value)
            case "padding-left": style.paddingLeading = length(value)
            case "padding-right": style.paddingTrailing = length(value)
            case "margin":
                let edges = edgeValues(value)
                style.marginTop = edges.0
                style.marginTrailing = edges.1
                style.marginBottom = edges.2
                style.marginLeading = edges.3
            case "margin-top": style.marginTop = length(value)
            case "margin-bottom": style.marginBottom = length(value)
            case "margin-left": style.marginLeading = length(value)
            case "margin-right": style.marginTrailing = length(value)
            case "border-radius": style.borderRadius = length(value)
            case "-cay-shape": style.shape = lower
            case "background", "background-color": style.background = value
            case "color": style.color = value
            case "border-color": style.borderColor = value
            case "-cay-glass-variant": style.glassVariant = lower
            case "-cay-glass-tint": style.glassTint = value
            case "-cay-background-opacity":
                style.backgroundOpacity = number(value).map(Double.init)
            case "border-width": style.borderWidth = length(value)
            case "opacity": style.opacity = number(value).map(Double.init)
            case "font-size": style.fontSize = length(value)
            case "align-items": style.alignItems = lower
            case "text-align": style.textAlign = lower
            case "overflow": style.overflow = lower
            default:
                break
            }
        }
        return style
    }

    /// 长度：12 / 12px / 12pt；em/rem 按 16 换算；非法返回 nil。
    static func length(_ raw: String) -> CGFloat? {
        var text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        var factor: CGFloat = 1
        if text.hasSuffix("px") || text.hasSuffix("pt") {
            text = String(text.dropLast(2))
        } else if text.hasSuffix("rem") {
            text = String(text.dropLast(3))
            factor = 16
        } else if text.hasSuffix("em") {
            text = String(text.dropLast(2))
            factor = 16
        }
        guard let value = number(text) else { return nil }
        return value * factor
    }

    static func number(_ raw: String) -> CGFloat? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard let value = Double(text), value.isFinite else { return nil }
        return CGFloat(value)
    }

    /// grid-template-columns：repeat(3, 1fr) 或 1fr 1fr 1fr，钳 1–6 列。
    static func gridColumnCount(_ raw: String) -> Int? {
        let text = raw.lowercased()
        if text.hasPrefix("repeat(") {
            let inner = text.dropFirst("repeat(".count)
            let head = inner.split(separator: ",").first ?? ""
            if let count = Int(head.trimmingCharacters(in: .whitespaces)) {
                return min(6, max(1, count))
            }
            return nil
        }
        let parts = text.split(separator: " ").filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return min(6, max(1, parts.count))
    }

    /// padding/margin 简写：1 值全边，2 值上下/左右，4 值上右下左。
    static func edgeValues(
        _ raw: String
    ) -> (CGFloat?, CGFloat?, CGFloat?, CGFloat?) {
        let values = raw.split(separator: " ")
            .map { length(String($0)) }
        switch values.count {
        case 1: return (values[0], values[0], values[0], values[0])
        case 2: return (values[0], values[1], values[0], values[1])
        case 3: return (values[0], values[1], values[2], values[1])
        case 4...: return (values[0], values[1], values[2], values[3])
        default: return (nil, nil, nil, nil)
        }
    }

    /// 颜色值 → Color。支持 #RGB/#RGBA/#RRGGBB/#RRGGBBAA、
    /// rgb()/rgba()、常用颜色名、transparent，以及胖虎主题词
    /// accent / card / text / secondary / base（由调用方传 palette）。
    static func color(_ raw: String, palette: AppPalette) -> Color? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        let lower = text.lowercased()
        if lower.isEmpty || lower == "glass" { return nil }
        switch lower {
        case "transparent", "none", "clear": return Color.clear
        case "accent": return palette.accent
        case "card": return palette.cardFill
        case "text": return palette.text
        case "secondary": return palette.secondaryText
        case "base", "background": return palette.base
        case "white": return .white
        case "black": return .black
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "blue": return .blue
        case "purple": return .purple
        case "pink": return .pink
        case "gray", "grey": return .gray
        default:
            break
        }
        if lower.hasPrefix("#") {
            return hexColor(String(lower.dropFirst()))
        }
        if lower.hasPrefix("rgb") {
            return rgbColor(lower)
        }
        return nil
    }

    static func hexColor(_ hex: String) -> Color? {
        let digits = Array(hex)
        func pair(_ a: Character, _ b: Character) -> Double? {
            UInt64(String([a, b]), radix: 16).map { Double($0) / 255 }
        }
        switch digits.count {
        case 3, 4:
            guard let r = pair(digits[0], digits[0]),
                  let g = pair(digits[1], digits[1]),
                  let b = pair(digits[2], digits[2]) else { return nil }
            let a = digits.count == 4
                ? (pair(digits[3], digits[3]) ?? 1) : 1
            return Color(red: r, green: g, blue: b, opacity: a)
        case 6, 8:
            guard let r = pair(digits[0], digits[1]),
                  let g = pair(digits[2], digits[3]),
                  let b = pair(digits[4], digits[5]) else { return nil }
            let a = digits.count == 8
                ? (pair(digits[6], digits[7]) ?? 1) : 1
            return Color(red: r, green: g, blue: b, opacity: a)
        default:
            return nil
        }
    }

    static func rgbColor(_ text: String) -> Color? {
        guard let open = text.firstIndex(of: "("),
              let close = text.lastIndex(of: ")") else { return nil }
        let inner = text[text.index(after: open)..<close]
        let parts = inner.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 3,
              let r = Double(parts[0]), let g = Double(parts[1]),
              let b = Double(parts[2]) else { return nil }
        let a = parts.count >= 4 ? (Double(parts[3]) ?? 1) : 1
        return Color(
            red: min(1, max(0, r / 255)),
            green: min(1, max(0, g / 255)),
            blue: min(1, max(0, b / 255)),
            opacity: min(1, max(0, a)))
    }
}

// MARK: - 数据值与绑定

/// 提供器返回的 JSON 值。渲染层只认这个类型，不直接碰 Any，
/// 避免宿主对象泄漏进布局渲染。
enum LayoutJSONValue: Equatable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([LayoutJSONValue])
    case object([String: LayoutJSONValue])

    init(any: Any?) {
        switch any {
        case nil, is NSNull:
            self = .null
        case let value as Bool:
            self = .bool(value)
        case let value as NSNumber:
            // Bool 在 ObjC 桥接里也是 NSNumber，先按类型编码区分。
            if String(cString: value.objCType) == "c" {
                self = .bool(value.boolValue)
            } else {
                self = .number(value.doubleValue)
            }
        case let value as String:
            self = .string(value)
        case let value as [Any]:
            self = .array(value.map { LayoutJSONValue(any: $0) })
        case let value as [String: Any]:
            self = .object(value.mapValues { LayoutJSONValue(any: $0) })
        case let value as NSArray:
            self = .array(value.map { LayoutJSONValue(any: $0) })
        case let value as NSDictionary:
            var result: [String: LayoutJSONValue] = [:]
            for (key, item) in value {
                if let key = key as? String {
                    result[key] = LayoutJSONValue(any: item)
                }
            }
            self = .object(result)
        default:
            self = .string(String(describing: any ?? ""))
        }
    }

    var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return value
        case .string(let value): return value
        case .array(let items): return items.map { $0.anyValue }
        case .object(let dict): return dict.mapValues { $0.anyValue }
        }
    }

    var isTruthy: Bool {
        switch self {
        case .null: return false
        case .bool(let value): return value
        case .number(let value): return value != 0
        case .string(let value):
            return !value.isEmpty && value != "false" && value != "0"
        case .array(let items): return !items.isEmpty
        case .object(let dict): return !dict.isEmpty
        }
    }

    var displayText: String {
        switch self {
        case .null: return ""
        case .bool(let value): return value ? "true" : "false"
        case .number(let value):
            if value == value.rounded(), abs(value) < 1e15 {
                return String(Int64(value))
            }
            return String(value)
        case .string(let value): return value
        case .array, .object:
            return jsonText(truncatedTo: 200)
        }
    }

    func jsonText(truncatedTo limit: Int) -> String {
        let data = (try? JSONSerialization.data(
            withJSONObject: anyValue,
            options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? ""
        if text.count > limit {
            return String(text.prefix(limit)) + "…（已截断）"
        }
        return text
    }

    var byteCount: Int {
        (try? JSONSerialization.data(
            withJSONObject: anyValue, options: [.sortedKeys]))?.count ?? 0
    }

    /// 路径取值：a.b.c / a[0].b / $ 或 . 表示当前值本身。
    func value(atPath path: String) -> LayoutJSONValue {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "$" || trimmed == "." {
            return self
        }
        var current = self
        for segment in Self.pathSegments(trimmed) {
            switch current {
            case .object(let dict):
                current = dict[segment] ?? .null
            case .array(let items):
                if let index = Int(segment),
                   items.indices.contains(index) {
                    current = items[index]
                } else if segment == "length" || segment == "count" {
                    current = .number(Double(items.count))
                } else {
                    return .null
                }
            default:
                return .null
            }
        }
        return current
    }

    static func pathSegments(_ path: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inBracket = false
        for char in path {
            if char == "[" {
                if !current.isEmpty { segments.append(current) }
                current = ""
                inBracket = true
            } else if char == "]" {
                if !current.isEmpty {
                    segments.append(current.trimmingCharacters(
                        in: CharacterSet(charactersIn: "\"' ")))
                }
                current = ""
                inBracket = false
            } else if char == ".", !inBracket {
                if !current.isEmpty { segments.append(current) }
                current = ""
            } else {
                current.append(char)
            }
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }
}

/// {{绑定}} 与 if/unless 条件求值。作用域 = 当前数据值 + 命名变量
/// （each 的 item/index 等）；绑定路径先查变量、再查当前值。
struct LayoutScope: Equatable {
    var value: LayoutJSONValue = .null
    var variables: [String: LayoutJSONValue] = [:]

    func lookup(_ path: String) -> LayoutJSONValue {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        let segments = LayoutJSONValue.pathSegments(trimmed)
        if let first = segments.first, let variable = variables[first] {
            if segments.count == 1 { return variable }
            return variable.value(
                atPath: segments.dropFirst().joined(separator: "."))
        }
        return value.value(atPath: trimmed)
    }

    /// 把文本里的 {{路径}} 换成数据值；查不到换空串。
    func interpolate(_ text: String) -> String {
        guard text.contains("{{") else { return text }
        var result = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            result += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}") else {
                result += rest[open.lowerBound...]
                return result
            }
            let path = String(after[..<close.lowerBound])
            result += lookup(path).displayText
            rest = after[close.upperBound...]
        }
        result += rest
        return result
    }

    /// if/unless 条件：路径真值、!路径、路径==值/!=/>/</>=/<=
    /// （右侧是字面量：数字、true/false、引号字符串或裸字符串）。
    func evaluate(condition raw: String) -> Bool {
        var text = raw.trimmingCharacters(in: .whitespaces)
        var negated = false
        if text.hasPrefix("!"), !text.hasPrefix("!=") {
            negated = true
            text = String(text.dropFirst())
                .trimmingCharacters(in: .whitespaces)
        }
        for op in ["==", "!=", ">=", "<=", ">", "<"] {
            if let range = text.range(of: op) {
                let left = String(text[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                let right = String(text[range.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                let result = compare(lookup(left), op: op, literal: right)
                return negated ? !result : result
            }
        }
        let result = lookup(text).isTruthy
        return negated ? !result : result
    }

    private func compare(
        _ value: LayoutJSONValue, op: String, literal: String
    ) -> Bool {
        var text = literal
        if (text.hasPrefix("\"") && text.hasSuffix("\""))
            || (text.hasPrefix("'") && text.hasSuffix("'")),
           text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        if let number = Double(text), case .number(let actual) = value {
            switch op {
            case "==": return actual == number
            case "!=": return actual != number
            case ">": return actual > number
            case "<": return actual < number
            case ">=": return actual >= number
            case "<=": return actual <= number
            default: return false
            }
        }
        let actual = value.displayText
        switch op {
        case "==": return actual == text
        case "!=": return actual != text
        case ">": return actual > text
        case "<": return actual < text
        case ">=": return actual >= text
        case "<=": return actual <= text
        default: return false
        }
    }
}

// MARK: - 数据提供器

enum LayoutProviderLimits {
    static let maxInlineScriptBytes = 48 * 1024
    static let maxRemoteScriptBytes = 256 * 1024
    static let maxResultBytes = 512 * 1024
    static let maxConcurrent = 4
    static let maxBranchItems = 100
    static let previewJSONLimit = 16384
}

/// 宿主传给布局的上下文：区域 + 可得的书/章/书源/参数。
/// ctx 组装时再补 app 状态与书架快照（只读）。
struct LayoutContext: Equatable {
    var area: LayoutArea
    var book: [String: LayoutJSONValue] = [:]
    var chapter: [String: LayoutJSONValue] = [:]
    var source: [String: LayoutJSONValue] = [:]
    var params: [String: LayoutJSONValue] = [:]
    var extra: [String: LayoutJSONValue] = [:]

    init(area: LayoutArea) {
        self.area = area
    }

    /// 指纹：上下文变了（换书/换章/换区域）提供器重载；
    /// 同指纹保留结果不重跑。
    var fingerprint: String {
        let object: [String: Any] = [
            "area": area.rawValue,
            "book": book.mapValues { $0.anyValue },
            "chapter": chapter.mapValues { $0.anyValue },
            "source": source.mapValues { $0.anyValue },
            "params": params.mapValues { $0.anyValue },
            "extra": extra.mapValues { $0.anyValue },
        ]
        let data = (try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? area.rawValue
    }
}

extension LayoutContext {
    static func bookObject(_ book: Book) -> [String: LayoutJSONValue] {
        [
            "name": .string(book.name),
            "author": .string(book.author),
            "bookUrl": .string(book.bookUrl),
            "tocUrl": .string(book.tocUrl),
            "coverUrl": .string(book.coverUrl),
            "intro": .string(book.intro),
            "kind": .string(book.kind),
            "lastChapter": .string(book.latestChapterTitle),
            "sourceId": .string(book.origin),
            "sourceName": .string(book.originName),
            "chapterCount": .number(Double(book.totalChapterNum)),
            "progressIndex": .number(Double(book.durChapterIndex)),
            "progressTitle": .string(book.durChapterTitle),
        ]
    }

    static func bookObject(
        _ book: OfflineSearchBook
    ) -> [String: LayoutJSONValue] {
        [
            "name": .string(book.name),
            "author": .string(book.author),
            "bookUrl": .string(book.bookUrl),
            "tocUrl": .string(book.tocUrl),
            "coverUrl": .string(book.coverUrl),
            "intro": .string(book.intro),
            "kind": .string(book.kind),
            "lastChapter": .string(book.lastChapter),
            "sourceId": .string(book.sourceID),
            "sourceName": .string(book.sourceName),
            "mediaType": .number(Double(book.mediaType)),
        ]
    }
}

/// 一个 cay-data 节点的数据来源描述（从节点属性 + script 子节点抽出）。
struct LayoutProviderSpec: Equatable, Identifiable {
    var nodeID: String
    var inlineScript: String = ""
    var scriptSource: String = ""
    var provide: String = ""
    var call: String = ""
    var source: String = ""
    var module: String = ""
    var paramsJSON: String = ""
    var timeout: TimeInterval = 10
    var allowHTTP: Bool = true

    var id: String { nodeID }

    var kindTitle: String {
        if !module.isEmpty || !source.isEmpty { return "书源/模块函数" }
        if !scriptSource.isEmpty { return "远程 JS" }
        return "内嵌 JS"
    }

    static func specs(in nodes: [LayoutNode]) -> [LayoutProviderSpec] {
        var result: [LayoutProviderSpec] = []
        func walk(_ list: [LayoutNode]) {
            for node in list {
                if node.tag == "cay-data" {
                    result.append(spec(from: node))
                }
                walk(node.children)
            }
        }
        walk(nodes)
        return result
    }

    static func spec(from node: LayoutNode) -> LayoutProviderSpec {
        var spec = LayoutProviderSpec(nodeID: node.id)
        spec.inlineScript = node.children
            .first { $0.tag == "script" }?.text ?? ""
        spec.scriptSource = node.attributes["script-src"] ?? ""
        spec.provide = node.attributes["provide"] ?? ""
        spec.call = node.attributes["call"] ?? ""
        spec.source = node.attributes["source"] ?? ""
        spec.module = node.attributes["module"] ?? ""
        spec.paramsJSON = node.attributes["params"] ?? ""
        if let raw = node.attributes["timeout"],
           let value = Double(raw) {
            spec.timeout = min(30, max(1, value))
        }
        if let raw = node.attributes["allow-http"] {
            spec.allowHTTP = !(raw == "0" || raw.lowercased() == "false")
        }
        return spec
    }

    var params: [String: LayoutJSONValue] {
        guard !paramsJSON.isEmpty,
              let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return [:]
        }
        return dict.mapValues { LayoutJSONValue(any: $0) }
    }
}

struct LayoutProviderState: Equatable {
    enum Status: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    var status: Status = .idle
    var value: LayoutJSONValue = .null
    var durationMs: Int = 0

    var statusText: String {
        switch status {
        case .idle: return "未运行"
        case .loading: return "运行中…"
        case .loaded: return "已完成 · \(durationMs)ms"
        case .failed(let message): return "失败：\(message)"
        }
    }
}

/// 提供器运行会话：一个区域实例一份。首次出现加载、上下文指纹变
/// 重载、同指纹保留结果、手动刷新重跑、离开（视图消失/任务取消）
/// 取消在途任务。最多同时 4 个提供器。
@MainActor
final class LayoutProviderSession: ObservableObject {
    @Published private(set) var states: [String: LayoutProviderState] = [:]

    private var loadedFingerprint: String?
    private var loadTask: Task<Void, Never>?

    func state(for nodeID: String) -> LayoutProviderState {
        states[nodeID] ?? LayoutProviderState()
    }

    /// 页面出现/上下文变化时调用；指纹没变且已加载过则保留结果。
    func loadIfNeeded(
        specs: [LayoutProviderSpec], context: LayoutContext,
        night: Bool
    ) {
        guard !specs.isEmpty else { return }
        let fingerprint = context.fingerprint + (night ? "|night" : "|day")
            + "|" + specs.map { $0.nodeID }.joined(separator: ",")
        if fingerprint == loadedFingerprint,
           specs.allSatisfy({ states[$0.nodeID]?.status == .loaded
               || isFailed(states[$0.nodeID]?.status) }) {
            return
        }
        loadedFingerprint = fingerprint
        run(specs: specs, context: context, night: night)
    }

    /// 长按刷新 / 预览手动运行：无条件重跑。
    func refresh(
        specs: [LayoutProviderSpec], context: LayoutContext, night: Bool
    ) {
        guard !specs.isEmpty else { return }
        loadedFingerprint = context.fingerprint + (night ? "|night" : "|day")
            + "|" + specs.map { $0.nodeID }.joined(separator: ",")
        run(specs: specs, context: context, night: night)
    }

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
    }

    private func isFailed(_ status: LayoutProviderState.Status?) -> Bool {
        if case .failed = status { return true }
        return false
    }

    private func run(
        specs: [LayoutProviderSpec], context: LayoutContext, night: Bool
    ) {
        loadTask?.cancel()
        for spec in specs {
            var state = states[spec.nodeID] ?? LayoutProviderState()
            state.status = .loading
            states[spec.nodeID] = state
        }
        loadTask = Task { [weak self] in
            // 分批跑：每批最多 4 个同时，批间检查取消。
            var index = 0
            while index < specs.count {
                if Task.isCancelled { return }
                let batch = Array(specs[index..<min(
                    index + LayoutProviderLimits.maxConcurrent, specs.count)])
                index += batch.count
                await withTaskGroup(of: Void.self) { group in
                    for spec in batch {
                        group.addTask { [weak self] in
                            await self?.runOne(
                                spec: spec, context: context, night: night)
                        }
                    }
                }
            }
        }
    }

    private func runOne(
        spec: LayoutProviderSpec, context: LayoutContext, night: Bool
    ) async {
        let started = Date()
        do {
            let value = try await LayoutProviderRunner.run(
                spec: spec, context: context, night: night)
            if Task.isCancelled { return }
            var state = states[spec.nodeID] ?? LayoutProviderState()
            state.status = .loaded
            state.value = value
            state.durationMs = Int(
                Date().timeIntervalSince(started) * 1000)
            states[spec.nodeID] = state
        } catch {
            if Task.isCancelled { return }
            var state = states[spec.nodeID] ?? LayoutProviderState()
            state.status = .failed(error.localizedDescription)
            state.durationMs = Int(
                Date().timeIntervalSince(started) * 1000)
            states[spec.nodeID] = state
            Diagnostics.shared.record(
                "布局容器",
                "数据提供器（\(spec.kindTitle)）失败：\(error.localizedDescription)")
        }
    }
}

/// 提供器三来源的实际执行。JS 一律走现有 ScriptRuntime 沙箱边界
/// （独立 JSContext、无文件/剪贴板/书架写能力），不新增写能力；
/// 只读 cay.app.info / cay.shelf.list/get/contains 用 ctx 快照注入。
enum LayoutProviderRunner {

    @MainActor
    static func run(
        spec: LayoutProviderSpec, context: LayoutContext, night: Bool
    ) async throws -> LayoutJSONValue {
        let ctx = makeContext(spec: spec, context: context, night: night)
        let raw: Any?
        if !spec.module.isEmpty || !spec.source.isEmpty {
            raw = try await runModule(spec: spec, ctx: ctx)
        } else if !spec.scriptSource.isEmpty {
            raw = try await runRemote(spec: spec, ctx: ctx)
        } else {
            raw = try await runInline(spec: spec, ctx: ctx)
        }
        if let dict = raw as? [String: Any],
           let message = dict["__panghuError"] as? String {
            throw LayoutContainerError.message(message)
        }
        let value = LayoutJSONValue(any: raw)
        guard value.byteCount <= LayoutProviderLimits.maxResultBytes else {
            throw LayoutContainerError.message(
                "提供器返回数据过大（上限 512KB）")
        }
        return value
    }

    // MARK: ctx 组装

    @MainActor
    static func makeContext(
        spec: LayoutProviderSpec, context: LayoutContext, night: Bool
    ) -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        let shelf = LocalSourceShelf.shared
        let shelfList: [[String: Any]] = shelf.books.prefix(100).map {
            [
                "name": $0.name, "author": $0.author,
                "bookUrl": $0.bookUrl, "tocUrl": $0.tocUrl,
                "coverUrl": $0.coverUrl, "sourceId": $0.sourceID,
                "sourceName": $0.sourceName, "group": $0.group ?? "",
                "progressIndex": $0.progressIndex,
                "chapterCount": $0.chapterCount,
            ]
        }
        var params = context.params
        for (key, value) in spec.params { params[key] = value }
        var ctx: [String: Any] = [
            "area": context.area.rawValue,
            "dark": night,
            "book": context.book.isEmpty
                ? NSNull() : context.book.mapValues { $0.anyValue },
            "chapter": context.chapter.isEmpty
                ? NSNull() : context.chapter.mapValues { $0.anyValue },
            "source": context.source.isEmpty
                ? NSNull() : context.source.mapValues { $0.anyValue },
            "params": params.mapValues { $0.anyValue },
            "shelf": shelfList,
            "app": [
                "name": "胖虎阅读",
                "version": info["CFBundleShortVersionString"]
                    as? String ?? "",
                "build": info["CFBundleVersion"] as? String ?? "",
                "platform": "ios",
                "dark": night,
            ] as [String: Any],
        ]
        for (key, value) in context.extra {
            if ctx[key] == nil { ctx[key] = value.anyValue }
        }
        // 只读宿主快照：cay.app.info / cay.shelf.* 的数据源，
        // 脚本侧由 prelude 把它挂成函数（见 hostPrelude）。
        let bookURL = context.book["bookUrl"]?.displayText ?? ""
        var shelfObject: [String: Any] = [
            "list": shelfList, "count": shelf.books.count,
        ]
        if !bookURL.isEmpty {
            shelfObject["contains"] = shelf.contains(bookURL)
            if let found = shelf.book(byUrl: bookURL) {
                shelfObject["get"] = [
                    "name": found.name, "author": found.author,
                    "bookUrl": found.bookUrl, "tocUrl": found.tocUrl,
                    "coverUrl": found.coverUrl,
                    "sourceId": found.sourceID,
                    "sourceName": found.sourceName,
                    "group": found.group ?? "",
                    "progressIndex": found.progressIndex,
                    "chapterCount": found.chapterCount,
                ] as [String: Any]
            } else {
                shelfObject["get"] = NSNull()
            }
        } else {
            shelfObject["contains"] = false
            shelfObject["get"] = NSNull()
        }
        ctx["__hostSnapshot"] = [
            "app": ["info": ctx["app"] ?? [String: Any]()] as [String: Any],
            "shelf": shelfObject,
        ] as [String: Any]
        return ctx
    }

    /// 把只读快照挂成 cay.app.info() / cay.shelf.list()/get()/contains()。
    /// 快照是数据副本，脚本改它影响不到宿主；不提供任何写接口。
    static let hostPrelude = """
    (function() {
      var snap = ctx.__hostSnapshot || {};
      cay.app = { info: function() { return snap.app ? snap.app.info : null; } };
      cay.shelf = {
        list: function() { return snap.shelf ? snap.shelf.list : []; },
        get: function() { return snap.shelf ? snap.shelf.get : null; },
        contains: function() { return !!(snap.shelf && snap.shelf.contains); }
      };
    })();
    """

    // MARK: 内嵌 JS

    @MainActor
    static func runInline(
        spec: LayoutProviderSpec, ctx: [String: Any]
    ) async throws -> Any? {
        let script = spec.inlineScript
        guard script.utf8.count
                <= LayoutProviderLimits.maxInlineScriptBytes else {
            throw LayoutContainerError.message("内嵌 JS 过大（上限 48KB）")
        }
        let body = functionBody(of: script)
        // ScriptRuntime 的 cay.http 是同步请求，await 直接去掉即可；
        // async 函数体口径与孤岛一致，执行环境是同步沙箱。
        let syncBody = stripAwait(body)
        let wrapped = """
        (function(ctx) {
        \(hostPrelude)
        \(syncBody)
        })(ctx)
        """
        return try await evaluate(
            script: wrapped, ctx: ctx,
            timeout: spec.timeout, allowHTTP: spec.allowHTTP)
    }

    // MARK: 远程 JS

    @MainActor
    static func runRemote(
        spec: LayoutProviderSpec, ctx: [String: Any]
    ) async throws -> Any? {
        guard let url = URL(string: spec.scriptSource),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw LayoutContainerError.message(
                "script-src 只允许 http/https 地址")
        }
        var request = URLRequest(
            url: url, timeoutInterval: max(5, spec.timeout))
        request.setValue("PanghuReader", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(
            for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw LayoutContainerError.message(
                "远程 JS 下载失败（状态码 \(http.statusCode)）")
        }
        guard data.count <= LayoutProviderLimits.maxRemoteScriptBytes else {
            throw LayoutContainerError.message("远程 JS 过大（上限 256KB）")
        }
        guard let script = String(data: data, encoding: .utf8) else {
            throw LayoutContainerError.message("远程 JS 不是 UTF-8 文本")
        }
        let entry = !spec.call.isEmpty ? spec.call
            : (!spec.provide.isEmpty ? spec.provide : "provide")
        guard SourceModule.isValidFunctionName(entry) else {
            throw LayoutContainerError.message(
                "远程 JS 入口名不合法：\(entry)")
        }
        let syncScript = stripAwait(script)
        let wrapped = """
        (function(ctx) {
        \(hostPrelude)
        \(syncScript)
        ;
        var __entry = (typeof \(entry) !== "undefined") ? \(entry) : null;
        if (typeof __entry !== "function") {
          return { __panghuError: "远程 JS 没有入口函数 \(entry)（用 provide/call 指定）" };
        }
        return __entry(ctx);
        })(ctx)
        """
        return try await evaluate(
            script: wrapped, ctx: ctx,
            timeout: spec.timeout, allowHTTP: spec.allowHTTP)
    }

    // MARK: 书源/模块函数

    @MainActor
    static func runModule(
        spec: LayoutProviderSpec, ctx: [String: Any]
    ) async throws -> Any? {
        let store = SourceModuleStore.shared
        let module: SourceModule?
        if !spec.module.isEmpty {
            module = store.module(
                id: spec.module,
                sourceID: spec.source.isEmpty ? nil : spec.source)
        } else {
            module = store.applicableModules(sourceID: spec.source).first
        }
        guard let module else {
            throw LayoutContainerError.message(
                "书源/模块函数不可用：未找到模块"
                + (spec.module.isEmpty ? "" : "「\(spec.module)」")
                + (spec.source.isEmpty ? "" : "（书源 \(spec.source)）")
                + "，请先在书源模块管理里安装并启用")
        }
        guard !spec.call.isEmpty else {
            throw LayoutContainerError.message(
                "书源/模块数据容器缺少 call 函数名")
        }
        var moduleCtx = SourceModuleEngine.makeContext(
            module: module, operation: "layout",
            book: nil, result: nil)
        for (key, value) in ctx where moduleCtx[key] == nil {
            moduleCtx[key] = value
        }
        moduleCtx["params"] = ctx["params"] ?? [:]
        return try await SourceModuleEngine.runFunction(
            module: module, function: spec.call,
            ctx: moduleCtx, timeout: spec.timeout)
    }

    // MARK: 工具

    /// ScriptRuntime.evaluate 是同步阻塞，挪后台队列跑不卡主线程。
    static func evaluate(
        script: String, ctx: [String: Any],
        timeout: TimeInterval, allowHTTP: Bool
    ) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try ScriptRuntime.evaluate(
                        script: script, ctx: ctx, timeout: timeout,
                        allowHTTP: allowHTTP, store: [:])
                })
            }
        }
    }

    /// 内嵌脚本两种写法都收：async function(ctx) { 函数体 } 整段，
    /// 或直接写函数体。整段时抽出花括号内的函数体。
    static func functionBody(of script: String) -> String {
        let trimmed = script.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let prefixes = ["async function", "function"]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            guard let open = trimmed.firstIndex(of: "{"),
                  let close = trimmed.lastIndex(of: "}"),
                  open < close else {
                return script
            }
            // 确认 { 前面是参数表，避免把对象字面量误判成函数。
            let head = trimmed[..<open]
            if head.contains("("), head.contains(")") {
                return String(trimmed[trimmed.index(after: open)..<close])
            }
            return script
        }
        if trimmed.hasPrefix("async (") || trimmed.hasPrefix("("),
           trimmed.contains("=>") {
            guard let open = trimmed.firstIndex(of: "{"),
                  let close = trimmed.lastIndex(of: "}"),
                  open < close else {
                return script
            }
            return String(trimmed[trimmed.index(after: open)..<close])
        }
        return script
    }

    /// 去掉 await 关键字（沙箱内 cay.http 同步返回）。
    /// 只动词边界处的 await，不碰字符串里的同名文本的概率问题
    /// 用正则词边界压到最低；脚本作者写 "await" 字符串属极小概率。
    static func stripAwait(_ script: String) -> String {
        script.replacingOccurrences(
            of: "\\bawait\\s+",
            with: "",
            options: .regularExpression)
    }
}
