
import Foundation
import SwiftUI
import UIKit

/// 四期主题叠加 CSS-1 阅读区地基 + 五期 CSS-2/3 补全
/// （::match/::before/::after/content 替换/:js/@js/js()/http()/
/// httpJSON()/图片气泡/非阅读区域，照抄孤岛 CSS_GUIDE.md 明示子集）。
/// 胖虎 19 主题/精选背景原图/自定义六色作底座，CSS 为可选叠加层：
/// 空 CSS = 现有行为逐字不变；解析/脚本/联网失败只忽略该条并回退
/// 底座，绝不白屏。脚本走 ScriptRuntime 沙箱，远程值走
/// ReaderCSSRemoteCache（首次空、后台请求、到数通知重排）。
enum ReaderCSSRegion: String, Codable, CaseIterable, Identifiable,
                       Equatable, Hashable {
    case content, title, hot, chapter
    // 五期非阅读区域：编辑器可选，书架/详情已消费基础颜色/背景，
    // 其余区域先解析打包待各页消费（空 CSS 行为不变）。
    case shelf, detail, explore, menu, header, footer, comment
    // 六期 CSS-4 收尾：楼中楼 / 播放卡片 / 有声书页 / 听书页。
    // dayCSS/nightCSS 字典键不变（rawValue），主题包与编辑器
    // allCases 自动含新区域；旧包缺键 = 空 CSS，行为不变。
    case replies, player, audio, tts
    // ⑥补齐：作者说独立区域（此前无区域、CSS 写了不生效）。
    case author
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .content: return "正文"
        case .title: return "标题"
        case .hot: return "热评"
        case .chapter: return "本章说"
        case .shelf: return "书架"
        case .detail: return "详情"
        case .explore: return "发现"
        case .menu: return "菜单"
        case .header: return "顶栏"
        case .footer: return "底栏"
        case .comment: return "评论"
        case .replies: return "楼中楼"
        case .player: return "播放卡片"
        case .audio: return "有声书页"
        case .tts: return "听书页"
        case .author: return "作者说"
        }
    }
    var sample: String {
        switch self {
        case .content:
            return "/* 正文：热门段落换色，气泡变红 */\n[count>=100] { color: #8A6D3B; }\n[count>=500] .bubble { color: #e5484d; -cay-bubble-number-color: #fff; }\n@dark { color: #D6D3D8; }"
        case .title:
            return "/* 标题：居中 + 底边线 */\nh1 { text-align: center; border-bottom: 1px solid #A9A9A9; padding-bottom: 8px; }"
        case .hot:
            return "/* 热评：橙色标签 */\n.label { color: #fff; background: #E07B39; border-radius: 6px; }"
        case .chapter:
            return "/* 本章说：标题换色 */\n.header { color: #B48642; }\n@dark { .header { color: #D9A55B; } }"
        case .shelf:
            return "/* 书架：卡片底色与书名色，背景图可用 url(asset:名称) */\n.card { background: #FFF8EC; border-radius: 12px; padding: 8px; }\n.title { color: #8A6D3B; }\n@dark { .card { background: #1C1C22; } .title { color: #D9A55B; } }"
        case .detail:
            return "/* 详情：页背景与标题色 */\nbody { background: #FFF8EC; }\n.title { color: #8A6D3B; }"
        case .explore:
            return "/* 发现：页底色（本区目前只有 body 子选择器） */\nbody { background: #FFF8EC; }"
        case .menu:
            return "/* 菜单：整体底色 + 菜单项/进度行分开写 */\nbody { background: #FFFFFF; color: #333333; }\n.menu .item { color: #8A6D3B; }\n[item=toc] { color: #E07B39; }\n.progress { color: #999999; }"
        case .header:
            return "/* 顶栏：整体底色 + 标题/图标分开写 */\nbody { background: #FFF8EC; color: #8A6D3B; }\n.header .title { color: #5A4632; }\n.icon { color: #E07B39; }"
        case .footer:
            return "/* 底栏：整体底色 + HUD 文字分开写 */\nbody { background: #FFF8EC; color: #8A6D3B; }\n.footer .text { color: #E07B39; }"
        case .comment:
            return "/* 评论：卡片底色 + 用户名/正文分开写 */\n.card { background: #FFF8EC; border-radius: 12px; }\n.comment .user { color: #E07B39; }\n.text { color: #5A4632; }\n@dark { .card { background: #1C1C22; } .text { color: #D9A55B; } }"
        case .replies:
            return "/* 楼中楼：回复卡底色与正文色 */\n.card { background: #FFF8EC; border-radius: 10px; padding: 8px; }\n.replies .user { color: #E07B39; }\n.text { color: #5A4632; }\n@dark { .card { background: #1C1C22; } .text { color: #D9A55B; } }"
        case .player:
            return "/* 播放卡片：玻璃底（本区目前只有 body 子选择器） */\nbody { background: glass; -cay-glass-tint: #FFF3DC; border-radius: capsule; color: #8A6D3B; }\n@dark { body { -cay-glass-tint: #2A2A33; color: #D9A55B; } }"
        case .audio:
            return "/* 有声书页：页背景与文字色，背景图可用 url(asset:名称)（本区目前只有 body） */\nbody { background: #FFF8EC; color: #5A4632; }\n@dark { body { background: #141419; color: #D6D3D8; } }"
        case .tts:
            return "/* 听书页：页背景与正文色 */\nbody { background: #FFF8EC; color: #5A4632; }\n@dark { body { background: #141419; color: #D6D3D8; } }"
        case .author:
            return "/* 作者说：标题/用户名/正文分开写 */\n.header { color: #B48642; }\n.user { color: #E07B39; }\n.text { color: #5A4632; }\n@dark { .text { color: #D9A55B; } }"
        }
    }
    /// 阅读区（读 reader.theme）：正文/标题/热评/本章说/评论/
    /// 楼中楼/菜单/顶底栏/听书页；其余为应用区（读 app.theme）。
    /// 指定主题该区域为空时回退另一边（见 ReaderCSSRegionResolver）。
    var isReadingRegion: Bool {
        switch self {
        case .content, .title, .hot, .chapter, .comment, .replies,
             .menu, .header, .footer, .tts, .author:
            return true
        case .shelf, .detail, .explore, .player, .audio:
            return false
        }
    }

    // MARK: 分区域子选择器注册表（优化4 第一阶段）

    /// 本区已接线的子选择器清单（name = CSS 类名，如 .item）。
    /// 硬口径：只登记代码里真有 resolve(part:)/readerCSSRegion
    /// 接线的 part，不写没接的；新增接线必须同步登记，编辑器
    /// 与后代祖先匹配（.menu .item / .card .user）都以此为准。
    /// 整体样式（裸规则/body/*/.card/.main 对 part=nil 的作用）
    /// 不在此列，见 ReaderCSSSheet 匹配兼容层注释。
    var parts: [(name: String, displayName: String)] {
        switch self {
        case .content:
            return [("bubble", "段评气泡")]
        case .title:
            return [("text", "标题文字")]
        case .hot:
            return [("body", "热评卡整体"), ("label", "热评标签"),
                    ("user", "用户名"), ("text", "热评正文")]
        case .chapter:
            return [("body", "本章说整体"), ("header", "本章说标题"),
                    ("count", "总数"), ("more", "查看全部"),
                    ("text", "评论正文")]
        case .shelf:
            return [("body", "书架页"), ("header", "书架标题"),
                    ("menu", "书架菜单"), ("capsule", "分组胶囊"),
                    ("footer", "多选底栏"), ("card", "书卡"),
                    ("title", "书名"), ("author", "作者")]
        case .detail:
            return [("body", "详情页"), ("title", "书名"),
                    ("author", "作者"), ("intro", "简介")]
        case .explore:
            return [("body", "发现/搜索页")]
        case .menu:
            return [("body", "菜单整体"), ("progress", "进度行"),
                    ("row", "菜单行"), ("item", "菜单项")]
        case .header:
            return [("body", "顶栏整体"), ("back", "返回按钮"),
                    ("title", "书名/章节名"), ("subtitle", "副标题"),
                    ("icon", "书签/更多图标")]
        case .footer:
            return [("body", "底栏整体"), ("text", "HUD 文字")]
        case .comment:
            return [("body", "评论面板"), ("card", "评论卡"),
                    ("user", "用户名"), ("text", "评论正文")]
        case .replies:
            return [("body", "楼中楼整体"), ("card", "回复卡"),
                    ("user", "用户名"), ("text", "回复正文")]
        case .player:
            return [("body", "播放卡片")]
        case .audio:
            return [("body", "有声书页")]
        case .tts:
            return [("body", "听书页")]
        case .author:
            return [("body", "作者说整体"), ("header", "作者说标题"),
                    ("user", "用户名"), ("text", "评论正文"),
                    ("more", "查看全部")]
        }
    }
    /// 子选择器名清单（parts 的便捷投影）。
    var partNames: [String] { parts.map { $0.name } }

    /// 全区通用 ctx 键：每个区域求值时都存在（调用方没传的
    /// 取 ReaderCSSContext 默认值，如 index=0/total=1）。
    /// region/part 由求值入口按当前区域/子选择器补齐，
    /// [part=item]、ctx.region、attr(part) 靠它们。
    static let commonContextKeys: [String] = [
        "text", "length", "count", "index", "total", "dark",
        "width", "height", "pageMode", "region", "part",
    ]
    /// 本区 ctx 数据键全集 = 通用键 + 该区调用方实传的 extra 键
    /// （以各接线点 extra 字典为准，新增 extra 键须同步登记）。
    var contextKeys: [String] {
        Self.commonContextKeys + regionContextKeys
    }
    private var regionContextKeys: [String] {
        switch self {
        case .content, .title, .chapter, .footer:
            return []
        case .hot:
            return ["user", "likes", "author"]
        case .shelf:
            return ["layout", "group", "shelfProgressStyle",
                    "selected", "name", "author", "kind"]
        case .detail:
            return ["book", "name", "author", "kind"]
        case .explore:
            return ["mode", "source", "query"]
        case .menu:
            return ["item", "itemIndex", "pageText",
                    "progress", "progressPercent"]
        case .header:
            return ["book", "chapter", "icon", "bookmarked"]
        case .comment:
            return ["tab", "paragraph", "user", "likes",
                    "replies", "author"]
        case .replies:
            return ["user", "likes", "author", "replyTo"]
        case .player, .audio:
            return ["title"]
        case .tts:
            return ["speaking", "paused", "engine"]
        case .author:
            return ["user", "likes"]
        }
    }
}

/// CSS 求值上下文：数据面按 CSS_GUIDE「各处可用的数据」阅读区子集。
struct ReaderCSSContext: Equatable {
    var text: String = ""
    var count: Int = 0
    var index: Int = 0
    var total: Int = 1
    var dark: Bool = false
    var width: Double = 390
    var height: Double = 844
    var pageMode: String = "curl"
    var extra: [String: String] = [:]
    /// 当前 CSS 区域 rawValue（如 "menu"）与子选择器名
    /// （如 "item"；整体求值 part=nil 时为 ""，不用 "body"
    /// 冒充，免得 [part=body] 误伤整体规则）。带默认值放
    /// extra 之后：既有初始化点全是带标签参数，不受影响；
    /// 求值入口（resolve/resolvePseudo/matchStyles）自动补齐，
    /// 调用方已显式给非空值时不覆盖。
    var region: String = ""
    var part: String = ""

