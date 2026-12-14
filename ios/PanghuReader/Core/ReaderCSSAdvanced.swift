import Foundation
import SwiftUI
import UIKit

/// 五期 CSS-2/3 高级面：::match 片段高亮、::before/::after、
/// content 替换、:js/js()/@js、http()/httpJSON() 联网样式、
/// url(asset:) 素材、图片气泡（含 SVG 占位）、非阅读区域消费。
/// 解析/层叠本体在 ReaderCSS.swift，脚本引擎在 ScriptRuntime.swift；
/// 本文件只放远程缓存、图片加载、富文本应用与独立 SwiftUI 组件，
/// 全部独立 struct/enum，不进 ReaderView 的 body 类型链（防栈溢出）。
/// 硬口径：空 CSS 行为不变；解析/脚本/联网失败一律回退底座不白屏。

extension Notification.Name {
    /// http()/httpJSON() 或 https 图片到数：ReaderThemeOverlayStore
    /// 监听后 bump 已发布状态，阅读器重算 cssResolved——几何/颜色
    /// 双指纹都含远程版本号（见 ReaderCSSSheet.fingerprint），
    /// 因此到数走重排（纯色也重排一次，换取口径简单不串页）。
    static let readerCSSRemoteDidUpdate =
        Notification.Name("panghu.readerCSSRemoteDidUpdate")
}

// MARK: - http()/httpJSON() 远程样式缓存

/// 联网样式缓存：首次返回 nil（调用方回退底座）并后台请求；
/// ttl 默认 300 秒；过期先给旧值再后台刷新；失败 30 秒内不重试；
/// 仅 http/https、响应 ≤1MB。到数发通知触发重绘/重排。
final class ReaderCSSRemoteCache: @unchecked Sendable {
    static let shared = ReaderCSSRemoteCache()

    private struct Entry {
        var value: String?
        var fetchedAt: Date?
        var ttl: TimeInterval
        var lastFailure: Date?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var inFlight: Set<String> = []
    private var _version = 0

    /// 远程数据版本号：进 CSS 双指纹，到数即失效旧排版/旧颜色。
    var version: Int {
        lock.lock(); defer { lock.unlock() }
        return _version
    }

    /// 同步取缓存值（不阻塞网络）：无值/失败冷却中返回 nil。
    func value(urlString: String, ttl: TimeInterval = 300) -> String? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        let effectiveTTL = ttl > 0 ? ttl : 300
        lock.lock()
        var entry = entries[urlString] ?? Entry(ttl: effectiveTTL)
        entry.ttl = effectiveTTL
        entries[urlString] = entry
        let now = Date()
        let fresh = entry.fetchedAt.map { now.timeIntervalSince($0) < effectiveTTL } ?? false
        let coolingDown = entry.lastFailure.map { now.timeIntervalSince($0) < 30 } ?? false
        let shouldFetch = !fresh && !coolingDown && !inFlight.contains(urlString)
        if shouldFetch { inFlight.insert(urlString) }
        let cached = entry.value
        lock.unlock()
        if shouldFetch { fetch(url: url, key: urlString) }
        return cached
    }

    private func fetch(url: URL, key: String) {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = (error == nil && (200..<300).contains(status)
                        && (data?.count ?? Int.max) <= 1024 * 1024)
                ? data.flatMap { String(data: $0, encoding: .utf8) } : nil
            self.lock.lock()
            self.inFlight.remove(key)
            var entry = self.entries[key] ?? Entry(ttl: 300)
            if let text {
                let changed = entry.value != text
                entry.value = text
                entry.fetchedAt = Date()
                entry.lastFailure = nil
                self.entries[key] = entry
                if changed { self._version += 1 }
                self.lock.unlock()
                if changed {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(
                            name: .readerCSSRemoteDidUpdate, object: nil)
                    }
                }
            } else {
                entry.lastFailure = Date()
                self.entries[key] = entry
                self.lock.unlock()
            }
        }.resume()
    }
}

// MARK: - 脚本求值缓存（:js/js()/@js 共用）

/// 逐段求值会反复跑同一脚本：按「脚本 + ctx 签名」缓存成功与失败，
/// 失败也缓存，避免死循环脚本每段都等满超时。含 cay.store /
/// Date / Math.random 的脚本不缓存（结果依赖外部状态）。
final class ReaderCSSScriptCache: @unchecked Sendable {
    static let shared = ReaderCSSScriptCache()

    private let lock = NSLock()
    private var cache: [String: Result<Any?, Error>] = [:]

    func evaluate(script: String, context: ReaderCSSContext,
                  extraEnv: [String: Any] = [:]) -> Result<Any?, Error> {
        let cacheable = !script.contains("cay.store")
            && !script.contains("Date") && !script.contains("Math.random")
        let key = CurlLayoutDiskCache.stableHash(
            script + "\u{1}" + context.signature
            + "\u{1}" + extraEnv.keys.sorted()
                .map { "\($0)=\(String(describing: extraEnv[$0]!))" }
                .joined(separator: ","))
        if cacheable {
            lock.lock()
            let hit = cache[key]
            lock.unlock()
            if let hit { return hit }
        }
        var ctx = context.jsDictionary
        for (name, value) in extraEnv { ctx[name] = value }
        // CSS 求值在排版/绘制路径上：超时压到 1 秒，失败回退底座；
        // 联网走 http() 异步缓存，脚本内不开放 cay.http 同步阻塞排版。
        let result = Result {
            try ScriptRuntime.evaluate(script: script, ctx: ctx,
                                       timeout: 1, allowHTTP: false)
        }
        if cacheable {
            lock.lock()
            if cache.count > 512 { cache.removeAll() }
            cache[key] = result
            lock.unlock()
        }
        return result
    }
}

