
import Foundation
import SwiftUI
import UIKit

/// 四期主题叠加 CSS-1 阅读区地基（照抄孤岛 CSS_GUIDE.md 明示子集）。
/// 胖虎 19 主题/精选背景原图/自定义六色作底座，CSS 为可选叠加层：
/// 空 CSS = 现有行为逐字不变；解析失败/不支持属性只记警告并忽略该条，
/// 绝不白屏（回退底座主题）。JS（:js/@js/http）属五期 CSS-3，本期
/// 遇到记警告并跳过该条件/值，不编造语义。
enum ReaderCSSRegion: String, Codable, CaseIterable, Identifiable {
    case content, title, hot, chapter
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .content: return "正文"
        case .title: return "标题"
        case .hot: return "热评"
        case .chapter: return "本章说"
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

    func value(_ name: String) -> String? {
        switch name {
        case "text": return text
        case "count": return String(count)
        case "index": return String(index)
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
    /// content 文字：去掉引号；none/normal 返回 nil。
    var contentText: String? {
        guard let raw = values["content"] else { return nil }
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t == "none" || t == "normal" { return nil }
        if (t.hasPrefix("\"") && t.hasSuffix("\"") && t.count >= 2)
            || (t.hasPrefix("'") && t.hasSuffix("'") && t.count >= 2) {
            return String(t.dropFirst().dropLast())
        }
        return t
    }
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
    var rules: [Rule] = []
    var warnings: [String] = []
    var errors: [String] = []
    var isEmpty: Bool { rules.isEmpty }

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
    ])

    var geometryFingerprint: String { fingerprint(geometry: true) }
    var colorFingerprint: String { fingerprint(geometry: false) }
    private func fingerprint(geometry: Bool) -> String {
        var parts: [String] = []
        for rule in rules {
            for decl in rule.declarations
            where Self.geometryProperties.contains(decl.property) == geometry
                || decl.property.hasPrefix("--") {
                parts.append(rule.selectors.joined(separator: ",")
                             + rule.conditions.joined(separator: "&")
                             + "{" + decl.property + ":" + decl.value + "}")
            }
        }
        return parts.isEmpty ? "" : CurlLayoutDiskCache.stableHash(parts.joined(separator: ";"))
    }

    // MARK: 解析

    static func parse(_ source: String) -> ReaderCSSSheet {
        var sheet = ReaderCSSSheet()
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
            if c == "\"" || c == "'" {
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
                } else if c == "\"" || c == "'" {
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
                    } else if c == "\"" || c == "'" {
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
                       into: &sheet, order: &sheet, order: &order)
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
            sheet.warnings.append("@js 属五期 CSS-3，本期已忽略")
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
        if value.contains("js(") || value.contains("http(") || value.contains("httpJSON(") {
            sheet.warnings.append("js()/http() 属五期 CSS-3，属性「\(property)」本期已忽略")
            return nil
        }
        // margin/padding 简写展开为四边，后续消费只认长写。
        return Declaration(property: property, value: value,
                           important: important, order: order)
    }

    // MARK: 求值