    func value(_ name: String) -> String? {
        switch name {
        case "text": return text
        case "count": return String(count)
        case "index": return String(index)
        case "total": return String(total)
        case "region": return region
        case "part": return part
        case "dark": return dark ? "1" : "0"
        case "width": return String(Int(width))
        case "height": return String(Int(height))
        case "pageMode", "page-mode": return pageMode
        case "length": return String(text.count)
        default: return extra[name] ?? extra[name.replacingOccurrences(of: "-", with: "")]
        }
    }
    func number(_ name: String) -> Double? {
        value(name).flatMap { Double($0) }
    }
    var isLandscape: Bool { width > height }
}

/// 一处求值后的样式：属性名 → 已展开 var/calc/attr/模板的值。
struct ReaderCSSStyle: Equatable {
    var values: [String: String] = [:]
    var isEmpty: Bool { values.isEmpty }
    subscript(_ name: String) -> String? { values[name] }
    var isHidden: Bool {
        values["display"]?.lowercased() == "none"
            || values["visibility"]?.lowercased() == "collapse"
    }
    var isInvisible: Bool { values["visibility"]?.lowercased() == "hidden" }

    func color(_ name: String) -> UIColor? {
        values[name].flatMap { ReaderCSSValue.color($0) }
    }
    func swiftUIColor(_ name: String) -> Color? {
        color(name).map { Color($0) }
    }
    /// 长度换算：px/pt 原值，em/rem 相对 baseFontSize，% 相对 base，
    /// vw/vh/vmin/vmax 按视口。无单位按 px。
    func length(_ name: String, baseFontSize: Double, percentBase: Double? = nil,
                viewport: CGSize = CGSize(width: 390, height: 844)) -> Double? {
        guard let raw = values[name] else { return nil }
        return ReaderCSSValue.length(raw, baseFontSize: baseFontSize,
                                     percentBase: percentBase ?? baseFontSize,
                                     viewport: viewport)
    }
    func number(_ name: String) -> Double? {
        guard let raw = values[name] else { return nil }
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("%") { return Double(t.dropLast()).map { $0 / 100 } }
        return Double(t)
    }
    /// content 文字部分：引号文字拼接，纯图片/none/normal 返回 nil
    /// （标签类消费方据此回退原文字，不显示 url(...) 原文）。
    var contentText: String? { contentPlainText }
}

enum ReaderCSSValue {
    static let namedColors: [String: String] = [
        "black": "#000000", "white": "#ffffff", "red": "#ff0000",
        "green": "#008000", "blue": "#0000ff", "yellow": "#ffff00",
        "orange": "#ffa500", "purple": "#800080", "pink": "#ffc0cb",
        "brown": "#a52a2a", "gray": "#808080", "grey": "#808080",
        "gold": "#ffd700", "navy": "#000080", "teal": "#008080",
        "silver": "#c0c0c0", "maroon": "#800000", "olive": "#808000",
        "lime": "#00ff00", "aqua": "#00ffff", "cyan": "#00ffff",
        "magenta": "#ff00ff", "fuchsia": "#ff00ff", "coral": "#ff7f50",
        "salmon": "#fa8072", "khaki": "#f0e68c", "beige": "#f5f5dc",
        "ivory": "#fffff0", "lavender": "#e6e6fa", "violet": "#ee82ee",
        "indigo": "#4b0082", "crimson": "#dc143c", "tomato": "#ff6347",
        "turquoise": "#40e0d0", "skyblue": "#87ceeb", "steelblue": "#4682b4",
        "seagreen": "#2e8b57", "forestgreen": "#228b22", "darkred": "#8b0000",
        "darkblue": "#00008b", "darkgreen": "#006400", "lightblue": "#add8e6",
        "lightgreen": "#90ee90", "hotpink": "#ff69b4", "deeppink": "#ff1493",
        "chocolate": "#d2691e", "sienna": "#a0522d", "tan": "#d2b48c",
        "wheat": "#f5deb3", "snow": "#fffafa", "azure": "#f0ffff",
        "mintcream": "#f5fffa", "honeydew": "#f0fff0", "aliceblue": "#f0f8ff",
        "ghostwhite": "#f8f8ff", "whitesmoke": "#f5f5f5", "gainsboro": "#dcdcdc",
        "lightgray": "#d3d3d3", "lightgrey": "#d3d3d3", "darkgray": "#a9a9a9",
        "darkgrey": "#a9a9a9", "dimgray": "#696969", "slategray": "#708090",
        "rebeccapurple": "#663399",
    ]

    static func color(_ raw: String) -> UIColor? {
        var t = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if t == "transparent" || t == "none" { return .clear }
        if let hex = namedColors[t] { t = hex }
        if t.hasPrefix("#") {
            let hex = String(t.dropFirst())
            func comp(_ s: Substring) -> CGFloat? {
                UInt64(s, radix: 16).map { CGFloat($0) / 255 }
            }
            switch hex.count {
            case 3, 4:
                let chars = Array(hex)
                func dup(_ c: Character) -> CGFloat? { comp(Substring(String([c, c]))) }
                guard let r = dup(chars[0]), let g = dup(chars[1]), let b = dup(chars[2])
                else { return nil }
                let a = hex.count == 4 ? (dup(chars[3]) ?? 1) : 1
                return UIColor(red: r, green: g, blue: b, alpha: a)
            case 6, 8:
                let idx = Array(hex)
                func pair(_ i: Int) -> CGFloat? { comp(Substring(String(idx[i...(i + 1)]))) }
                guard let r = pair(0), let g = pair(2), let b = pair(4) else { return nil }
                let a = hex.count == 8 ? (pair(6) ?? 1) : 1
                return UIColor(red: r, green: g, blue: b, alpha: a)
            default: return nil
            }
        }
        // rgb()/rgba()/hsl()/hsla()：逗号或空格分隔，alpha 可用 / 分隔。
        for fn in ["rgba", "rgb", "hsla", "hsl"] where t.hasPrefix(fn + "(") && t.hasSuffix(")") {
            let inner = String(t.dropFirst(fn.count + 1).dropLast())
                .replacingOccurrences(of: "/", with: ",")
            let parts = inner.split(whereSeparator: { $0 == "," || $0 == " " })
                .map { String($0) }.filter { !$0.isEmpty }
            guard parts.count >= 3 else { return nil }
            func num(_ s: String, scale: Double) -> CGFloat? {
                if s.hasSuffix("%") { return Double(s.dropLast()).map { CGFloat($0 / 100 * scale) } }
                return Double(s).map { CGFloat($0 / scale) }
            }
            let alpha: CGFloat = parts.count >= 4 ? (num(parts[3], scale: 1) ?? 1) : 1
            if fn.hasPrefix("rgb") {
                guard let r = num(parts[0], scale: 255), let g = num(parts[1], scale: 255),
                      let b = num(parts[2], scale: 255) else { return nil }
                return UIColor(red: r, green: g, blue: b, alpha: alpha)
            }
            guard let h = Double(parts[0].replacingOccurrences(of: "deg", with: "")),
                  let s = num(parts[1], scale: 1), let l = num(parts[2], scale: 1)
            else { return nil }
            // HSL → HSB 近似换算（CSS_GUIDE 明示 hsl 支持）。
            let sat = Double(s), lig = Double(l)
            let brightness = lig + sat * min(lig, 1 - lig)
            let saturation = brightness == 0 ? 0 : 2 * (1 - lig / brightness)
            return UIColor(hue: CGFloat((h.truncatingRemainder(dividingBy: 360) + 360)
                                        .truncatingRemainder(dividingBy: 360) / 360),
                           saturation: CGFloat(saturation),
                           brightness: CGFloat(brightness), alpha: alpha)
        }
        return nil
    }

    static func length(_ raw: String, baseFontSize: Double, percentBase: Double,
                       viewport: CGSize) -> Double? {
        let t = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let keywords: [String: Double] = [
            "xx-small": 9, "x-small": 10, "small": 13, "medium": 16,
            "large": 18, "x-large": 24, "xx-large": 32,
            "thin": 1, "medium-border": 3, "thick": 5,
        ]
        if let v = keywords[t] { return v }
        if t == "normal" { return nil }
        let units: [(String, Double)] = [
            ("vmin", min(viewport.width, viewport.height) / 100),
            ("vmax", max(viewport.width, viewport.height) / 100),
            ("vw", viewport.width / 100), ("vh", viewport.height / 100),
            ("rem", baseFontSize), ("em", baseFontSize),
            ("px", 1), ("pt", 1), ("%", percentBase / 100),
        ]
        for (unit, factor) in units where t.hasSuffix(unit) {
            return Double(t.dropLast(unit.count)).map { $0 * factor }
        }
        return Double(t)
    }

    /// calc/min/max/clamp 算术：+ - * / 与括号，操作数带单位先换算 px。
    static func evaluateCalc(_ raw: String, baseFontSize: Double,
                             percentBase: Double, viewport: CGSize) -> Double? {
        var expr = raw.trimmingCharacters(in: .whitespaces)
        for fn in ["calc", "min", "max", "clamp"] {
            if expr.lowercased().hasPrefix(fn + "(") && expr.hasSuffix(")") {
                let inner = String(expr.dropFirst(fn.count + 1).dropLast())
                if fn == "calc" {
                    return evaluateCalc(inner, baseFontSize: baseFontSize,
                                        percentBase: percentBase, viewport: viewport)
                }
                let args = splitTopLevel(inner, separator: ",").compactMap {
                    evaluateCalc($0, baseFontSize: baseFontSize,
                                 percentBase: percentBase, viewport: viewport)
                }
                guard !args.isEmpty else { return nil }
                switch fn {
                case "min": return args.min()
                case "max": return args.max()
                default:
                    guard args.count == 3 else { return nil }
                    return min(max(args[1], args[0]), args[2])
                }
            }
        }
        // 词法：数字（含单位）与运算符。
        var tokens: [String] = []
        var i = expr.startIndex
        while i < expr.endIndex {
            let c = expr[i]
            if c == " " || c == "\t" { i = expr.index(after: i); continue }
            if "+-*/()".contains(c) {
                // 负号紧贴数字时并入数字（calc 里 - 需空格，宽容处理）。
                tokens.append(String(c)); i = expr.index(after: i); continue
            }
            var j = i
            while j < expr.endIndex && !" +-*/()".contains(expr[j]) {
                j = expr.index(after: j)
            }
            tokens.append(String(expr[i..<j])); i = j
        }
        var pos = 0
        func parseExpr() -> Double? {
            guard var lhs = parseTerm() else { return nil }
            while pos < tokens.count && (tokens[pos] == "+" || tokens[pos] == "-") {
                let op = tokens[pos]; pos += 1
                guard let rhs = parseTerm() else { return nil }
                lhs = op == "+" ? lhs + rhs : lhs - rhs
            }
            return lhs
        }
        func parseTerm() -> Double? {
            guard var lhs = parseFactor() else { return nil }
            while pos < tokens.count && (tokens[pos] == "*" || tokens[pos] == "/") {
                let op = tokens[pos]; pos += 1
                guard let rhs = parseFactor(), op == "*" || rhs != 0 else { return nil }
                lhs = op == "*" ? lhs * rhs : lhs / rhs
            }
            return lhs
        }
        func parseFactor() -> Double? {
            guard pos < tokens.count else { return nil }
            if tokens[pos] == "(" {
                pos += 1
                let v = parseExpr()
                if pos < tokens.count && tokens[pos] == ")" { pos += 1 }
                return v
            }
            if tokens[pos] == "-" { pos += 1; return parseFactor().map { -$0 } }
            if tokens[pos] == "+" { pos += 1; return parseFactor() }
            let tok = tokens[pos]; pos += 1
            if tok.lowercased().hasPrefix("calc(") || tok.lowercased().hasPrefix("min(")
                || tok.lowercased().hasPrefix("max(") || tok.lowercased().hasPrefix("clamp(") {
                return evaluateCalc(tok, baseFontSize: baseFontSize,
                                    percentBase: percentBase, viewport: viewport)
            }
            return length(tok, baseFontSize: baseFontSize,
                          percentBase: percentBase, viewport: viewport)
        }
        expr = tokens.joined(separator: " ")
        _ = expr
        let result = parseExpr()
        return pos == tokens.count ? result : nil
    }