extension ReaderCSSContext {
    /// 喂给脚本的 ctx 数据面：与 CSS 条件同名，extra 里能转数字的转数字。
    var jsDictionary: [String: Any] {
        var dict: [String: Any] = [
            "text": text, "count": count, "index": index, "total": total,
            "dark": dark, "width": width, "height": height,
            "pageMode": pageMode, "length": text.count,
        ]
        for (key, value) in extra {
            dict[key] = Double(value) ?? value
        }
        // region/part 以字段为准（求值入口已补齐），extra 里
        // 同名键不覆盖；part 整体求值时为 ""，与 [part=..]
        // 条件口径一致，ctx.part 在脚本里恒存在。
        if !region.isEmpty { dict["region"] = region }
        dict["part"] = part
        return dict
    }

    /// 脚本缓存签名：ctx 全部字段。
    var signature: String {
        let extraPart = extra.keys.sorted()
            .map { "\($0)=\(extra[$0] ?? "")" }.joined(separator: "&")
        return "\(text)\u{1}\(count)\u{1}\(index)\u{1}\(total)\u{1}\(dark)"
            + "\u{1}\(Int(width))x\(Int(height))\u{1}\(pageMode)"
            + "\u{1}\(region)\u{1}\(part)\u{1}\(extraPart)"
    }
}

// MARK: - content / url() 解析

/// content 值的一段：文字或图片（url 原始串）。
enum ReaderCSSContentPart: Equatable {
    case text(String)
    case image(String)
}

enum ReaderCSSContent {
    /// 解析 content 值：引号文字、url(...)、裸词依次成段；
    /// none/normal 返回空。attr()/js()/http() 已在求值期展开。
    static func parts(_ raw: String?) -> [ReaderCSSContentPart] {
        guard let raw else { return [] }
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.isEmpty || value == "none" || value == "normal" { return [] }
        var result: [ReaderCSSContentPart] = []
        var i = value.startIndex
        while i < value.endIndex {
            let c = value[i]
            if c.isWhitespace { i = value.index(after: i); continue }
            if c == "\"" || c == "'" {
                var j = value.index(after: i)
                var text = ""
                while j < value.endIndex && value[j] != c {
                    if value[j] == "\\" {
                        let next = value.index(after: j)
                        if next < value.endIndex {
                            text.append(value[next])
                            j = value.index(after: next)
                            continue
                        }
                    }
                    text.append(value[j])
                    j = value.index(after: j)
                }
                if !text.isEmpty { result.append(.text(text)) }
                i = j < value.endIndex ? value.index(after: j) : j
                continue
            }
            if value[i...].lowercased().hasPrefix("url(") {
                var depth = 0
                var j = i
                var inString: Character?
                while j < value.endIndex {
                    let ch = value[j]
                    if let quote = inString {
                        if ch == quote { inString = nil }
                    } else if ch == "\"" || ch == "'" {
                        inString = ch
                    } else if ch == "(" {
                        depth += 1
                    } else if ch == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    j = value.index(after: j)
                }
                let token = String(value[i...min(j, value.index(before: value.endIndex))])
                if let inner = urlInner(token) {
                    result.append(.image(inner))
                }
                i = j < value.endIndex ? value.index(after: j) : j
                continue
            }
            // 裸词按文字处理（宽容）。
            var j = i
            while j < value.endIndex && !value[j].isWhitespace {
                j = value.index(after: j)
            }
            let word = String(value[i..<j])
            if !word.isEmpty { result.append(.text(word)) }
            i = j
        }
        return result
    }

    /// 从任意值里抽第一个 url(...) 的内层串（去引号）。
    static func urlInner(_ raw: String?) -> String? {
        guard let raw, let start = raw.range(of: "url(") else { return nil }
        var depth = 0
        var i = start.lowerBound
        var inString: Character?
        while i < raw.endIndex {
            let c = raw[i]
            if let quote = inString {
                if c == quote { inString = nil }
            } else if c == "\"" || c == "'" {
                inString = c
            } else if c == "(" {
                depth += 1
            } else if c == ")" {
                depth -= 1
                if depth == 0 {
                    var inner = String(raw[raw.index(start.lowerBound, offsetBy: 4)..<i])
                        .trimmingCharacters(in: .whitespaces)
                    if (inner.hasPrefix("\"") && inner.hasSuffix("\""))
                        || (inner.hasPrefix("'") && inner.hasSuffix("'")),
                       inner.count >= 2 {
                        inner = String(inner.dropFirst().dropLast())
                    }
                    return inner.isEmpty ? nil : inner
                }
            }
            i = raw.index(after: i)
        }
        return nil
    }
}