    /// 求某一部分（part=nil 为整体）的样式。ctx 提供数据面。
    func resolve(part: String?, context: ReaderCSSContext,
                 baseFontSize: Double = 19) -> ReaderCSSStyle {
        // 先收集自定义属性（整体定义供各部分使用）。
        var variables: [String: String] = [:]
        var matched: [(specificity: Int, decl: Declaration)] = []
        for rule in rules {
            guard rule.conditions.allSatisfy({ Self.conditionHolds($0, context: context) })
            else { continue }
            var best: Int?
            for selector in rule.selectors {
                if let spec = Self.match(selector: selector, part: part, context: context) {
                    best = max(best ?? -1, spec)
                }
            }
            guard let specificity = best else { continue }
            for decl in rule.declarations {
                matched.append((specificity, decl))
            }
        }
        // 层叠：!important > 优先级 > 书写顺序，后写覆盖。
        matched.sort {
            if $0.decl.important != $1.decl.important { return !$0.decl.important }
            if $0.specificity != $1.specificity { return $0.specificity < $1.specificity }
            return $0.decl.order < $1.decl.order
        }
        var values: [String: String] = [:]
        for entry in matched where entry.decl.property.hasPrefix("--") {
            variables[entry.decl.property] = entry.decl.value
        }
        for entry in matched where !entry.decl.property.hasPrefix("--") {
            let expanded = Self.expandValue(entry.decl.value, variables: variables,
                                            context: context, baseFontSize: baseFontSize)
            // margin/padding/border 简写展开。
            for (prop, val) in Self.expandShorthand(entry.decl.property, expanded) {
                values[prop] = val
            }
        }
        return ReaderCSSStyle(values: values)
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
            if let urlRange = value.range(of: "url(") {
                let rest = String(value[urlRange.lowerBound...])
                if let close = rest.firstIndex(of: ")") {
                    result.append(("background-image",
                                   String(rest[...close])))
                }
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

    /// var()/calc()/env()/attr()/{{模板}} 展开。展开失败保留原文，
    /// 消费方解析不出就回退底座，不白屏。
    private static func expandValue(_ raw: String, variables: [String: String],
                                    context: ReaderCSSContext,
                                    baseFontSize: Double) -> String {
        var value = raw
        // var(--x, fallback) 迭代展开（防环上限 8 轮）。
        for _ in 0..<8 {
            guard let start = value.range(of: "var(") else { break }
            guard let close = matchingParen(value, from: start.lowerBound) else { break }
            let inner = String(value[value.index(start.lowerBound, offsetBy: 4)..<close])
            let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
            let name = args.first ?? ""
            let replacement = variables[name]
                ?? (args.count > 1 ? args.dropFirst().joined(separator: ",") : "")
            value.replaceSubrange(start.lowerBound...close, with: replacement)
        }
        // attr(name, default)
        while let start = value.range(of: "attr("),
              let close = matchingParen(value, from: start.lowerBound) {
            let inner = String(value[value.index(start.lowerBound, offsetBy: 5)..<close])
            let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
            let replacement = args.first.flatMap { context.value($0) }
                ?? (args.count > 1 ? args.dropFirst().joined(separator: ",") : "")
            value.replaceSubrange(start.lowerBound...close, with: replacement)
        }
        // env(safe-area-inset-*, default)：阅读区安全区由布局管，CSS 里按 0/默认。
        while let start = value.range(of: "env("),
              let close = matchingParen(value, from: start.lowerBound) {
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
                                  with: evaluateTemplate(expr, context: context))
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

    private static func matchingParen(_ s: String, from: String.Index) -> String.Index? {
        var depth = 0
        var i = from
        var inString: Character?
        while i < s.endIndex {
            let c = s[i]
            if let q = inString {
                if c == q { inString = nil }
            } else if c == "\"" || c == "'" {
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

    private static func conditionHolds(_ condition: String,
                                       context: ReaderCSSContext) -> Bool {
        if condition == "dark" { return context.dark }
        if condition == "light" { return !context.dark }
        if condition.hasPrefix("media:") {
            return mediaHolds(String(condition.dropFirst(6)), context: context)
        }
        if condition.hasPrefix("supports:") {
            let query = String(condition.dropFirst(9))
                .trimmingCharacters(in: CharacterSet(charactersIn: "() "))
            let prop = query.split(separator: ":").first
                .map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            return knownProperties.contains(prop)
        }
        if condition.hasPrefix("if:") {
            return ifHolds(String(condition.dropFirst(3)), context: context)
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

    private static func ifHolds(_ query: String,
                                context: ReaderCSSContext) -> Bool {
        let t = query.trimmingCharacters(in: .whitespaces)
        // or / and / not 组合（顶层切分，括号内不切）。
        for part in splitLogical(t, keyword: " or ") {
            if splitLogical(part, keyword: " and ").allSatisfy({
                ifAtomHolds($0, context: context)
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

    private static func ifAtomHolds(_ atom: String,
                                    context: ReaderCSSContext) -> Bool {
        var t = atom.trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasPrefix("not ") {
            return !ifAtomHolds(String(t.dropFirst(4)), context: context)
        }
        if t.hasPrefix("(") && t.hasSuffix(")") {
            t = String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        if t.lowercased().hasPrefix("regex(") && t.hasSuffix(")") {
            let inner = String(t.dropFirst(6).dropLast())
            let args = ReaderCSSValue.splitTopLevel(inner, separator: ",")
            guard args.count == 2, let text = context.value(args[0]) else { return false }
            return regexMatches(patternLiteral: args[1], text: text)
        }
        if t.lowercased().hasPrefix("js(") {
            return false // 五期 CSS-3，本期不成立（解析期已警告）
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
                return regexMatches(patternLiteral: pattern, text: text)
            }
            return text.split(separator: " ").map(String.init).contains(pattern)
        }
        return evaluateComparison(t, context: context)
    }

    static func regexMatches(patternLiteral: String, text: String) -> Bool {
        let t = patternLiteral.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("/") else { return false }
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
    ]

    /// 返回优先级（ID>类/条件/伪类>标签），不匹配返回 nil。
    private static func match(selector: String, part: String?,
                              context: ReaderCSSContext) -> Int? {
        // 后代/子代：祖先只能是主体（整体），末段匹配 part。
        let compounds = splitCompounds(selector)
        guard let last = compounds.last else { return nil }
        for ancestor in compounds.dropLast() {
            guard isOverallCompound(ancestor) else { return nil }
        }
        return matchCompound(last, part: part, context: context)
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

    private static func matchCompound(_ compound: String, part: String?,
                                      context: ReaderCSSContext) -> Int? {
        var rest = compound.trimmingCharacters(in: .whitespaces)
        var specificity = 0
        // ::before/::after/::match 伪元素：CSS-2，本期不匹配（不误伤）。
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
            if overallTags.contains(lower) {
                if part != nil && lower != "p" && lower != "h1" { return nil }
                // p/h1 在正文/标题即整体；对 part 规则 p .x 已在祖先处理，
                // 这里 p 单独出现只匹配整体。
                if part != nil { return nil }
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
                sawClass = true
                specificity += 10
                if name == "card" || name == "main" {
                    if part != nil { return nil }
                } else if part != name {
                    return nil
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
                guard attributeHolds(inner, context: context) else { return nil }
                rest = String(rest[rest.index(after: close)...])
            } else if rest.hasPrefix(":") {
                guard let consumed = matchPseudo(rest, part: part,
                                                 context: context,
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
    private static func matchPseudo(_ rest: String, part: String?,
                                    context: ReaderCSSContext,
                                    specificity: inout Int) -> Int? {
        let name = String(rest.dropFirst().prefix(while: {
            $0.isLetter || $0.isNumber || $0 == "-"
        })).lowercased()
        var consumed = 1 + name.count
        var argument: String?
        let afterName = rest.dropFirst(consumed)
        if afterName.hasPrefix("(") {
            let full = String(rest)
            guard let close = matchingParen(full, from: full.startIndex) else { return nil }
            // matchingParen 从首字符找，括号在 consumed 处。
            let openIdx = full.index(full.startIndex, offsetBy: consumed)
            guard let closeIdx = matchingParen(full, from: openIdx) else { return nil }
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
            return nthMatches(arg, position: position) ? consumed : nil
        case "not", "is", "where":
            guard let arg = argument else { return nil }
            let inners = ReaderCSSValue.splitTopLevel(arg, separator: ",")
            let specs = inners.compactMap {
                match(selector: $0, part: part, context: context)
            }
            if name == "not" {
                specificity += inners.compactMap {
                    match(selector: $0, part: part, context: context)
                }.max() ?? 10
                return specs.isEmpty ? consumed : nil
            }
            if name == "is" { specificity += specs.max() ?? 0 }
            return specs.isEmpty ? nil : consumed
        case "regex":
            specificity += 10
            guard let arg = argument else { return nil }
            let args = ReaderCSSValue.splitTopLevel(arg, separator: ",")
            guard args.count == 2, let text = context.value(args[0]) else { return nil }
            return regexMatches(patternLiteral: args[1], text: text) ? consumed : nil
        case "if":
            specificity += 10
            guard let arg = argument else { return nil }
            return evaluateComparison(arg, context: context) ? consumed : nil
        case "js":
            return nil // 五期 CSS-3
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
                        return !regexMatches(patternLiteral: expected, text: actual)
                    }
                    return a != e
                case "^=": return a.hasPrefix(e)
                case "$=": return a.hasSuffix(e)
                case "*=": return a.contains(e)
                case "~=":
                    if expected.hasPrefix("/") {
                        return regexMatches(patternLiteral: expected, text: actual)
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

/// 四区 CSS 一次求值的打包结果（阅读器一帧内共用，避免逐段重解析）。
struct ReaderCSSResolved: Equatable {
    var content: ReaderCSSSheet
    var title: ReaderCSSSheet
    var hot: ReaderCSSSheet
    var chapter: ReaderCSSSheet
    var geometryFingerprint: String
    var colorFingerprint: String
    var isEmpty: Bool {
        content.isEmpty && title.isEmpty && hot.isEmpty && chapter.isEmpty
    }
    static let empty = ReaderCSSResolved(
        content: ReaderCSSSheet(), title: ReaderCSSSheet(),
        hot: ReaderCSSSheet(), chapter: ReaderCSSSheet(),
        geometryFingerprint: "", colorFingerprint: "")
}