    static func splitTopLevel(_ s: String, separator: Character) -> [String] {
        var parts: [String] = []
        var depth = 0
        var current = ""
        var inString: Character?
        for c in s {
            if let q = inString {
                current.append(c)
                if c == q { inString = nil }
                continue
            }
            if c == "\"" || c == "'" { inString = c; current.append(c); continue }
            if c == "(" || c == "[" { depth += 1 }
            if c == ")" || c == "]" { depth -= 1 }
            if c == separator && depth == 0 {
                parts.append(current); current = ""
            } else {
                current.append(c)
            }
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// 解析后的一张样式表（一个区域一份）。求值按
/// !important > 选择器优先级 > 书写顺序层叠（CSS_GUIDE 明示）。
struct ReaderCSSSheet: Equatable {
    struct Declaration: Equatable {
        var property: String
        var value: String
        var important: Bool
        var order: Int
    }
    struct Rule: Equatable {
        var selectors: [String]
        var declarations: [Declaration]
        var conditions: [String]
    }
    /// 本表所属区域（parse 时传入，resolved/resolver/编辑器/
    /// MCP 均已传）。nil = 调用方没给区域：后代祖先按宽容
    /// 回退匹配（任一区域名/任一区 part 名放行），其余语义
    /// 与旧版一致；区域名作末段（.menu 本身）只在 region
    /// 已知时才认作本区整体。
    var region: ReaderCSSRegion? = nil
    var rules: [Rule] = []
    /// @js{} 脚本块（书写顺序）：求值期先跑，返回对象合并进 ctx
    /// 环境，无顶层 return 的块作 js()/:js 的前置助手代码。
    var scripts: [String] = []
    var warnings: [String] = []
    var errors: [String] = []
    var isEmpty: Bool { rules.isEmpty && scripts.isEmpty }
    /// 是否含五期高级面（伪元素/脚本/联网值），消费方据此走新路。
    var hasAdvanced: Bool {
        if !scripts.isEmpty { return true }
        return rules.contains { rule in
            rule.selectors.contains { $0.contains("::") }
                || rule.declarations.contains {
                    $0.value.contains("js(") || $0.value.contains("http(")
                        || $0.value.contains("httpJSON(")
                }
        }
    }
    var hasMatchRules: Bool {
        rules.contains { $0.selectors.contains { $0.contains("::match(") } }
    }
    var hasPseudoRules: Bool {
        rules.contains {
            $0.selectors.contains {
                $0.contains("::before") || $0.contains("::after")
            }
        }
    }

    /// 几何类属性：改断行/行高/页边界/附件尺寸，进 layoutKey 与
    /// geometryFingerprint，失效后预排队列后台追赶（方案 §1.4）。
    static let geometryProperties: Set<String> = [
        "font", "font-size", "font-family", "font-weight", "font-style",
        "line-height", "letter-spacing", "text-indent", "text-align",
        "margin", "margin-top", "margin-bottom", "margin-left", "margin-right",
        "padding", "padding-top", "padding-bottom", "padding-left", "padding-right",
        "display", "content", "line-clamp", "-webkit-line-clamp", "max-lines",
        "width", "height", "min-width", "min-height", "max-width", "max-height",
        "border-width", "border-top-width", "border-bottom-width",
        "border-left-width", "border-right-width", "border",
        "white-space", "text-overflow", "-cay-bubble", "vertical-align",
        "baseline-shift", "font-variant-numeric",
    ]
    /// 已知属性全集（CSS_GUIDE「全部属性」）；不在此集的提示不支持并忽略。
    static let knownProperties: Set<String> = geometryProperties.union([
        "color", "text-transform", "text-decoration", "text-decoration-line",
        "text-decoration-style", "text-decoration-color", "text-shadow",
        "-webkit-text-stroke", "-webkit-text-stroke-width", "-webkit-text-stroke-color",
        "text-stroke", "text-stroke-width", "text-stroke-color",
        "text-background", "-cay-text-background", "mark", "opacity",
        "visibility", "position", "transform", "rotate", "scale", "translate",
        "translate-x", "translate-y", "-cay-translate-x", "-cay-translate-y",
        "filter", "z-index", "pointer-events", "background", "background-color",
        "background-image", "background-size", "background-position",
        "background-repeat", "box-shadow", "border-color", "border-style",
        "border-top", "border-right", "border-bottom", "border-left",
        "border-top-color", "border-bottom-color", "border-left-color",
        "border-right-color", "border-top-style", "border-bottom-style",
        "border-left-style", "border-right-style", "border-radius",
        "size", "order", "-cay-bubble-text", "-cay-bubble-number-color",
        "-cay-bubble-image",
        // 六期 CSS-4 长尾：形状/玻璃变体与 tint/背景不透明度/胶囊。
        "-cay-shape", "-cay-glass-variant", "-cay-glass-tint",
        "-cay-background-opacity", "background-glass", "capsule",
        "background-opacity", "-cay-capsule",
    ])

    var geometryFingerprint: String { fingerprint(geometry: true) }
    var colorFingerprint: String { fingerprint(geometry: false) }
    private func fingerprint(geometry: Bool) -> String {
        var parts: [String] = []
        var usesRemote = false
        for rule in rules {
            for decl in rule.declarations {
                // 五期新属性双指纹：伪元素/::match（字重/字体改断行）、
                // js()/http() 值（结果未知先按几何+颜色都失效）、
                // content/-cay-bubble（进排版）一律同时进两类指纹，
                // 到数/改脚本必重排+重绘，不串旧页。
                let advanced = rule.selectors.contains { $0.contains("::") }
                    || decl.value.contains("js(")
                    || decl.value.contains("http(")
                    || decl.value.contains("httpJSON(")
                    || decl.property == "content"
                    || decl.property == "-cay-bubble"
                    || decl.property == "-cay-bubble-image"
                if decl.value.contains("http(")
                    || decl.value.contains("httpJSON(")
                    || decl.value.contains("url(http") {
                    usesRemote = true
                }
                guard advanced
                    || Self.geometryProperties.contains(decl.property) == geometry
                    || decl.property.hasPrefix("--") else { continue }
                parts.append(rule.selectors.joined(separator: ",")
                             + rule.conditions.joined(separator: "&")
                             + "{" + decl.property + ":" + decl.value + "}")
            }
        }
        if !scripts.isEmpty {
            parts.append("@js{" + scripts.joined(separator: "\n") + "}")
        }
        if usesRemote {
            parts.append("remote-v\(ReaderCSSRemoteCache.shared.version)")
        }
        return parts.isEmpty ? "" : CurlLayoutDiskCache.stableHash(parts.joined(separator: ";"))
    }

    // MARK: 解析

    static func parse(_ source: String,
                      region: ReaderCSSRegion? = nil) -> ReaderCSSSheet {
        var sheet = ReaderCSSSheet()
        sheet.region = region
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sheet }
        var text = source
        // 弯引号/全角标点兼容（CSS_GUIDE 明示，只兼容用作语法的）。
        let replacements: [(String, String)] = [
            ("“", "\""), ("”", "\""), ("‘", "'"), ("’", "'"),
            ("：", ":"), ("；", ";"), ("｛", "{"), ("｝", "}"),
            ("，", ","), ("（", "("), ("）", ")"),
        ]
        for (from, to) in replacements {
            text = text.replacingOccurrences(of: from, with: to)
        }
        text = stripComments(text)
        var order = 0
        parseBlock(text, parentSelectors: nil, conditions: [],
                   into: &sheet, order: &order)
        return sheet
    }

    private static func stripComments(_ s: String) -> String {
        var result = ""
        var i = s.startIndex
        var inString: Character?
        while i < s.endIndex {
            let c = s[i]
            if let q = inString {
                result.append(c)
                if c == q { inString = nil }
                i = s.index(after: i)
                continue
            }
            if c == "\"" || c == "'" || c == "`" {
                inString = c; result.append(c); i = s.index(after: i); continue
            }
            let next = s.index(after: i)
            if c == "/" && next < s.endIndex && s[next] == "*" {
                var j = s.index(after: next)
                while j < s.endIndex {
                    let k = s.index(after: j)
                    if s[j] == "*" && k < s.endIndex && s[k] == "/" {
                        j = s.index(after: k); break
                    }
                    j = k
                }
                i = j
                continue
            }
            result.append(c)
            i = next
        }
        return result
    }

    /// 递归解析一块：声明（prop:value;）、规则（selector{...}）、
    /// @规则（@dark/@media/@if/...{...}）。裸声明归整体选择器。
    private static func parseBlock(_ text: String, parentSelectors: [String]?,
                                   conditions: [String],
                                   into sheet: inout ReaderCSSSheet,
                                   order: inout Int) {
        var i = text.startIndex
        func skipSpace() {
            while i < text.endIndex && text[i].isWhitespace { i = text.index(after: i) }
        }
        while true {
            skipSpace()
            guard i < text.endIndex else { break }
            // 读到顶层 { ; 或块尾，区分声明与规则头。
            var j = i
            var depth = 0
            var inString: Character?
            var found: Character?
            while j < text.endIndex {
                let c = text[j]
                if let q = inString {
                    if c == q { inString = nil }
                } else if c == "\"" || c == "'" || c == "`" {
                    inString = c
                } else if c == "(" || c == "[" {
                    depth += 1
                } else if c == ")" || c == "]" {
                    depth -= 1
                } else if depth == 0 && (c == "{" || c == ";" || c == "}") {
                    found = c; break
                }
                j = text.index(after: j)
            }
            let head = String(text[i..<j]).trimmingCharacters(in: .whitespacesAndNewlines)
            if found == "{" {
                // 找配对 }
                var k = text.index(after: j)
                var braceDepth = 1
                var inStr: Character?
                while k < text.endIndex && braceDepth > 0 {
                    let c = text[k]
                    if let q = inStr {
                        if c == q { inStr = nil }
                    } else if c == "\"" || c == "'" || c == "`" {
                        inStr = c
                    } else if c == "{" {
                        braceDepth += 1
                    } else if c == "}" {
                        braceDepth -= 1
                        if braceDepth == 0 { break }
                    }
                    k = text.index(after: k)
                }
                guard braceDepth == 0 else {
                    sheet.errors.append("花括号不配对：\(head.prefix(40))")
                    break
                }
                let inner = String(text[text.index(after: j)..<k])
                i = text.index(after: k)
                handleRule(head: head, inner: inner, parentSelectors: parentSelectors,
                           conditions: conditions, into: &sheet, order: &order)
            } else {
                // 声明或残句。
                if !head.isEmpty {
                    if head.hasPrefix("@") {
                        sheet.warnings.append("不支持的 @ 规则已忽略：\(head.prefix(40))")
                    } else if let decl = parseDeclaration(head, order: order, sheet: &sheet) {
                        order += 1
                        sheet.rules.append(Rule(
                            selectors: parentSelectors ?? ["*"],
                            declarations: [decl], conditions: conditions))
                    }
                }
                if found == nil { break }
                i = text.index(after: j)
            }
        }
    }

    private static func handleRule(head: String, inner: String,
                                   parentSelectors: [String]?,
                                   conditions: [String],
                                   into sheet: inout ReaderCSSSheet,
                                   order: inout Int) {
        let lower = head.lowercased()
        if lower.hasPrefix("@dark") || lower.hasPrefix("@light") {
            let cond = lower.hasPrefix("@dark") ? "dark" : "light"
            parseBlock(inner, parentSelectors: parentSelectors,
                       conditions: conditions + [cond], into: &sheet, order: &order)
            return
        }
        if lower.hasPrefix("@media") || lower.hasPrefix("@container") {
            let query = String(head.drop(while: { !$0.isWhitespace }))
                .trimmingCharacters(in: .whitespaces)
            parseBlock(inner, parentSelectors: parentSelectors,
                       conditions: conditions + ["media:" + query],
                       into: &sheet, order: &order)
            return
        }
        if lower.hasPrefix("@supports") {
            // @supports (prop: value)：属性已知才成立。
            let query = String(head.drop(while: { !$0.isWhitespace }))
                .trimmingCharacters(in: .whitespaces)
            parseBlock(inner, parentSelectors: parentSelectors,
                       conditions: conditions + ["supports:" + query],
                       into: &sheet, order: &order)
            return
        }
        if lower.hasPrefix("@layer") {
            parseBlock(inner, parentSelectors: parentSelectors,
                       conditions: conditions, into: &sheet, order: &order)
            return
        }
        if lower.hasPrefix("@if") || lower.hasPrefix("@else") {
            // @else if / @else 在块外串联的完整语义需前瞻；CSS-1 按
            // 独立条件块处理：@else 取反上一条件无法在此判定，记警告
            // 并按条件本身求值（@else 无条件时恒成立由调用方避免误用）。
            var query = head
            if lower.hasPrefix("@else if") {
                query = String(head.dropFirst("@else if".count))
            } else if lower.hasPrefix("@else") {
                query = String(head.dropFirst("@else".count))
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    sheet.warnings.append("@else 独立块按恒成立处理，请改用 @if 条件")
                    parseBlock(inner, parentSelectors: parentSelectors,
                               conditions: conditions, into: &sheet, order: &order)
                    return
                }
            } else {
                query = String(head.dropFirst("@if".count))
            }
            parseBlock(inner, parentSelectors: parentSelectors,
                       conditions: conditions + ["if:" + query.trimmingCharacters(in: .whitespaces)],
                       into: &sheet, order: &order)
            return
        }
        if lower.hasPrefix("@js") {
            // @js{} 脚本块：原文存下，求值期在 ScriptRuntime 沙箱跑；
            // 花括号配对已在 parseBlock 完成（字符串/模板串内不计）。
            let script = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            if script.utf8.count > ScriptRuntime.maxScriptBytes {
                sheet.errors.append("@js 脚本超过 256KB 上限，已忽略")
            } else if !script.isEmpty {
                sheet.scripts.append(script)
            }
            return
        }
        if lower.hasPrefix("@") {
            sheet.warnings.append("不支持的 @ 规则已忽略：\(head.prefix(40))")
            return
        }
        if head.isEmpty {
            sheet.errors.append("单独的 { } 没有选择器，是无效规则")
            return
        }
        // 普通选择器规则：与父选择器组合（嵌套 & / 后代）。
        let own = ReaderCSSValue.splitTopLevel(head, separator: ",")
        var combined: [String] = []
        if let parents = parentSelectors {
            for parent in parents {
                for sel in own {
                    if sel.contains("&") {
                        combined.append(sel.replacingOccurrences(of: "&", with: parent))
                    } else {
                        combined.append(parent + " " + sel)
                    }
                }
            }
        } else {
            combined = own
        }
        parseBlock(inner, parentSelectors: combined,
                   conditions: conditions, into: &sheet, order: &order)
    }

    private static func parseDeclaration(_ head: String, order: Int,
                                         sheet: inout ReaderCSSSheet) -> Declaration? {
        // 找顶层冒号（值里可含 :// 等，属性名在第一个冒号前）。
        guard let colon = head.firstIndex(of: ":") else {
            sheet.errors.append("无法解析的声明：\(head.prefix(40))")
            return nil
        }
        let property = String(head[..<colon])
            .trimmingCharacters(in: .whitespaces).lowercased()
        var value = String(head[head.index(after: colon)...])
            .trimmingCharacters(in: .whitespaces)
        guard !property.isEmpty, !value.isEmpty else {
            sheet.errors.append("空声明：\(head.prefix(40))")
            return nil
        }
        var important = false
        if value.lowercased().hasSuffix("!important") {
            important = true
            value = String(value.dropLast("!important".count))
                .trimmingCharacters(in: .whitespaces)
        }
        if !property.hasPrefix("--") && !knownProperties.contains(property) {
            sheet.warnings.append("不支持的属性「\(property)」已忽略")
            return nil
        }
        // js()/http()/httpJSON() 值五期已支持，求值期展开，
        // 失败/未到数时整条声明回退底座（见 expandValue）。
        // margin/padding 简写展开为四边，后续消费只认长写。
        return Declaration(property: property, value: value,
                           important: important, order: order)
    }

    // MARK: 求值

    /// 求值入口统一补齐 ctx.region/ctx.part：region 取本表
    /// 所属区域，part 取本次求值的子选择器（nil 整体 = ""，
    /// 见 ReaderCSSContext.part 注释）。调用方已显式给非空
    /// 值时不覆盖（调用方口径优先）。
    private func filledContext(part: String?,
                               context: ReaderCSSContext) -> ReaderCSSContext {
        var filled = context
        if filled.region.isEmpty, let region {
            filled.region = region.rawValue
        }
        if filled.part.isEmpty {
            filled.part = part ?? ""
        }
        return filled
    }

    /// 求某一部分（part=nil 为整体）的样式。ctx 提供数据面。
    /// 五期：@js 先跑出环境，:js/js()/http() 在此展开；::match 与
    /// ::before/::after 结果以 JSON 载荷挂在 values 保留键上，
    /// 只拿到样式的消费方（滚动正文/标签）也能消费。
    func resolve(part: String?, context: ReaderCSSContext,
                 baseFontSize: Double = 19) -> ReaderCSSStyle {
        let resolvedContext = filledContext(part: part, context: context)
        let env = scriptEnvironment(context: resolvedContext)
        let matched = collectMatched(part: part, context: resolvedContext,
                                     env: env)
        var style = cascaded(matched: matched, context: resolvedContext,
                             env: env, baseFontSize: baseFontSize)
        if hasMatchRules,
           let payload = ReaderCSSPayload.encodeMatch(
               matchStyles(basePart: part, context: resolvedContext,
                           baseFontSize: baseFontSize, env: env)) {
            style.values[ReaderCSSPayload.matchKey] = payload
        }
        if hasPseudoRules {
            if let payload = ReaderCSSPayload.encodeStyle(
                resolvePseudo(basePart: part, pseudo: "before",
                              context: resolvedContext,
                              baseFontSize: baseFontSize, env: env)) {
                style.values[ReaderCSSPayload.beforeKey] = payload
            }
            if let payload = ReaderCSSPayload.encodeStyle(
                resolvePseudo(basePart: part, pseudo: "after",
                              context: resolvedContext,
                              baseFontSize: baseFontSize, env: env)) {
                style.values[ReaderCSSPayload.afterKey] = payload
            }
        }
        return style
    }

    /// @js{} 环境：逐块在沙箱跑，返回对象合并进环境（供 js()/:js
    /// 以 ctx 键读取）；失败的块跳过回退，不白屏。结果有缓存。
    func scriptEnvironment(context: ReaderCSSContext) -> [String: Any] {
        guard !scripts.isEmpty else { return [:] }
        var env: [String: Any] = [:]
        for script in scripts {
            if case .success(let value) = ReaderCSSScriptCache.shared.evaluate(
                script: script, context: context, extraEnv: env),
               let dict = value as? [String: Any] {
                for (key, item) in dict { env[key] = item }
            }
        }
        return env
    }

    /// js(表达式) 求值：无顶层 return 的 @js 块作前置助手同上下文
    /// 拼接（定义的函数/变量在表达式里可用）；失败返回 failure，
    /// 调用方整条声明回退底座。
    func evaluateJS(expression: String, context: ReaderCSSContext,
                    env: [String: Any]) -> Result<Any?, Error> {
        let prelude = scripts
            .filter { !ScriptRuntime.hasTopLevelReturn($0) }
            .joined(separator: "\n")
        let script = prelude.isEmpty
            ? expression
            : prelude + "\nreturn (" + expression + ");"
        return ReaderCSSScriptCache.shared.evaluate(
            script: script, context: context, extraEnv: env)
    }

    /// 脚本返回值真值判定（:js 条件用）。
    static func scriptTruthy(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull:
            return false
        case let bool as Bool:
            return bool
        case let number as NSNumber:
            return number.doubleValue != 0
        case let string as String:
            return !string.isEmpty && string.lowercased() != "false"
        default:
            return true
        }
    }