extension ReaderCSSStyle {
    /// content 的文字部分（图片段忽略）；纯图片 content 返回 nil，
    /// 标签类消费方据此回退原文字，不把 url(...) 显示出来。
    var contentPlainText: String? {
        let texts = ReaderCSSContent.parts(values["content"]).compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }
        return texts.isEmpty ? nil : texts.joined()
    }

    var contentParts: [ReaderCSSContentPart] {
        ReaderCSSContent.parts(values["content"])
    }

    /// background-image / background 的 url 内层串。
    var backgroundImageURL: String? {
        ReaderCSSContent.urlInner(values["background-image"])
            ?? ReaderCSSContent.urlInner(values["background"])
    }
}

// MARK: - ::match / ::before / ::after 载荷
//
// resolve() 把伪元素与片段高亮结果以 JSON 载荷挂在样式 values 的
// 保留键上，这样只拿到 ReaderCSSStyle 的消费方（滚动正文、标签类）
// 不用改调用签名也能消费；卷页/标题/编辑器有 sheet 时走直查 API。

struct ReaderCSSMatchRule: Equatable {
    var pattern: String
    var flags: String
    var specificity: Int
    var order: Int
    var style: ReaderCSSStyle
}

enum ReaderCSSPayload {
    static let matchKey = "-panghu-match"
    static let beforeKey = "-panghu-before"
    static let afterKey = "-panghu-after"

    static func encodeMatch(_ rules: [ReaderCSSMatchRule]) -> String? {
        guard !rules.isEmpty else { return nil }
        let array: [[String: Any]] = rules.map {
            ["pattern": $0.pattern, "flags": $0.flags,
             "specificity": $0.specificity, "order": $0.order,
             "values": $0.style.values]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: array)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func encodeStyle(_ style: ReaderCSSStyle) -> String? {
        guard !style.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: style.values)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension ReaderCSSStyle {
    var matchRules: [ReaderCSSMatchRule] {
        guard let raw = values[ReaderCSSPayload.matchKey],
              let data = raw.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return array.compactMap { item in
            guard let pattern = item["pattern"] as? String else { return nil }
            return ReaderCSSMatchRule(
                pattern: pattern,
                flags: item["flags"] as? String ?? "",
                specificity: (item["specificity"] as? NSNumber)?.intValue ?? 0,
                order: (item["order"] as? NSNumber)?.intValue ?? 0,
                style: ReaderCSSStyle(
                    values: item["values"] as? [String: String] ?? [:]))
        }
    }

    var beforeStyle: ReaderCSSStyle {
        decodeStyle(values[ReaderCSSPayload.beforeKey])
    }

    var afterStyle: ReaderCSSStyle {
        decodeStyle(values[ReaderCSSPayload.afterKey])
    }

    private func decodeStyle(_ raw: String?) -> ReaderCSSStyle {
        guard let raw, let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return ReaderCSSStyle() }
        return ReaderCSSStyle(values: dict)
    }
}

// MARK: - 图片加载（asset:/data:/https:，含 SVG 占位替换）

/// url() 图片统一入口：asset: 走 MCPAssetStore.fileURL（素材全区域
/// 通用），data: 解码，http/https 异步下载（≤5MB）先占位后通知。
/// SVG 先替换 {{count}}/{{color}} 再用内置极简渲染器栅格化
/// （rect/circle/ellipse/line/path 基础命令，够气泡/装饰图用；
/// 复杂 SVG 渲染不全时回退占位，不白屏）。
final class ReaderCSSImageLoader: @unchecked Sendable {
    static let shared = ReaderCSSImageLoader()

    private let cache = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var inFlight: Set<String> = []
    private var failedAt: [String: Date] = [:]

    /// 同步取图：本地/缓存直接给；远程未到给占位图并后台拉取，
    /// 到数发 readerCSSRemoteDidUpdate 通知重绘/重排。
    /// count/colorHex 只用于 SVG {{count}}/{{color}} 占位。
    func image(for urlString: String, count: Int = 0,
               colorHex: String = "#000000") -> UIImage {
        let key = urlString + "\u{1}\(count)\u{1}\(colorHex)"
        if let cached = cache.object(forKey: key as NSString) { return cached }
        if let data = localData(for: urlString),
           let image = decode(data: data, urlString: urlString,
                              count: count, colorHex: colorHex) {
            cache.setObject(image, forKey: key as NSString)
            return image
        }
        if urlString.hasPrefix("http://") || urlString.hasPrefix("https://") {
            fetchRemote(urlString: urlString, key: key,
                        count: count, colorHex: colorHex)
        }
        return Self.placeholder
    }

    private func localData(for urlString: String) -> Data? {
        if urlString.hasPrefix("asset:") {
            let name = String(urlString.dropFirst("asset:".count))
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains("..") else { return nil }
            return try? Data(contentsOf: MCPAssetStore.fileURL(for: name))
        }
        if urlString.hasPrefix("data:") {
            // data:image/png;base64,.... / data:image/svg+xml;utf8,...
            guard let comma = urlString.firstIndex(of: ",") else { return nil }
            let meta = urlString[..<comma].lowercased()
            let payload = String(urlString[urlString.index(after: comma)...])
            if meta.contains(";base64") {
                return Data(base64Encoded: payload)
            }
            return payload.removingPercentEncoding
                .map { Data($0.utf8) } ?? Data(payload.utf8)
        }
        return nil
    }

