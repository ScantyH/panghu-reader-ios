import Foundation

/// 与后端 chapter-title.js 对齐的本地纯文本分章规则。
/// 支持第X章/卷/回/篇/集、序章/楔子/番外、1、1. 001【】、结尾编号等；
/// 没有任何标题时按约 1 万字在段落边界自动分段。
enum ChapterRecognizer {
    private static let number = "[0-9０-９一二三四五六七八九十百千万两零〇壹贰叁肆伍陆柒捌玖拾佰仟]+"
    private static let unit = "[章节回卷篇集部]"
    private static let structPattern = "第\\s*\(number)\\s*\(unit)"
    private static let startStruct = "^\\s*\(structPattern)"
    private static let startNumUnit = "^\\s*\(number)\\s*[章节回卷篇](?=\\s*\\S)"
    private static let bareSep = "^\\s*\(number)\\s*[、.．:：]\\s*(?=[^\\s\\d])"
    private static let bareBracket = "^\\s*\(number)\\s*[\\[【（(]\\s*\\S"
    private static let bareSpace = "^\\s*(?:[0-9０-９]{1,4}|[一二三四五六七八九十百千万两零〇]{1,8})\\s+(?=\\S)"
    private static let special = "^(?:序章?|序言|引子?|引言|楔子|前言|后记|尾声|番外)(?:[\\s:：、.．\\-—].*)?$"
    private static let cjk = "\u{4E00}-\u{9FFF}"
    private static let cjkNumberPunctuation = "[\u{4E00}-\u{9FFF}0-9A-Za-z·—\\-《》“”‘’\\s]"
    private static let trailingNumber = "^[\(cjk)]\(cjkNumberPunctuation){3,29}\\d{1,4}\\s*$"

    static func normalize(_ raw: String) -> String {
        var title = raw
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        title = title.replacingOccurrences(
            of: "^正文\\s*[:：]?\\s*",
            with: "",
            options: [.regularExpression]
        )
        title = title.replacingOccurrences(
            of: "正文(?=\\s*\(structPattern))",
            with: "",
            options: [.regularExpression]
        )
        return title.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: [.regularExpression]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isChapterTitle(_ raw: String) -> Bool {
        let title = normalize(raw)
        guard !title.isEmpty, title.count <= 80 else { return false }
        if title.range(of: "[。！？!?]\\s*$", options: [.regularExpression]) != nil {
            return false
        }
        if fullMatch(title, special) { return true }
        if prefixMatch(title, startStruct) { return true }
        if prefixMatch(title, startNumUnit) { return true }
        if prefixMatch(title, bareSep) { return true }
        if prefixMatch(title, bareBracket) { return true }
        if prefixMatch(title, bareSpace) { return true }
        if fullMatch(title, trailingNumber) { return true }
        return false
    }

    static func split(_ text: String, fallbackTitle: String = "开始", target: Int = 10000) -> [LocalChapter] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var chapters: [(title: String, text: String)] = []
        var currentTitle = normalize(fallbackTitle).isEmpty ? "开始" : normalize(fallbackTitle)
        var currentLines: [String] = []
        var detected = 0

        func flush() {
            let body = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                chapters.append((currentTitle, body))
            }
        }

        for line in lines {
            if isChapterTitle(line) {
                flush()
                currentTitle = normalize(line)
                if currentTitle.isEmpty {
                    currentTitle = "第\(chapters.count + 1)章"
                }
                currentLines = []
                detected += 1
            } else {
                currentLines.append(line)
            }
        }
        flush()

        let result: [(title: String, text: String)]
        if detected == 0 {
            result = splitByLength(normalized, target: target)
        } else {
            result = chapters.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        return result.enumerated().map { index, item in
            LocalChapter(
                index: index,
                title: item.title.isEmpty ? "第\(index + 1)章" : item.title,
                content: item.text
            )
        }
    }

    private static func splitByLength(_ text: String, target: Int) -> [(title: String, text: String)] {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        let hasBlankLines = normalized.range(of: "\\n\\s*\\n", options: [.regularExpression]) != nil
        let blocks = (hasBlankLines ? normalized.components(separatedBy: "\n\n") : normalized.components(separatedBy: "\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !blocks.isEmpty else { return [] }

        var result: [(title: String, text: String)] = []
        var current: [String] = []
        var size = 0

        func flush() {
            guard !current.isEmpty else { return }
            result.append(("第\(result.count + 1)章", current.joined(separator: "\n\n")))
            current = []
            size = 0
        }

        for block in blocks {
            if !current.isEmpty, size + block.count + 2 > target {
                flush()
            }
            current.append(block)
            size += block.count + 2
            if size >= target {
                flush()
            }
        }
        flush()
        return result
    }

    private static func prefixMatch(_ text: String, _ pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func fullMatch(_ text: String, _ pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return false }
        return match.range == range
    }
}