    private func collectMatched(part: String?, context: ReaderCSSContext,
                                env: [String: Any])
        -> [(specificity: Int, decl: Declaration)] {
        var matched: [(specificity: Int, decl: Declaration)] = []
        for rule in rules {
            guard rule.conditions.allSatisfy({
                conditionHolds($0, context: context, env: env)
            }) else { continue }
            var best: Int?
            for selector in rule.selectors {
                if let spec = match(selector: selector, part: part,
                                    context: context, env: env) {
                    best = max(best ?? -1, spec)
                }
            }
            guard let specificity = best else { continue }
            for decl in rule.declarations {
                matched.append((specificity, decl))
            }
        }
        return matched
    }

    /// 层叠求值：!important > 优先级 > 书写顺序，后写覆盖；
    /// js()/http() 展开失败的声明整条丢弃（回退底座）。
    private func cascaded(matched: [(specificity: Int, decl: Declaration)],
                          context: ReaderCSSContext, env: [String: Any],
                          baseFontSize: Double,
                          extraVariables: [String: String] = [:])
        -> ReaderCSSStyle {
        let sorted = matched.sorted {
            if $0.decl.important != $1.decl.important { return !$0.decl.important }
            if $0.specificity != $1.specificity { return $0.specificity < $1.specificity }
            return $0.decl.order < $1.decl.order
        }
        var variables = extraVariables
        for entry in sorted where entry.decl.property.hasPrefix("--") {
            variables[entry.decl.property] = entry.decl.value
        }
        var values: [String: String] = [:]
        for entry in sorted where !entry.decl.property.hasPrefix("--") {
            guard let expanded = expandValue(
                entry.decl.value, property: entry.decl.property,
                variables: variables, context: context, env: env,
                baseFontSize: baseFontSize) else { continue }
            for (prop, val) in Self.expandShorthand(entry.decl.property, expanded) {
                values[prop] = val
            }
        }
        return ReaderCSSStyle(values: values)
    }

    /// 整体定义的自定义属性（伪元素/::match 共用）。
    private func overallVariables(context: ReaderCSSContext,
                                  env: [String: Any]) -> [String: String] {
        var variables: [String: String] = [:]
        for entry in collectMatched(part: nil, context: context, env: env)
        where entry.decl.property.hasPrefix("--") {
            variables[entry.decl.property] = entry.decl.value
        }
        return variables
    }