    private func decode(data: Data, urlString: String,
                        count: Int, colorHex: String) -> UIImage? {
        // SVG 先于系统解码：{{count}}/{{color}} 占位必须先替换，
        // 系统即使能解 SVG 也不会做占位替换。
        if let text = String(data: data, encoding: .utf8),
           text.contains("<svg") {
            let replaced = text
                .replacingOccurrences(of: "{{count}}", with: String(count))
                .replacingOccurrences(of: "{{color}}", with: colorHex)
            return ReaderCSSSVGRenderer.render(svg: replaced)
        }
        return UIImage(data: data)
    }

    private func fetchRemote(urlString: String, key: String,
                             count: Int, colorHex: String) {
        lock.lock()
        let coolingDown = failedAt[urlString]
            .map { Date().timeIntervalSince($0) < 30 } ?? false
        let shouldFetch = !inFlight.contains(urlString) && !coolingDown
        if shouldFetch { inFlight.insert(urlString) }
        lock.unlock()
        guard shouldFetch, let url = URL(string: urlString) else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var image: UIImage?
            if error == nil, (200..<300).contains(status),
               let data, data.count <= 5 * 1024 * 1024 {
                image = self.decode(data: data, urlString: urlString,
                                    count: count, colorHex: colorHex)
            }
            self.lock.lock()
            self.inFlight.remove(urlString)
            if image == nil { self.failedAt[urlString] = Date() }
            self.lock.unlock()
            if let image {
                self.cache.setObject(image, forKey: key as NSString)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .readerCSSRemoteDidUpdate, object: nil)
                }
            }
        }.resume()
    }

    /// 失败/未到占位：固定尺寸灰块，参与排版高度但不改页码口径
    /// （调用方按样式 height 定高，占位与真图同高）。
    static let placeholder: UIImage = {
        let size = CGSize(width: 72, height: 36)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemGray4.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size),
                         cornerRadius: 8).fill()
            let text = "图" as NSString
            let font = UIFont.systemFont(ofSize: 14)
            let textSize = text.size(withAttributes: [.font: font])
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2,
                                  y: (size.height - textSize.height) / 2),
                      withAttributes: [.font: font,
                                       .foregroundColor: UIColor.systemGray])
            _ = context
        }
    }()
}

extension UIColor {
    /// #RRGGBB（SVG {{color}} 占位用）。
    var cssHexString: String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(format: "#%02X%02X%02X",
                      Int((red * 255).rounded()),
                      Int((green * 255).rounded()),
                      Int((blue * 255).rounded()))
    }
}

// MARK: - 极简 SVG 渲染（气泡/装饰图子集）

