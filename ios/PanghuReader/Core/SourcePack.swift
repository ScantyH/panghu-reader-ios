import Foundation

/// 胖虎书源包：书源 JSON + 附带的替换规则，随源走。
/// 包格式：{"format": "panghu-source-pack", "version": 1, "sources": [...], "replaceRules": [...]}
///
/// 老格式（纯书源数组 / 单个书源 / 订阅文件）没有 replaceRules，拆包时 rules 为空，照常导入；
/// 书源原始 JSON 本身不改，包里多出来的字段只在 App 侧处理，不写回服务端书源。
enum SourcePack {
    static let format = "panghu-source-pack"
    static let version = 1

    /// 从任意导入 JSON 里拆出书源对象 + 附带规则。
    static func split(_ json: Any) -> (sources: [Any], rules: [ReplaceRule]) {
        if let dict = json as? [String: Any],
           let array = (dict["sources"] as? [Any]) ?? (dict["bookSources"] as? [Any]) {
            return (array.filter { $0 is [String: Any] }, rules(from: dict["replaceRules"]))
        }
        return (SourceImportSupport.objects(json).filter { $0 is [String: Any] }, [])
    }

    /// 导入的 items 数组里可能混着包对象（URL 订阅返回的单条就是整个包），展开它。
    static func splitItems(_ items: [Any]) -> (sources: [Any], rules: [ReplaceRule]) {
        var sources: [Any] = []
        var rules: [ReplaceRule] = []
        for item in items {
            if let dict = item as? [String: Any],
               (dict["sources"] as? [Any]) != nil || (dict["bookSources"] as? [Any]) != nil {
                let part = split(dict)
                sources.append(contentsOf: part.sources)
                rules.append(contentsOf: part.rules)
            } else {
                sources.append(item)
            }
        }
        return (sources, deduped(rules))
    }

    /// 打包：书源原始对象 + 当前替换规则。
    static func pack(sources: [[String: Any]], rules: [ReplaceRule]) -> [String: Any] {
        [
            "format": format,
            "version": version,
            "sources": sources,
            "replaceRules": rules.map { ruleDict($0) },
        ]
    }

    static func ruleDict(_ rule: ReplaceRule) -> [String: Any] {
        ["name": rule.name, "pattern": rule.pattern, "replacement": rule.replacement, "isRegex": rule.isRegex]
    }

    /// 合并附带规则：只加本机没有的名字，不覆盖已有同名规则。
    /// 返回合并后的全量 + 新加条数；saveReplaceRules 按名 upsert，全量发过去两种语义都安全。
    static func merged(existing: [ReplaceRule], attached: [ReplaceRule]) -> (all: [ReplaceRule], added: Int) {
        var names = Set(existing.map(\.name))
        var all = existing
        var added = 0
        for rule in attached where !rule.name.isEmpty && !rule.pattern.isEmpty && !names.contains(rule.name) {
            names.insert(rule.name)
            all.append(rule)
            added += 1
        }
        return (all, added)
    }

    /// 按名去重（多文件导入时同一规则出现多次只留第一条）。
    static func deduped(_ rules: [ReplaceRule]) -> [ReplaceRule] {
        var seen = Set<String>()
        return rules.filter { rule in
            guard !rule.name.isEmpty, !seen.contains(rule.name) else { return false }
            seen.insert(rule.name)
            return true
        }
    }

    // MARK: - 随源附带规则的本地记录

    /// bookSourceUrl → 规则名，只记名、不记规则内容，供书源详情页“扩展”板块展示。
    private static let recordKey = "sourcePack.attachedRules.v1"

    static func recordAttachedRules(_ names: [String], forSourceURLs urls: [String]) {
        guard !names.isEmpty, !urls.isEmpty else { return }
        var record = storedRecord()
        for url in urls {
            var current = Set(record[url] ?? [])
            current.formUnion(names)
            record[url] = Array(current).sorted()
        }
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: recordKey)
        }
    }

    static func attachedRuleNames(forSourceURL url: String) -> [String] {
        storedRecord()[url] ?? []
    }

    private static func storedRecord() -> [String: [String]] {
        guard let data = UserDefaults.standard.data(forKey: recordKey),
              let record = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return record
    }

    // MARK: - 详情页“扩展”板块

    struct ExtensionItem: Identifiable {
        let title: String
        let value: String
        var id: String { title + value }
    }

    /// 书源自带的标准字段，不算扩展。备注（bookSourceComment）已有独立的备注区，这里不重复列。
    private static let standardKeys: Set<String> = [
        "bookSourceUrl", "bookSourceName", "bookSourceGroup", "bookSourceComment",
        "bookSourceType", "enabled", "searchUrl", "exploreUrl", "loginUrl",
        "ruleSearch", "ruleDetail", "ruleToc", "ruleContent", "ruleExplore",
        "header", "weight", "lastUpdateTime", "customOrder", "respondTime",
        "_keyRequired", "hasKey", "keyHint",
    ]

    /// 从书源原始 JSON 里抽出扩展内容：扩展链接 + 随源规则 + 扩展字段。只展示，不改解析规则。
    static func extensionItems(from raw: [String: Any], attachedRuleNames: [String]) -> [ExtensionItem] {
        var items: [ExtensionItem] = []
        if let url = raw["exploreUrl"] as? String, !url.isEmpty {
            items.append(ExtensionItem(title: "发现地址", value: url))
        }
        if let url = raw["loginUrl"] as? String, !url.isEmpty {
            items.append(ExtensionItem(title: "登录地址", value: url))
        }
        if !attachedRuleNames.isEmpty {
            items.append(ExtensionItem(title: "随源替换规则", value: attachedRuleNames.joined(separator: "、")))
        }
        for key in raw.keys.sorted() where !standardKeys.contains(key) {
            items.append(ExtensionItem(title: "扩展字段 · \(key)", value: displayValue(raw[key])))
        }
        return items
    }

    private static func displayValue(_ value: Any?) -> String {
        switch value {
        case let text as String:
            return text.count > 100 ? String(text.prefix(100)) + "…" : text
        case let number as NSNumber:
            return number.stringValue
        case let array as [Any]:
            return "数组（\(array.count) 项）"
        case is [String: Any]:
            return "对象"
        case nil:
            return "空"
        default:
            let text = String(describing: value ?? "")
            return text.count > 100 ? String(text.prefix(100)) + "…" : text
        }
    }

    private static func rules(from value: Any?) -> [ReplaceRule] {
        guard let array = value as? [Any] else { return [] }
        return deduped(array.compactMap { item in
            guard let data = try? JSONSerialization.data(withJSONObject: item),
                  let rule = try? JSONDecoder().decode(ReplaceRule.self, from: data) else { return nil }
            return rule
        })
    }
}