    // MARK: ::before / ::after / ::match

    /// 求伪元素样式：basePart=nil 为整体（p::before），
    /// basePart="label" 为部分（.label::after）。无规则返回空样式。
    func resolvePseudo(basePart: String?, pseudo: String,
                       context: ReaderCSSContext,
                       baseFontSize: Double = 19,
                       env: [String: Any]? = nil) -> ReaderCSSStyle {
        let resolvedContext = filledContext(part: basePart,
                                            context: context)
        let environment = env ?? scriptEnvironment(context: resolvedContext)
        var matched: [(specificity: Int, decl: Declaration)] = []
        for rule in rules {
            guard rule.conditions.allSatisfy({
                conditionHolds($0, context: resolvedContext, env: environment)
            }) else { continue }
            var best: Int?
            for selector in rule.selectors {
                if let spec = pseudoSpecificity(
                    selector: selector, basePart: basePart, pseudo: pseudo,
                    context: resolvedContext, env: environment) {
                    best = max(best ?? -1, spec)
                }
            }
            guard let specificity = best else { continue }
            for decl in rule.declarations {
                matched.append((specificity, decl))
            }
        }
        guard !matched.isEmpty else { return ReaderCSSStyle() }
        return cascaded(matched: matched, context: resolvedContext,
                        env: environment, baseFontSize: baseFontSize,
                        extraVariables: overallVariables(
                            context: resolvedContext, env: environment))
    }

    /// ::match(/正则/flags) 规则集：逐条带模式与层叠序，
    /// 应用时按（优先级，书写顺序）覆盖，重叠后者赢。
    func matchStyles(basePart: String?, context: ReaderCSSContext,
                     baseFontSize: Double = 19,
                     env: [String: Any]? = nil) -> [ReaderCSSMatchRule] {
        let resolvedContext = filledContext(part: basePart,
                                            context: context)
        let environment = env ?? scriptEnvironment(context: resolvedContext)
        var result: [ReaderCSSMatchRule] = []
        for rule in rules {
            guard rule.conditions.allSatisfy({
                conditionHolds($0, context: resolvedContext, env: environment)
            }) else { continue }
            for selector in rule.selectors {
                guard let parsed = matchSelector(
                    selector, basePart: basePart,
                    context: resolvedContext, env: environment) else { continue }
                let matched = rule.declarations.map {
                    (specificity: parsed.specificity, decl: $0)
                }
                let style = cascaded(
                    matched: matched, context: resolvedContext,
                    env: environment, baseFontSize: baseFontSize,
                    extraVariables: overallVariables(
                        context: resolvedContext, env: environment))
                result.append(ReaderCSSMatchRule(
                    pattern: parsed.pattern, flags: parsed.flags,
                    specificity: parsed.specificity,
                    order: rule.declarations.first?.order ?? 0,
                    style: style))
            }
        }
        return result
    }

    /// 选择器末段拆伪元素：返回（前缀复合段，伪元素名，::match 参数）。
    /// 祖先段与普通选择器同口径（整体/本区名/本区 part 名），
    /// 故 .menu .item::before、.header .title::after 可用。
    private func splitPseudoElement(_ selector: String,
                                    context: ReaderCSSContext,
                                    env: [String: Any])
        -> (prefix: String, pseudo: String, argument: String?)? {
        let compounds = Self.splitCompounds(selector)
        guard let last = compounds.last,
              compounds.dropLast().allSatisfy({
                  ancestorMatches($0, context: context, env: env)
              }),
              let marker = last.range(of: "::") else { return nil }
        let prefix = String(last[..<marker.lowerBound])
        let rest = String(last[marker.upperBound...])
        let name = String(rest.prefix(while: {
            $0.isLetter || $0.isNumber || $0 == "-"
        })).lowercased()
        var argument: String?
        let afterName = rest.dropFirst(name.count)
        if afterName.hasPrefix("(") {
            let full = String(afterName)
            guard let close = Self.matchingParen(full, from: full.startIndex)
            else { return nil }
            argument = String(full[full.index(after: full.startIndex)..<close])
        }
        return (prefix, name, argument)
    }

    private func pseudoSpecificity(selector: String, basePart: String?,
                                   pseudo: String,
                                   context: ReaderCSSContext,
                                   env: [String: Any]) -> Int? {
        guard let split = splitPseudoElement(selector, context: context,
                                             env: env),
              split.pseudo == pseudo else { return nil }
        return prefixSpecificity(split.prefix, basePart: basePart,
                                 context: context, env: env)
            .map { $0 + 10 }
    }

    private func matchSelector(_ selector: String, basePart: String?,
                               context: ReaderCSSContext,
                               env: [String: Any])
        -> (pattern: String, flags: String, specificity: Int)? {
        guard let split = splitPseudoElement(selector, context: context,
                                             env: env),
              split.pseudo == "match",
              let argument = split.argument,
              let literal = Self.parseRegexLiteral(argument),
              let specificity = prefixSpecificity(
                split.prefix, basePart: basePart,
                context: context, env: env)
        else { return nil }
        return (literal.pattern, literal.flags, specificity + 10)
    }

    /// 伪元素前缀匹配：空前缀 = 整体；其余按普通复合段匹配 basePart。
    private func prefixSpecificity(_ prefix: String, basePart: String?,
                                   context: ReaderCSSContext,
                                   env: [String: Any]) -> Int? {
        if prefix.isEmpty {
            return basePart == nil ? 0 : nil
        }
        return matchCompound(prefix, part: basePart,
                             context: context, env: env)
    }