enum ReaderCSSSVGRenderer {
    static func render(svg: String) -> UIImage? {
        // 画布尺寸：viewBox 优先，其次 width/height，缺省 72×36。
        var canvas = CGSize(width: 72, height: 36)
        var viewBox: CGRect?
        if let box = attribute("viewBox", in: svg) {
            let nums = box.split(whereSeparator: { $0 == " " || $0 == "," })
                .compactMap { Double($0) }
            if nums.count == 4, nums[2] > 0, nums[3] > 0 {
                viewBox = CGRect(x: nums[0], y: nums[1],
                                 width: nums[2], height: nums[3])
                canvas = CGSize(width: nums[2], height: nums[3])
            }
        } else if let width = attribute("width", in: svg)
                    .flatMap({ Double($0.replacingOccurrences(of: "px", with: "")) }),
                  let height = attribute("height", in: svg)
                    .flatMap({ Double($0.replacingOccurrences(of: "px", with: "")) }),
                  width > 0, height > 0 {
            canvas = CGSize(width: width, height: height)
        }
        // 栅格化上限，避免超大 viewBox 吃内存；保持宽高比。
        let maxSide: CGFloat = 512
        let scale = min(1, maxSide / max(canvas.width, canvas.height))
        let pixelSize = CGSize(width: max(1, canvas.width * scale),
                               height: max(1, canvas.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            let ctx = UIGraphicsGetCurrentContext()
            ctx?.scaleBy(x: scale, y: scale)
            if let viewBox {
                ctx?.translateBy(x: -viewBox.minX, y: -viewBox.minY)
            }
            for element in elements(in: svg) {
                draw(element)
            }
        }
    }

    private struct Element {
        var name: String
        var attributes: [String: String]
    }

    private static func elements(in svg: String) -> [Element] {
        var result: [Element] = []
        let names = ["rect", "circle", "ellipse", "line", "polyline",
                     "polygon", "path"]
        var search = svg.startIndex
        while search < svg.endIndex {
            var found: (name: String, range: Range<String.Index>)?
            for name in names {
                if let range = svg.range(of: "<" + name, range: search..<svg.endIndex),
                   found == nil || range.lowerBound < found!.range.lowerBound {
                    found = (name, range)
                }
            }
            guard let hit = found,
                  let close = svg.range(of: ">", range: hit.range.lowerBound..<svg.endIndex)
            else { break }
            let tag = String(svg[hit.range.lowerBound..<close.lowerBound])
            result.append(Element(name: hit.name, attributes: parseAttributes(tag)))
            search = close.upperBound
        }
        return result
    }

    private static func parseAttributes(_ tag: String) -> [String: String] {
        var result: [String: String] = [:]
        let pattern = "([A-Za-z-]+)\\s*=\\s*\"([^\"]*)\"|([A-Za-z-]+)\\s*=\\s*'([^']*)'"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        let nsTag = tag as NSString
        for match in regex.matches(in: tag, range: NSRange(location: 0, length: nsTag.length)) {
            if match.range(at: 1).location != NSNotFound {
                result[nsTag.substring(with: match.range(at: 1))] =
                    nsTag.substring(with: match.range(at: 2))
            } else if match.range(at: 3).location != NSNotFound {
                result[nsTag.substring(with: match.range(at: 3))] =
                    nsTag.substring(with: match.range(at: 4))
            }
        }
        return result
    }

    private static func attribute(_ name: String, in svg: String) -> String? {
        // 只看 <svg ...> 开标签。
        guard let start = svg.range(of: "<svg"),
              let close = svg.range(of: ">", range: start.lowerBound..<svg.endIndex)
        else { return nil }
        return parseAttributes(String(svg[start.lowerBound..<close.lowerBound]))[name]
    }

    private static func draw(_ element: Element) {
        let attrs = element.attributes
        func num(_ name: String, _ fallback: CGFloat = 0) -> CGFloat {
            attrs[name]
                .flatMap { Double($0.replacingOccurrences(of: "px", with: "")) }
                .map { CGFloat($0) } ?? fallback
        }
        let path = UIBezierPath()
        switch element.name {
        case "rect":
            let rect = CGRect(x: num("x"), y: num("y"),
                              width: num("width"), height: num("height"))
            let radius = num("rx", num("ry"))
            path.append(UIBezierPath(roundedRect: rect, cornerRadius: radius))
        case "circle":
            let radius = num("r")
            path.append(UIBezierPath(
                ovalIn: CGRect(x: num("cx") - radius, y: num("cy") - radius,
                               width: radius * 2, height: radius * 2)))
        case "ellipse":
            path.append(UIBezierPath(
                ovalIn: CGRect(x: num("cx") - num("rx"), y: num("cy") - num("ry"),
                               width: num("rx") * 2, height: num("ry") * 2)))
        case "line":
            path.move(to: CGPoint(x: num("x1"), y: num("y1")))
            path.addLine(to: CGPoint(x: num("x2"), y: num("y2")))
        case "polyline", "polygon":
            let points = (attrs["points"] ?? "")
                .split(whereSeparator: { $0 == " " || $0 == "," })
                .compactMap { Double($0) }
            var index = 0
            while index + 1 < points.count {
                let point = CGPoint(x: points[index], y: points[index + 1])
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                index += 2
            }
            if element.name == "polygon" { path.close() }
        case "path":
            appendPathData(attrs["d"] ?? "", to: path)
        default:
            return
        }
        if let fill = attrs["fill"], fill.lowercased() != "none",
           let color = ReaderCSSValue.color(fill) {
            color.withAlphaComponent(CGFloat(Double(attrs["fill-opacity"] ?? "1") ?? 1))
                .setFill()
            path.fill()
        } else if attrs["fill"] == nil && element.name != "line"
                    && element.name != "polyline" {
            UIColor.black.setFill()
            path.fill()
        }
        if let stroke = attrs["stroke"], stroke.lowercased() != "none",
           let color = ReaderCSSValue.color(stroke) {
            color.setStroke()
            path.lineWidth = num("stroke-width", 1)
            path.stroke()
        }
    }

    /// path d 子集：M/L/H/V/C/Q/Z（大小写相对/绝对）。
    private static func appendPathData(_ data: String, to path: UIBezierPath) {
        let tokens = data.replacingOccurrences(
            of: "([MLHVCQZmlhvcqz])", with: " $1 ",
            options: .regularExpression)
            .split(whereSeparator: { $0 == " " || $0 == "," })
            .map(String.init)
        var index = 0
        var current = CGPoint.zero
        var start = CGPoint.zero
        var command: Character = "M"
        func nextNumber() -> CGFloat? {
            guard index < tokens.count, let value = Double(tokens[index])
            else { return nil }
            index += 1
            return CGFloat(value)
        }
        while index < tokens.count {
            let token = tokens[index]
            if token.count == 1, let letter = token.first,
               "MLHVCQZmlhvcqz".contains(letter) {
                command = letter
                index += 1
                if letter == "Z" || letter == "z" {
                    path.close()
                    current = start
                    continue
                }
            }
            let relative = command.isLowercase
            func point() -> CGPoint? {
                guard let x = nextNumber(), let y = nextNumber() else { return nil }
                return relative
                    ? CGPoint(x: current.x + x, y: current.y + y)
                    : CGPoint(x: x, y: y)
            }
            switch command.uppercased() {
            case "M":
                guard let target = point() else { return }
                path.move(to: target)
                current = target
                start = target
                command = relative ? "l" : "L"
            case "L":
                guard let target = point() else { return }
                path.addLine(to: target)
                current = target
            case "H":
                guard let x = nextNumber() else { return }
                current.x = relative ? current.x + x : x
                path.addLine(to: current)
            case "V":
                guard let y = nextNumber() else { return }
                current.y = relative ? current.y + y : y
                path.addLine(to: current)
            case "C":
                guard let c1 = point(), let c2 = point(), let target = point()
                else { return }
                path.addCurve(to: target, controlPoint1: c1, controlPoint2: c2)
                current = target
            case "Q":
                guard let control = point(), let target = point() else { return }
                path.addQuadCurve(to: target, controlPoint: control)
                current = target
            default:
                return
            }
        }
    }
}

// MARK: - 富文本应用（::match 高亮 / 字体变体 / content 与伪元素拼接）

enum ReaderCSSAttributed {
    /// 按样式在同字号下换字体变体（::match 字号恒跟正文，
    /// font-size 声明在片段高亮里忽略，见 applyMatch）。
    static func font(base: UIFont, style: ReaderCSSStyle,
                     size: CGFloat) -> UIFont {
        var font = base
        if let family = style["font-family"] {
            for candidate in family.split(separator: ",") {
                let name = candidate.trimmingCharacters(
                    in: CharacterSet(charactersIn: " \"'"))
                let mapped: String?
                switch name.lowercased() {
                case "serif": mapped = "Songti SC"
                case "monospace": mapped = "Menlo"
                case "system-ui", "-apple-system", "sans-serif", "rounded":
                    mapped = nil
                default: mapped = name
                }
                if let mapped, let custom = UIFont(name: mapped, size: size) {
                    font = custom
                    break
                }
                if mapped == nil {
                    font = UIFont.systemFont(ofSize: size)
                    break
                }
            }
        } else if abs(font.pointSize - size) > 0.01 {
            font = font.withSize(size)
        }
        if let weight = style["font-weight"]?.lowercased(),
           ["bold", "700", "semibold", "600", "heavy", "800", "900"]
            .contains(weight),
           let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        if let styleName = style["font-style"]?.lowercased(),
           styleName == "italic" || styleName == "oblique",
           let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        return font
    }

    /// ::match 片段高亮：color/text-background/font-weight/
    /// font-style/font-family 生效，字号恒跟正文（不读 font-size）。
    /// 重叠时按（优先级，书写顺序）升序逐条覆盖，后者赢。
    static func applyMatch(_ rules: [ReaderCSSMatchRule],
                           to attributed: NSMutableAttributedString,
                           range: NSRange, baseFont: UIFont) {
        guard !rules.isEmpty, range.length > 0,
              NSMaxRange(range) <= attributed.length else { return }
        let text = (attributed.string as NSString).substring(with: range)
        let sorted = rules.sorted {
            if $0.specificity != $1.specificity {
                return $0.specificity < $1.specificity
            }
            return $0.order < $1.order
        }
        for rule in sorted {
            var options: NSRegularExpression.Options = []
            if rule.flags.contains("i") { options.insert(.caseInsensitive) }
            if rule.flags.contains("m") { options.insert(.anchorsMatchLines) }
            if rule.flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
            if rule.flags.contains("x") { options.insert(.allowCommentsAndWhitespace) }
            guard let regex = try? NSRegularExpression(
                pattern: rule.pattern, options: options) else { continue }
            let nsText = text as NSString
            for match in regex.matches(
                in: text, range: NSRange(location: 0, length: nsText.length))
            where match.range.length > 0 {
                let target = NSRange(location: range.location + match.range.location,
                                     length: match.range.length)
                if let color = rule.style.color("color") {
                    attributed.addAttribute(.foregroundColor, value: color,
                                            range: target)
                }
                if let background = rule.style.color("text-background")
                    ?? rule.style.color("-cay-text-background")
                    ?? rule.style.color("mark")
                    ?? rule.style.color("background-color")
                    ?? rule.style.color("background") {
                    attributed.addAttribute(.backgroundColor, value: background,
                                            range: target)
                }
                if rule.style["font-weight"] != nil
                    || rule.style["font-style"] != nil
                    || rule.style["font-family"] != nil {
                    let variant = font(base: baseFont, style: rule.style,
                                       size: baseFont.pointSize)
                    attributed.addAttribute(.font, value: variant, range: target)
                }
                if let decoration = rule.style["text-decoration"]?.lowercased()
                    ?? rule.style["text-decoration-line"]?.lowercased() {
                    if decoration.contains("underline") {
                        attributed.addAttribute(
                            .underlineStyle,
                            value: NSUnderlineStyle.single.rawValue, range: target)
                    }
                    if decoration.contains("line-through") {
                        attributed.addAttribute(
                            .strikethroughStyle,
                            value: NSUnderlineStyle.single.rawValue, range: target)
                    }
                }
            }
        }
    }