    /// /正则/flags、"正则"、裸正则 三形态解析。
    static func parseRegexLiteral(_ raw: String)
        -> (pattern: String, flags: String)? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("/") {
            var lastSlash: String.Index?
            var i = t.index(after: t.startIndex)
            while i < t.endIndex {
                if t[i] == "/" && t[t.index(before: i)] != "\\" {
                    lastSlash = i
                }
                i = t.index(after: i)
            }
            guard let slash = lastSlash else { return nil }
            let pattern = String(t[t.index(after: t.startIndex)..<slash])
            let flags = String(t[t.index(after: slash)...])
            return pattern.isEmpty ? nil : (pattern, flags)
        }
        if (t.hasPrefix("\"") && t.hasSuffix("\""))
            || (t.hasPrefix("'") && t.hasSuffix("'")), t.count >= 2 {
            let pattern = String(t.dropFirst().dropLast())
            return pattern.isEmpty ? nil : (pattern, "")
        }
        return t.isEmpty ? nil : (t, "")
    }

    private static func expandShorthand(_ property: String,
                                        _ value: String) -> [(String, String)] {
        if property == "margin" || property == "padding" {
            let parts = value.split(separator: " ").map(String.init)
            guard (1...4).contains(parts.count) else { return [(property, value)] }
            let top = parts[0]
            let right = parts.count > 1 ? parts[1] : top
            let bottom = parts.count > 2 ? parts[2] : top
            let left = parts.count > 3 ? parts[3] : right
            return [("\(property)-top", top), ("\(property)-right", right),
                    ("\(property)-bottom", bottom), ("\(property)-left", left)]
        }
        if property == "font" {
            // font: bold 18px/1.6 serif
            var result: [(String, String)] = []
            let tokens = value.split(separator: " ").map(String.init)
            for token in tokens {
                let lower = token.lowercased()
                if ["bold", "normal", "light", "medium", "semibold", "heavy"].contains(lower)
                    || Int(lower) != nil {
                    result.append(("font-weight", lower))
                } else if ["italic", "oblique"].contains(lower) {
                    result.append(("font-style", lower))
                } else if token.contains("/") {
                    let pair = token.split(separator: "/").map(String.init)
                    if pair.count == 2 {
                        result.append(("font-size", pair[0]))
                        result.append(("line-height", pair[1]))
                    }
                } else if ReaderCSSValue.length(token, baseFontSize: 16,
                                                percentBase: 16,
                                                viewport: CGSize(width: 390, height: 844)) != nil
                            && token.contains(where: { $0.isNumber }) {
                    result.append(("font-size", token))
                } else {
                    result.append(("font-family", token))
                }
            }
            return result.isEmpty ? [(property, value)] : result
        }
        if property == "background" {
            // background: 颜色 / glass / none / url(...) ... 底色
            let lower = value.lowercased()
            if lower == "glass" || lower == "liquid-glass" {
                return [("background-glass", "1")]
            }
            if ReaderCSSValue.color(value) != nil {
                return [("background-color", value)]
            }
            // 含 url 的复合写法：抽 url 与尾随颜色。
            var result: [(String, String)] = []
            if let inner = ReaderCSSContent.urlInner(value) {
                result.append(("background-image", "url(\(inner))"))
            }
            for token in value.split(separator: " ").map(String.init)
            where ReaderCSSValue.color(token) != nil {
                result.append(("background-color", token))
            }
            return result.isEmpty ? [(property, value)] : result
        }
        if property == "border" || property.hasPrefix("border-")
            && !property.contains("-width") && !property.contains("-color")
            && !property.contains("-style") && property != "border-radius" {
            if value.lowercased() == "none" {
                return [(property + "-width", "0")]
            }
            var result: [(String, String)] = []
            for token in value.split(separator: " ").map(String.init) {
                let lower = token.lowercased()
                if ["solid", "dashed", "dotted", "none"].contains(lower) {
                    result.append((property + "-style", lower))
                } else if ReaderCSSValue.color(token) != nil {
                    result.append((property + "-color", token))
                } else {
                    result.append((property + "-width", token))
                }
            }
            return result.isEmpty ? [(property, value)] : result
        }
        return [(property, value)]
    }

    /// var()/js()/http()/httpJSON()/calc()/env()/attr()/{{模板}} 展开。
    /// js/http 失败或远程未到数返回 nil，整条声明回退底座；
    /// 其它展开失败保留原文，消费方解析不出就回退，不白屏。
    private func expandValue(_ raw: String, property: String,
                             variables: [String: String],
                             context: ReaderCSSContext,
                             env: [String: Any],
                             baseFontSize: Double) -> String? {
        var value = raw
        // var(--x, fallback) 迭代展开（防环上限 8 轮）。
        for _ in 0..<8 {
            guard let start = value.range(of: "var(") else { break }
            guard let close = Self.matchingParen(value, from: start.lowerBound) else { break }
            let inner = String(value[value.index(start.lowerBound, offsetBy: 4)..<close])
            let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
            let name = args.first ?? ""
            let replacement = variables[name]
                ?? (args.count > 1 ? args.dropFirst().joined(separator: ",") : "")
            value.replaceSubrange(start.lowerBound...close, with: replacement)
        }
        // js(表达式) / http(url[, ttl]) / httpJSON(url[, ttl])[.路径]
        guard let scriptExpanded = expandScriptFunctions(
            value, property: property, context: context, env: env)
        else { return nil }
        value = scriptExpanded
        // attr(name, default)
        while let start = value.range(of: "attr("),
              let close = Self.matchingParen(value, from: start.lowerBound) {
            let inner = String(value[value.index(start.lowerBound, offsetBy: 5)..<close])
            let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
            let replacement = args.first.flatMap { context.value($0) }
                ?? (args.count > 1 ? args.dropFirst().joined(separator: ",") : "")
            value.replaceSubrange(start.lowerBound...close, with: replacement)
        }
        // env(safe-area-inset-*, default)：阅读区安全区由布局管，CSS 里按 0/默认。
        while let start = value.range(of: "env("),
              let close = Self.matchingParen(value, from: start.lowerBound) {
            let inner = String(value[value.index(start.lowerBound, offsetBy: 4)..<close])
            let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
            let replacement = args.count > 1 ? args.dropFirst().joined(separator: ",") : "0px"
            value.replaceSubrange(start.lowerBound...close, with: replacement)
        }
        // {{模板}}：{{name}} / {{name==1?a:b}} / {{a<=b?x:y}} 简单计算与条件。
        while let start = value.range(of: "{{"),
              let end = value.range(of: "}}", range: start.upperBound..<value.endIndex) {
            let expr = String(value[start.upperBound..<end.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            value.replaceSubrange(start.lowerBound..<end.upperBound,
                                  with: Self.evaluateTemplate(expr, context: context))
        }
        // calc/min/max/clamp：整值或嵌在长度里时求成 px。
        let lower = value.lowercased()
        for fn in ["calc(", "min(", "max(", "clamp("] {
            if lower.hasPrefix(fn) {
                if let v = ReaderCSSValue.evaluateCalc(
                    value, baseFontSize: baseFontSize, percentBase: baseFontSize,
                    viewport: CGSize(width: context.width, height: context.height)) {
                    return String(format: "%.2fpx", v)
                }
            }
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    /// js()/http()/httpJSON() 展开：可整值可嵌在复合值里。
    /// http 首次未到数/失败冷却中返回 nil（整条回退底座，
    /// 后台请求到数后通知重排）；ttl 默认 300 秒。
    private func expandScriptFunctions(_ raw: String, property: String,
                                       context: ReaderCSSContext,
                                       env: [String: Any]) -> String? {
        var value = raw
        // 防死循环：同一值最多展开 8 个函数。
        for _ in 0..<8 {
            guard let found = Self.findScriptFunction(in: value) else {
                return value
            }
            let inner = String(value[value.index(
                found.range.lowerBound, offsetBy: found.name.count + 1) ..< found.close])
            var replacement: String?
            var consumedEnd = found.close
            switch found.name {
            case "js":
                switch evaluateJS(expression: inner, context: context, env: env) {
                case .success(let result):
                    replacement = Self.stringifyScriptResult(result)
                case .failure:
                    return nil
                }
            case "http", "httpJSON":
                let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
                guard let urlArg = args.first else { return nil }
                let urlString = Self.unquote(urlArg)
                let ttl = args.count > 1
                    ? (Double(args[1].trimmingCharacters(in: .whitespaces)) ?? 300)
                    : 300
                guard let remote = ReaderCSSRemoteCache.shared.value(
                    urlString: urlString, ttl: ttl) else { return nil }
                if found.name == "http" {
                    replacement = remote.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                } else {
                    // httpJSON(url).a.b 路径取值；无路径给原文。
                    var path = ""
                    var cursor = value.index(after: found.close)
                    if cursor < value.endIndex && value[cursor] == "." {
                        cursor = value.index(after: cursor)
                        while cursor < value.endIndex
                                && (value[cursor].isLetter
                                    || value[cursor].isNumber
                                    || value[cursor] == "_"
                                    || value[cursor] == ".") {
                            path.append(value[cursor])
                            cursor = value.index(after: cursor)
                        }
                        consumedEnd = value.index(before: cursor)
                    }
                    if path.isEmpty {
                        replacement = remote.trimmingCharacters(
                            in: .whitespacesAndNewlines)
                    } else {
                        replacement = Self.jsonPathValue(remote, path: path)
                    }
                }
            default:
                return value
            }
            guard var text = replacement else { return nil }
            // content 的脚本/远程结果是纯文字时补引号，
            // 免得被 content 解析拆成裸词丢空格。
            if property == "content"
                && found.range.lowerBound == value.startIndex
                && consumedEnd == value.index(before: value.endIndex)
                && !text.hasPrefix("\"") && !text.hasPrefix("'")
                && !text.contains("url(") {
                text = "\"" + text.replacingOccurrences(of: "\"", with: "'") + "\""
            }
            value.replaceSubrange(found.range.lowerBound...consumedEnd,
                                  with: text)
        }
        return value
    }

    /// 找值里第一个 js(/http(/httpJSON(（函数名不被标识符前缀粘连）。
    private static func findScriptFunction(in value: String)
        -> (name: String, range: Range<String.Index>, close: String.Index)? {
        var best: (name: String, range: Range<String.Index>, close: String.Index)?
        for name in ["httpJSON", "http", "js"] {
            var searchFrom = value.startIndex
            while let range = value.range(
                of: name + "(", range: searchFrom..<value.endIndex) {
                let preceded = range.lowerBound > value.startIndex
                    && (value[value.index(before: range.lowerBound)].isLetter
                        || value[value.index(before: range.lowerBound)] == "-"
                        || value[value.index(before: range.lowerBound)] == "_")
                if !preceded,
                   let close = matchingParen(value, from: range.lowerBound) {
                    if best == nil
                        || range.lowerBound < best!.range.lowerBound {
                        best = (name, range, close)
                    }
                    break
                }
                searchFrom = range.upperBound
            }
        }
        return best
    }

    private static func unquote(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if (t.hasPrefix("\"") && t.hasSuffix("\""))
            || (t.hasPrefix("'") && t.hasSuffix("'")), t.count >= 2 {
            return String(t.dropFirst().dropLast())
        }
        return t
    }

    /// 脚本结果转 CSS 值串：null/undefined 返回 nil（整条回退）。
    private static func stringifyScriptResult(_ value: Any?) -> String? {
        // Bool 与 NSNumber(1) 条件转换会串，先按 CF 类型判布尔。
        if let value, CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(),
           let bool = value as? Bool {
            return bool ? "true" : "false"
        }
        switch value {
        case nil, is NSNull:
            return nil
        case let number as NSNumber:
            let double = number.doubleValue
            if double == double.rounded() && abs(double) < 1e15 {
                return String(Int(double))
            }
            return String(double)
        case let string as String:
            return string
        default:
            if let data = try? JSONSerialization.data(withJSONObject: value!),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return String(describing: value!)
        }
    }

    /// httpJSON 路径取值：a.b.0.c，末端转值串。
    private static func jsonPathValue(_ json: String, path: String) -> String? {
        guard let data = json.data(using: .utf8),
              var current = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        for component in path.split(separator: ".").map(String.init) {
            if let dict = current as? [String: Any],
               let next = dict[component] {
                current = next
            } else if let array = current as? [Any],
                      let index = Int(component),
                      array.indices.contains(index) {
                current = array[index]
            } else {
                return nil
            }
        }
        return stringifyScriptResult(current)
    }

    private static func matchingParen(_ s: String, from: String.Index) -> String.Index? {
        var depth = 0
        var i = from
        var inString: Character?
        while i < s.endIndex {
            let c = s[i]
            if let q = inString {
                if c == q { inString = nil }
            } else if c == "\"" || c == "'" || c == "`" {
                inString = c
            } else if c == "(" {
                depth += 1
            } else if c == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i = s.index(after: i)
        }
        return nil
    }

    private static func evaluateTemplate(_ expr: String,
                                         context: ReaderCSSContext) -> String {
        if let q = expr.firstIndex(of: "?"),
           let colon = expr[q...].firstIndex(of: ":") {
            let cond = String(expr[..<q])
            let yes = String(expr[expr.index(after: q)..<colon])
            let no = String(expr[expr.index(after: colon)...])
            return evaluateComparison(cond, context: context) ? yes : no
        }
        if let v = context.value(expr) { return v }
        return expr
    }

    /// a<=b / a==b / a!=b / a>b / a<b / a>=b，a 可为数据名。
    private static func evaluateComparison(_ expr: String,
                                           context: ReaderCSSContext) -> Bool {
        let t = expr.trimmingCharacters(in: .whitespaces)
        for op in ["<=", ">=", "==", "!=", "<", ">"] {
            if let range = t.range(of: op) {
                let lhsRaw = String(t[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                let rhsRaw = String(t[range.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                let lhs = context.number(lhsRaw) ?? Double(lhsRaw)
                let rhs = context.number(rhsRaw) ?? Double(rhsRaw)
                if let lhs, let rhs {
                    switch op {
                    case "<=": return lhs <= rhs
                    case ">=": return lhs >= rhs
                    case "==": return lhs == rhs
                    case "!=": return lhs != rhs
                    case "<": return lhs < rhs
                    default: return lhs > rhs
                    }
                }
                let lv = context.value(lhsRaw) ?? lhsRaw
                let rv = rhsRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                switch op {
                case "==": return lv == rv
                case "!=": return lv != rv
                default: return false
                }
            }
        }
        // 裸数据名：为真判定。
        if let v = context.value(t) {
            return !(v.isEmpty || v == "0" || v.lowercased() == "false")
        }
        return false
    }

    private func conditionHolds(_ condition: String,
                                context: ReaderCSSContext,
                                env: [String: Any]) -> Bool {
        if condition == "dark" { return context.dark }
        if condition == "light" { return !context.dark }
        if condition.hasPrefix("media:") {
            return Self.mediaHolds(String(condition.dropFirst(6)), context: context)
        }
        if condition.hasPrefix("supports:") {
            let query = String(condition.dropFirst(9))
                .trimmingCharacters(in: CharacterSet(charactersIn: "() "))
            let prop = query.split(separator: ":").first
                .map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            return Self.knownProperties.contains(prop)
        }
        if condition.hasPrefix("if:") {
            return ifHolds(String(condition.dropFirst(3)),
                           context: context, env: env)
        }
        return true
    }

    private static func mediaHolds(_ query: String,
                                   context: ReaderCSSContext) -> Bool {
        // 逗号任一成立；and 同时成立；not 取反。
        for alternative in ReaderCSSValue.splitTopLevel(query, separator: ",") {
            var alt = alternative.trimmingCharacters(in: .whitespaces)
            var negate = false
            if alt.lowercased().hasPrefix("not ") {
                negate = true
                alt = String(alt.dropFirst(4))
            }
            let clauses = alt.components(separatedBy: " and ")
            let holds = clauses.allSatisfy { clause -> Bool in
                let c = clause.trimmingCharacters(in: CharacterSet(charactersIn: "() "))
                if c == "prefers-color-scheme: dark" { return context.dark }
                if c == "prefers-color-scheme: light" { return !context.dark }
                if c == "orientation: landscape" { return context.isLandscape }
                if c == "orientation: portrait" { return !context.isLandscape }
                // 范围 (400px <= width <= 800px)
                if c.contains("<=") && c.contains("width") {
                    let nums = c.split(whereSeparator: { !$0.isNumber && $0 != "." })
                        .compactMap { Double($0) }
                    if nums.count == 2 {
                        return context.width >= nums[0] && context.width <= nums[1]
                    }
                }
                for (prefix, actual, isMin) in [
                    ("min-width:", context.width, true),
                    ("max-width:", context.width, false),
                    ("min-height:", context.height, true),
                    ("max-height:", context.height, false),
                ] where c.hasPrefix(prefix) {
                    let numText = c.dropFirst(prefix.count)
                        .trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: "px", with: "")
                    guard let v = Double(numText) else { return false }
                    return isMin ? actual >= v : actual <= v
                }
                // 任意数据 (page-mode: scroll)
                if let colon = c.firstIndex(of: ":") {
                    let name = String(c[..<colon]).trimmingCharacters(in: .whitespaces)
                    let expected = String(c[c.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                    return context.value(name) == expected
                }
                return true
            }
            if holds != negate { return true }
        }
        return false
    }

    private func ifHolds(_ query: String, context: ReaderCSSContext,
                         env: [String: Any]) -> Bool {
        let t = query.trimmingCharacters(in: .whitespaces)
        // or / and / not 组合（顶层切分，括号内不切）。
        for part in Self.splitLogical(t, keyword: " or ") {
            if Self.splitLogical(part, keyword: " and ").allSatisfy({
                ifAtomHolds($0, context: context, env: env)
            }) { return true }
        }
        return false
    }

    private static func splitLogical(_ s: String, keyword: String) -> [String] {
        var parts: [String] = []
        var depth = 0
        var current = ""
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "(" || c == "[" { depth += 1 }
            if c == ")" || c == "]" { depth -= 1 }
            if depth == 0 && s[i...].hasPrefix(keyword) {
                parts.append(current)
                current = ""
                i = s.index(i, offsetBy: keyword.count)
                continue
            }
            current.append(c)
            i = s.index(after: i)
        }
        parts.append(current)
        return parts
    }

    private func ifAtomHolds(_ atom: String, context: ReaderCSSContext,
                             env: [String: Any]) -> Bool {
        var t = atom.trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasPrefix("not ") {
            return !ifAtomHolds(String(t.dropFirst(4)),
                                context: context, env: env)
        }
        if t.hasPrefix("(") && t.hasSuffix(")")
            && !t.lowercased().hasPrefix("regex(")
            && !t.lowercased().hasPrefix("js(") {
            // 整段括号只剥一层且须配对到末尾（js/regex 的括号是函数括号）。
            if Self.matchingParen(t, from: t.startIndex)
                == t.index(before: t.endIndex) {
                t = String(t.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        if t.lowercased().hasPrefix("regex(") && t.hasSuffix(")") {
            let inner = String(t.dropFirst(6).dropLast())
            let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
            // regex(名字, /正则/) 或 regex(/正则/)（默认对 text）。
            if args.count == 1 {
                return Self.regexMatches(patternLiteral: args[0],
                                         text: context.text)
            }
            guard args.count == 2, let text = context.value(args[0])
            else { return false }
            return Self.regexMatches(patternLiteral: args[1], text: text)
        }
        if t.lowercased().hasPrefix("js(") && t.hasSuffix(")") {
            // :js/@if js(表达式)：沙箱求值，失败条件不成立回退底座。
            let expression = String(t.dropFirst(3).dropLast())
            switch evaluateJS(expression: expression,
                              context: context, env: env) {
            case .success(let value):
                return Self.scriptTruthy(value)
            case .failure:
                return false
            }
        }
        // (名字: 值)
        if let colon = t.firstIndex(of: ":"),
           !t.contains("<") && !t.contains(">") && !t.contains("=") {
            let name = String(t[..<colon]).trimmingCharacters(in: .whitespaces)
            let expected = String(t[t.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            return context.value(name) == expected
        }
        // (名字 ~= /正则/)
        if let range = t.range(of: "~=") {
            let name = String(t[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let pattern = String(t[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let text = context.value(name) else { return false }
            if pattern.hasPrefix("/") {
                return Self.regexMatches(patternLiteral: pattern, text: text)
            }
            return text.split(separator: " ").map(String.init).contains(pattern)
        }
        return Self.evaluateComparison(t, context: context)
    }

    static func regexMatches(patternLiteral: String, text: String) -> Bool {
        let t = patternLiteral.trimmingCharacters(in: .whitespaces)
        // 裸正则串（无 /.../flags 包裹）按无 flags 处理。
        guard t.hasPrefix("/") else {
            guard let literal = parseRegexLiteral(t),
                  let regex = try? NSRegularExpression(pattern: literal.pattern)
            else { return false }
            return regex.firstMatch(
                in: text,
                range: NSRange(location: 0,
                               length: (text as NSString).length)) != nil
        }
        // 找最后一个未转义 / 分隔 flags。
        var lastSlash: String.Index?
        var i = t.index(after: t.startIndex)
        while i < t.endIndex {
            if t[i] == "/" && t[t.index(before: i)] != "\\" { lastSlash = i }
            i = t.index(after: i)
        }
        guard let slash = lastSlash else { return false }
        let pattern = String(t[t.index(after: t.startIndex)..<slash])
        let flags = String(t[t.index(after: slash)...])
        var options: NSRegularExpression.Options = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        if flags.contains("x") { options.insert(.allowCommentsAndWhitespace) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options)
        else { return false } // 编译失败条件不成立（CSS_GUIDE 明示）
        return regex.firstMatch(in: text,
                                range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    // MARK: 选择器匹配

    private static let overallTags: Set<String> = [
        "*", "p", "h1", "body", "html", ":root", ".card", ".main",
        "div", "section", "article", "main", "header", "footer", "nav",
    ]

    /// 返回优先级（ID>类/条件/伪类>标签），不匹配返回 nil。
    private func match(selector: String, part: String?,
                       context: ReaderCSSContext,
                       env: [String: Any]) -> Int? {
        // 后代/子代：祖先须是整体、本区名或本区已登记 part 名
        // （ancestorMatches），末段匹配 part。祖先不匹配本区/
        // 注册表时整条不匹配，防 .shelf .item 串到菜单区。
        let compounds = Self.splitCompounds(selector)
        guard let last = compounds.last else { return nil }
        for ancestor in compounds.dropLast() {
            guard ancestorMatches(ancestor, context: context, env: env)
            else { return nil }
        }
        return matchCompound(last, part: part, context: context, env: env)
    }

    /// 后代祖先段是否成立（优化4 兼容层）：
    /// - 旧整体祖先（body/p/.card 等）照旧放行；带可解析
    ///   条件时真求值（[count>=500] .bubble、:dark .bubble、
    ///   body[dark=1] .item 按条件成立与否，此前条件被忽略、
    ///   与示例写法本意不符，本阶段一并修正）；未知裸标签/
    ///   #id 祖先保持旧整体口径不求值；
    /// - 本区名（.menu / menu）与本区注册表 part 名
    ///   （.card .user、.header .title）放行，其后只许跟
    ///   [条件]/:伪类且条件真求值（.menu[count>0] .item、
    ///   .card[author=1] .user）；复合类祖先（.menu.item）
    ///   不支持，整条不匹配；
    /// - region=nil（调用方没给区域）时宽容回退：任一区域名
    ///   或任一区 part 名都放行，避免直调 parse 的预览与
    ///   实际不一致（编辑器/MCP 已传 region，走严格口径）；
    /// - 纯类名/纯标签写的是别的区域名（如菜单区写 .shelf）
    ///   一律不放行；未知裸标签（span 等）保持旧整体口径。
    private func ancestorMatches(_ compound: String,
                                 context: ReaderCSSContext,
                                 env: [String: Any]) -> Bool {
        let trimmed = compound.trimmingCharacters(in: .whitespaces)
        if let parsed = Self.ancestorNameAndRest(trimmed) {
            let name = parsed.name
            let rest = parsed.rest
            let isOwnName = name == region?.rawValue
                || (region?.partNames.contains(name) ?? false)
            let isAnyKnownName = ReaderCSSRegion(rawValue: name) != nil
                || ReaderCSSRegion.allCases.contains {
                    $0.partNames.contains(name)
                }
            if isOwnName || (region == nil && isAnyKnownName) {
                if rest.isEmpty { return true }
                guard rest.hasPrefix("[") || rest.hasPrefix(":")
                else { return false }
                return matchCompound(rest, part: nil,
                                     context: context, env: env) != nil
            }
            if rest.isEmpty {
                if Self.overallTags.contains(trimmed.lowercased()) {
                    return true
                }
                if region != nil,
                   ReaderCSSRegion(rawValue: name) != nil {
                    return false
                }
                return !trimmed.hasPrefix(".")
            }
            // 整体标签/.card/.main 带条件祖先：真求值。
            let lower = trimmed.lowercased()
            if (Self.overallTags.contains(name)
                || lower.hasPrefix(".card")
                || lower.hasPrefix(".main")),
               rest.hasPrefix("[") || rest.hasPrefix(":") {
                return matchCompound(trimmed, part: nil,
                                     context: context, env: env) != nil
            }
        }
        // 条件段祖先（[count>=500] / :dark）：真求值。
        if trimmed.hasPrefix("[") || trimmed.hasPrefix(":") {
            return matchCompound(trimmed, part: nil,
                                 context: context, env: env) != nil
        }
        return Self.isOverallCompound(trimmed)
    }

    /// 祖先段拆「纯类名/纯标签名 + 其余」：.menu[count>0] →
    /// ("menu", "[count>0]")，menu → ("menu", "")。
    /// 条件段（[..]/:dark/*/#id）返回 nil，走旧整体口径。
    private static func ancestorNameAndRest(_ compound: String)
        -> (name: String, rest: String)? {
        var rest = compound
        if rest.hasPrefix(".") {
            rest = String(rest.dropFirst())
        } else if let first = rest.first, first.isLetter {
            // 裸标签名，rest 保持整段在下面统一切。
        } else {
            return nil
        }
        let name = String(rest.prefix(while: {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
        }))
        guard !name.isEmpty else { return nil }
        return (name.lowercased(), String(rest.dropFirst(name.count)))
    }

    private static func splitCompounds(_ selector: String) -> [String] {
        var compounds: [String] = []
        var depth = 0
        var current = ""
        var inString: Character?
        for c in selector {
            if let q = inString {
                current.append(c)
                if c == q { inString = nil }
                continue
            }
            if c == "\"" || c == "'" { inString = c; current.append(c); continue }
            if c == "(" || c == "[" { depth += 1 }
            if c == ")" || c == "]" { depth -= 1 }
            if depth == 0 && (c == " " || c == ">" || c == "\t") {
                let t = current.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty && t != ">" { compounds.append(t) }
                current = ""
                continue
            }
            current.append(c)
        }
        let t = current.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { compounds.append(t) }
        return compounds
    }

    private static func isOverallCompound(_ compound: String) -> Bool {
        let t = compound.trimmingCharacters(in: .whitespaces).lowercased()
        if overallTags.contains(t) { return true }
        // 带条件的整体：[count>=100] / p[..] / :dark 等无类名者。
        return !t.contains(".") || t.hasPrefix(".card") || t.hasPrefix(".main")
    }

    private func matchCompound(_ compound: String, part: String?,
                               context: ReaderCSSContext,
                               env: [String: Any]) -> Int? {
        var rest = compound.trimmingCharacters(in: .whitespaces)
        var specificity = 0
        // ::before/::after/::match 伪元素走 resolvePseudo/matchStyles，
        // 普通求值不匹配（不误伤整体样式）。
        if rest.contains("::") { return nil }
        // 标签/整体名（开头裸词或 * 或 :root）。
        if rest.hasPrefix("*") {
            specificity += 0
            rest = String(rest.dropFirst())
        } else if rest.lowercased().hasPrefix(":root") {
            rest = String(rest.dropFirst(5))
            if part != nil { return nil }
        } else if let first = rest.first, first.isLetter {
            let tag = String(rest.prefix(while: { $0.isLetter || $0.isNumber || $0 == "-" }))
            let lower = tag.lowercased()
            if lower == region?.rawValue {
                // 本区名作末段（menu/header/footer/title…）=
                // 本区整体：匹配整体（part=nil）或 body 子选择器，
                // 不串到 item/title/text 等子 part。region=nil
                // 时不认（旧行为：未知标签不匹配），编辑器/MCP
                // 已传 region，预览与实际一致。
                if part != nil && part != "body" && part != lower {
                    return nil
                }
            } else if Self.overallTags.contains(lower) {
                // 整体标签只匹配整体（part=nil）或同名 part
                // （书架/详情页级样式用 part="body" 取 body/* 规则，
                // 不混入 .card 等部分规则）。
                if part != nil && part != lower { return nil }
            } else {
                return nil // 未知标签不匹配
            }
            specificity += 1
            rest = String(rest.dropFirst(tag.count))
        }
        var sawClass = false
        while !rest.isEmpty {
            if rest.hasPrefix(".") {
                let name = String(rest.dropFirst().prefix(while: {
                    $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
                }))
                guard !name.isEmpty else { return nil }
                specificity += 10
                if name == "card" || name == "main" {
                    // .card/.main 兼容层：旧主题按整体写（part=nil
                    // 求值时命中，如书架卡/热评卡整体）；新接线
                    // part="card" 独立求值时也命中，且不串到
                    // user/text 等其它 part。.main 另作 body 别名：
                    // 容器按 part="body" 求值时 .main 规则生效
                    //（此前 body 求值漏掉 .main，写了不生效）。
                    if part != nil && part != name
                        && !(name == "main" && part == "body") {
                        return nil
                    }
                    if part == name || part == "body" { sawClass = true }
                } else if name == region?.rawValue {
                    // 本区名作末段（.menu/.header/.comment…）=
                    // 本区整体，同上只认 part=nil 或 body。
                    if part != nil && part != "body" && part != name {
                        return nil
                    }
                    if part != nil { sawClass = true }
                } else {
                    sawClass = true
                    if part != name { return nil }
                }
                rest = String(rest.dropFirst(1 + name.count))
            } else if rest.hasPrefix("#") {
                let name = String(rest.dropFirst().prefix(while: {
                    $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
                }))
                specificity += 100
                if part != name { return nil }
                rest = String(rest.dropFirst(1 + name.count))
            } else if rest.hasPrefix("[") {
                guard let close = rest.firstIndex(of: "]") else { return nil }
                let inner = String(rest[rest.index(after: rest.startIndex)..<close])
                specificity += 10
                guard Self.attributeHolds(inner, context: context) else { return nil }
                rest = String(rest[rest.index(after: close)...])
            } else if rest.hasPrefix(":") {
                guard let consumed = matchPseudo(rest, part: part,
                                                 context: context, env: env,
                                                 specificity: &specificity)
                else { return nil }
                rest = String(rest.dropFirst(consumed))
            } else {
                return nil
            }
        }
        if part == nil && sawClass { return nil }
        return specificity
    }

    /// 匹配一个伪类，返回消费字符数；不成立返回 nil。
    private func matchPseudo(_ rest: String, part: String?,
                             context: ReaderCSSContext,
                             env: [String: Any],
                             specificity: inout Int) -> Int? {
        let name = String(rest.dropFirst().prefix(while: {
            $0.isLetter || $0.isNumber || $0 == "-"
        })).lowercased()
        var consumed = 1 + name.count
        var argument: String?
        let afterName = rest.dropFirst(consumed)
        if afterName.hasPrefix("(") {
            let full = String(rest)
            guard let close = Self.matchingParen(full, from: full.startIndex) else { return nil }
            // matchingParen 从首字符找，括号在 consumed 处。
            let openIdx = full.index(full.startIndex, offsetBy: consumed)
            guard let closeIdx = Self.matchingParen(full, from: openIdx) else { return nil }
            _ = close
            argument = String(full[full.index(after: openIdx)..<closeIdx])
            consumed = full.distance(from: full.startIndex, to: closeIdx) + 1
        }
        switch name {
        case "dark":
            specificity += 10
            return context.dark ? consumed : nil
        case "light":
            specificity += 10
            return context.dark ? nil : consumed
        case "first-child":
            specificity += 10
            return context.index == 0 ? consumed : nil
        case "last-child":
            specificity += 10
            return context.index == context.total - 1 ? consumed : nil
        case "only-child":
            specificity += 10
            return context.total == 1 ? consumed : nil
        case "nth-child", "nth-last-child":
            specificity += 10
            guard let arg = argument else { return nil }
            let position = name == "nth-child"
                ? context.index + 1
                : context.total - context.index
            return Self.nthMatches(arg, position: position) ? consumed : nil
        case "not", "is", "where":
            guard let arg = argument else { return nil }
            let inners = ReaderCSSValue.splitTopLevel(arg, separator: ",")
            let specs = inners.compactMap {
                match(selector: $0, part: part, context: context, env: env)
            }
            if name == "not" {
                specificity += inners.compactMap {
                    match(selector: $0, part: part, context: context, env: env)
                }.max() ?? 10
                return specs.isEmpty ? consumed : nil
            }
            if name == "is" { specificity += specs.max() ?? 0 }
            return specs.isEmpty ? nil : consumed
        case "regex":
            specificity += 10
            guard let arg = argument else { return nil }
            let args = ReaderCSSValue.splitTopLevel(arg, separator: ",")
            // :regex(名字, /正则/) 或 :regex(/正则/)（默认对 text）。
            if args.count == 1 {
                return Self.regexMatches(patternLiteral: args[0],
                                         text: context.text) ? consumed : nil
            }
            guard args.count == 2, let text = context.value(args[0])
            else { return nil }
            return Self.regexMatches(patternLiteral: args[1],
                                     text: text) ? consumed : nil
        case "if":
            specificity += 10
            guard let arg = argument else { return nil }
            // :if 完整条件：比较/regex()/js()/and/or/not/(名字: 值)。
            return ifHolds(arg, context: context, env: env) ? consumed : nil
        case "js":
            specificity += 10
            guard let arg = argument else { return nil }
            // :js(表达式)：沙箱求值，失败不成立回退底座。
            switch evaluateJS(expression: arg, context: context, env: env) {
            case .success(let value):
                return Self.scriptTruthy(value) ? consumed : nil
            case .failure:
                return nil
            }
        default:
            // :数据名 判断数据为真。
            specificity += 10
            if let v = context.value(name) {
                return !(v.isEmpty || v == "0" || v.lowercased() == "false")
                    ? consumed : nil
            }
            return nil
        }
    }

    private static func nthMatches(_ arg: String, position: Int) -> Bool {
        let t = arg.replacingOccurrences(of: " ", with: "").lowercased()
        if t == "odd" { return position % 2 == 1 }
        if t == "even" { return position % 2 == 0 }
        if let n = Int(t) { return position == n }
        // an+b
        guard let nIdx = t.firstIndex(of: "n") else { return false }
        let aText = String(t[..<nIdx])
        let a: Int
        if aText.isEmpty || aText == "+" { a = 1 }
        else if aText == "-" { a = -1 }
        else { guard let v = Int(aText) else { return false }; a = v }
        let bText = String(t[t.index(after: nIdx)...])
        let b = bText.isEmpty ? 0 : (Int(bText) ?? 0)
        if a == 0 { return position == b }
        let diff = position - b
        return diff % a == 0 && diff / a >= 0
    }

    /// [名字] / [名字=值] / != ^= $= *= ~= |= < > <= >=，末尾 i 忽略大小写。
    private static func attributeHolds(_ inner: String,
                                       context: ReaderCSSContext) -> Bool {
        var t = inner.trimmingCharacters(in: .whitespaces)
        var insensitive = false
        if t.hasSuffix(" i") || t.hasSuffix(" I") {
            insensitive = true
            t = String(t.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        for op in ["!=", "^=", "$=", "*=", "~=", "|=", "<=", ">=", "=", "<", ">"] {
            if let range = t.range(of: op) {
                let name = String(t[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                var expected = String(t[range.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                if (expected.hasPrefix("\"") && expected.hasSuffix("\""))
                    || (expected.hasPrefix("'") && expected.hasSuffix("'")) {
                    expected = String(expected.dropFirst().dropLast())
                }
                guard let actual = context.value(name) else { return false }
                let a = insensitive ? actual.lowercased() : actual
                let e = insensitive ? expected.lowercased() : expected
                switch op {
                case "=": return a == e
                case "!=":
                    if expected.hasPrefix("/") {
                        return !Self.regexMatches(patternLiteral: expected, text: actual)
                    }
                    return a != e
                case "^=": return a.hasPrefix(e)
                case "$=": return a.hasSuffix(e)
                case "*=": return a.contains(e)
                case "~=":
                    if expected.hasPrefix("/") {
                        return Self.regexMatches(patternLiteral: expected, text: actual)
                    }
                    return a.split(separator: " ").map(String.init).contains(e)
                case "|=": return a == e || a.hasPrefix(e + "-")
                case "<", ">", "<=", ">=":
                    guard let av = Double(actual), let ev = Double(expected)
                    else { return false }
                    switch op {
                    case "<": return av < ev
                    case ">": return av > ev
                    case "<=": return av <= ev
                    default: return av >= ev
                    }
                default: return false
                }
            }
        }
        // [名字] 数据存在且为真。
        if let v = context.value(t) {
            return !(v.isEmpty || v == "0" || v.lowercased() == "false")
        }
        return false
    }
}

/// 全部区域 CSS 一次求值的打包结果（阅读器一帧内共用，避免逐段
/// 重解析）。几何/颜色指纹只含阅读区（content/title/hot/chapter）
/// 与评论颜色，非阅读区域不失效阅读排版。
struct ReaderCSSResolved: Equatable {
    var content: ReaderCSSSheet
    var title: ReaderCSSSheet
    var hot: ReaderCSSSheet
    var chapter: ReaderCSSSheet
    var shelf: ReaderCSSSheet = ReaderCSSSheet()
    var detail: ReaderCSSSheet = ReaderCSSSheet()
    var explore: ReaderCSSSheet = ReaderCSSSheet()
    var menu: ReaderCSSSheet = ReaderCSSSheet()
    var header: ReaderCSSSheet = ReaderCSSSheet()
    var footer: ReaderCSSSheet = ReaderCSSSheet()
    var comment: ReaderCSSSheet = ReaderCSSSheet()
    var replies: ReaderCSSSheet = ReaderCSSSheet()
    var player: ReaderCSSSheet = ReaderCSSSheet()
    var audio: ReaderCSSSheet = ReaderCSSSheet()
    var tts: ReaderCSSSheet = ReaderCSSSheet()
    var author: ReaderCSSSheet = ReaderCSSSheet()
    var geometryFingerprint: String = ""
    var colorFingerprint: String = ""
    var isEmpty: Bool {
        content.isEmpty && title.isEmpty && hot.isEmpty && chapter.isEmpty
            && shelf.isEmpty && detail.isEmpty && explore.isEmpty
            && menu.isEmpty && header.isEmpty && footer.isEmpty
            && comment.isEmpty && replies.isEmpty && player.isEmpty
            && audio.isEmpty && tts.isEmpty && author.isEmpty
    }
    func sheet(for region: ReaderCSSRegion) -> ReaderCSSSheet {
        switch region {
        case .content: return content
        case .title: return title
        case .hot: return hot
        case .chapter: return chapter
        case .shelf: return shelf
        case .detail: return detail
        case .explore: return explore
        case .menu: return menu
        case .header: return header
        case .footer: return footer
        case .comment: return comment
        case .replies: return replies
        case .player: return player
        case .audio: return audio
        case .tts: return tts
        case .author: return author
        }
    }
    static let empty = ReaderCSSResolved(
        content: ReaderCSSSheet(), title: ReaderCSSSheet(),
        hot: ReaderCSSSheet(), chapter: ReaderCSSSheet(),
        geometryFingerprint: "", colorFingerprint: "")
}