    /// content/::before/::after 拼成富文本段：文字用给定属性
    /// （伪元素样式可覆盖 color/font-*，字号跟随正文除非样式明示），
    /// 图片段做行内附件，高度按样式 height 或正文字号封顶，
    /// 失败占位同高，进排版不改页码口径。
    static func attributedContent(
        parts: [ReaderCSSContentPart], style: ReaderCSSStyle,
        baseAttributes: [NSAttributedString.Key: Any],
        baseFont: UIFont, count: Int = 0
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        var attrs = baseAttributes
        if let color = style.color("color") {
            attrs[.foregroundColor] = color
        }
        if style["font-weight"] != nil || style["font-style"] != nil
            || style["font-family"] != nil {
            attrs[.font] = font(base: baseFont, style: style,
                                size: baseFont.pointSize)
        }
        if let background = style.color("text-background")
            ?? style.color("-cay-text-background") {
            attrs[.backgroundColor] = background
        }
        let viewport = UIScreen.main.bounds.size
        for part in parts {
            switch part {
            case .text(let text):
                output.append(NSAttributedString(string: text, attributes: attrs))
            case .image(let urlString):
                let colorHex = (attrs[.foregroundColor] as? UIColor)?
                    .cssHexString ?? "#000000"
                let image = ReaderCSSImageLoader.shared.image(
                    for: urlString, count: count, colorHex: colorHex)
                let styleHeight = style.length(
                    "height", baseFontSize: Double(baseFont.pointSize),
                    viewport: viewport)
                let styleWidth = style.length(
                    "width", baseFontSize: Double(baseFont.pointSize),
                    viewport: viewport)
                var height = styleHeight.map { CGFloat($0) }
                    ?? min(image.size.height, baseFont.pointSize * 1.6)
                height = min(240, max(8, height))
                var width = styleWidth.map { CGFloat($0) }
                    ?? (image.size.height > 0
                        ? height * image.size.width / image.size.height
                        : height)
                width = min(360, max(8, width))
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = CGRect(
                    x: 0, y: (baseFont.lineHeight - height) / 2,
                    width: width, height: height)
                let piece = NSMutableAttributedString(attachment: attachment)
                piece.addAttributes(attrs,
                                    range: NSRange(location: 0, length: piece.length))
                output.append(piece)
            }
        }
        return output
    }
}

// MARK: - 非阅读区域消费（书架/详情基础颜色与背景）

/// 非阅读区域样式解析入口：按当前阅读主题的叠加层取区域 sheet。
/// 书架/详情各算一次 sheet、逐卡 resolve（脚本/远程结果有缓存）。
enum ReaderCSSRegionResolver {
    private static let lock = NSLock()
    private static var cache: [String: ReaderCSSSheet] = [:]

    /// 六期 CSS-4：阅读区读 reader.theme、应用区读 app.theme；
    /// 指定主题该区域 CSS 为空时回退另一边（两边都有时指定边优先，
    /// 不合并）。旧签名保留，书架/详情等既有调用自动获得回退。
    @MainActor
    static func sheet(region: ReaderCSSRegion, dark: Bool) -> ReaderCSSSheet {
        let readerRaw = UserDefaults.standard.string(forKey: "reader.theme")
            ?? ReaderTheme.lilac.rawValue
        let appRaw = UserDefaults.standard.string(forKey: "app.theme")
            ?? readerRaw
        let primary = region.isReadingRegion ? readerRaw : appRaw
        let fallback = region.isReadingRegion ? appRaw : readerRaw
        let primaryCSS = ReaderThemeOverlayStore.shared
            .overlay(for: primary).css(region: region, dark: dark)
        if primaryCSS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           fallback != primary {
            return sheet(region: region, dark: dark, themeRaw: fallback)
        }
        return sheet(region: region, dark: dark, themeRaw: primary)
    }

    /// 指定主题取区域 sheet（不做另一边回退）：theme_test_css /
    /// 编辑器预览 / 绑定核对用。只解析目标区域一份（书架逐卡调用，
    /// 靠 CSS 文本哈希缓存，不重复解析全部 15 区）。
    @MainActor
    static func sheet(region: ReaderCSSRegion, dark: Bool,
                      themeRaw: String) -> ReaderCSSSheet {
        let css = ReaderThemeOverlayStore.shared
            .overlay(for: themeRaw).css(region: region, dark: dark)
        let key = region.rawValue + "\u{1}"
            + CurlLayoutDiskCache.stableHash(css)
        lock.lock()
        let hit = cache[key]
        lock.unlock()
        if let hit { return hit }
        let parsed = ReaderCSSSheet.parse(css, region: region)
        lock.lock()
        if cache.count > 64 { cache.removeAll() }
        cache[key] = parsed
        lock.unlock()
        return parsed
    }
}

/// 区域样式的 SwiftUI 表面：背景色/背景图（asset:/data:/https:）、
/// 前景色、圆角。空样式 = 原样透传，空 CSS 行为不变。
struct ReaderCSSSurfaceModifier: ViewModifier {
    let style: ReaderCSSStyle
    @State private var revision = 0

    func body(content: Content) -> some View {
        content
            .foregroundStyle(style.swiftUIColor("color") ?? .primary)
            .background(background)
            .clipShape(RoundedRectangle(
                cornerRadius: style.length(
                    "border-radius", baseFontSize: 16,
                    viewport: UIScreen.main.bounds.size).map { CGFloat($0) } ?? 0,
                style: .continuous))
            .onReceive(NotificationCenter.default.publisher(
                for: .readerCSSRemoteDidUpdate)) { _ in
                revision += 1
            }
            .id(revision)
    }

    @ViewBuilder
    private var background: some View {
        if let urlString = style.backgroundImageURL {
            Image(uiImage: ReaderCSSImageLoader.shared.image(for: urlString))
                .resizable()
                .scaledToFill()
        } else if let color = style.swiftUIColor("background-color")
                    ?? style.swiftUIColor("background") {
            color
        } else {
            Color.clear
        }
    }
}

extension View {
    /// 套区域 CSS 表面（背景/前景/圆角）；样式为空时视觉不变
    /// （前景回落 .primary 与各页原有口径一致时才用）。
    func readerCSSSurface(_ style: ReaderCSSStyle) -> some View {
        modifier(ReaderCSSSurfaceModifier(style: style))
    }
}

/// 标题伪元素图片独占行 + ::match 高亮标题（独立 struct，
/// ReaderView 只挂一层 overlay，不进其 body 类型链）。
/// 图片行高由调用方预留（bigTitleReserve 含此高），加载失败
/// 占位同高，不改页码。
struct ReaderCSSTitleAdvancedView: View {
    let titleText: String
    let sheet: ReaderCSSSheet
    let context: ReaderCSSContext
    let fontSize: CGFloat
    let baseColor: UIColor
    let imageHeight: CGFloat
    /// 有 ::match 时由本视图绘制高亮标题（原标题行文字已置空）。
    var showTitle: Bool = false
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showTitle {
                Text(attributedTitle)
                    .lineLimit(1)
            }
            if let imageURL = pseudoImageURL {
                // 伪元素图片独占一行（标题下方），高度由调用方预留，
                // 加载失败占位同高，不改页码。
                Image(uiImage: ReaderCSSImageLoader.shared.image(
                    for: imageURL, count: context.count,
                    colorHex: baseColor.cssHexString))
                    .resizable()
                    .scaledToFit()
                    .frame(height: imageHeight, alignment: .leading)
                    .frame(maxWidth: 280, alignment: .leading)
            }
        }
        .allowsHitTesting(false)
        .onReceive(NotificationCenter.default.publisher(
            for: .readerCSSRemoteDidUpdate)) { _ in
            revision += 1
        }
        .id(revision)
    }

    private var beforeStyle: ReaderCSSStyle {
        sheet.resolvePseudo(basePart: nil, pseudo: "before",
                            context: context, baseFontSize: Double(fontSize))
    }

    private var afterStyle: ReaderCSSStyle {
        sheet.resolvePseudo(basePart: nil, pseudo: "after",
                            context: context, baseFontSize: Double(fontSize))
    }

    private var pseudoImageURL: String? {
        for style in [beforeStyle, afterStyle] {
            for part in style.contentParts {
                if case .image(let urlString) = part { return urlString }
            }
        }
        return nil
    }

    private var matchRules: [ReaderCSSMatchRule] {
        sheet.matchStyles(basePart: nil, context: context,
                          baseFontSize: Double(fontSize))
    }

    private var attributedTitle: AttributedString {
        let font = UIFont.boldSystemFont(ofSize: fontSize)
        let attributed = NSMutableAttributedString(
            string: titleText,
            attributes: [.font: font, .foregroundColor: baseColor])
        ReaderCSSAttributed.applyMatch(
            matchRules, to: attributed,
            range: NSRange(location: 0, length: attributed.length),
            baseFont: font)
        return AttributedString(attributed)
    }
}

/// 区域背景视图：背景色/背景图（asset:/data:/https:），空样式透明。
/// 书架/详情页背景用，独立 struct 不进各页 body 类型链深处。
struct ReaderCSSBackgroundView: View {
    let style: ReaderCSSStyle
    @State private var revision = 0

    var body: some View {
        Group {
            if let urlString = style.backgroundImageURL {
                Image(uiImage: ReaderCSSImageLoader.shared.image(for: urlString))
                    .resizable()
                    .scaledToFill()
            } else if let color = style.swiftUIColor("background-color")
                        ?? style.swiftUIColor("background") {
                color
            } else {
                Color.clear
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .readerCSSRemoteDidUpdate)) { _ in
            revision += 1
        }
        .id(revision)
    }
}

/// 卡片表面：样式非空才套背景/前景/圆角/内边距，空样式原样透传
/// （不裁剪原有阴影，空 CSS 行为不变）。
struct ReaderCSSCardSurface<Content: View>: View {
    let style: ReaderCSSStyle
    @ViewBuilder let content: () -> Content

    var body: some View {
        if style.isEmpty {
            content()
        } else {
            content()
                .padding(style.length(
                    "padding-top", baseFontSize: 16,
                    viewport: UIScreen.main.bounds.size).map { CGFloat($0) } ?? 0)
                .readerCSSSurface(style)
        }
    }
}
