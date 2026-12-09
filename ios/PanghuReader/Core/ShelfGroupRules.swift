import Foundation

/// 自动分组规则：新书进书架时按规则自动归组；手动移过分组的书永远不被自动改组。
///
/// 规则只存在本机（UserDefaults，按作用域分开：本地模式 "local"，后端模式见
/// `ShelfBridge.orderScope`），不写回服务端；目标分组按名字找，找不到就跳过这条规则。
/// 模板只确认了有 `ShelfGroupRule`，自动分组逻辑未公开，这里按胖虎自己的数据实现。
struct ShelfGroupRule: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        /// 按书源：originName 包含匹配文本（本地文件书的 originName 是“本地书库”）。
        case source
        /// 按阅读状态：未读 / 在读 / 已读完。
        case progress

        var title: String {
            switch self {
            case .source: return "按书源"
            case .progress: return "按阅读状态"
            }
        }
    }

    var id: String
    var enabled: Bool
    var kind: Kind
    /// source：书源名包含的文本；progress：未读 / 在读 / 已读完。
    var match: String
    var targetGroupName: String

    init(id: String = UUID().uuidString, enabled: Bool = true,
         kind: Kind, match: String, targetGroupName: String) {
        self.id = id
        self.enabled = enabled
        self.kind = kind
        self.match = match
        self.targetGroupName = targetGroupName
    }
}

/// 规则匹配只用这几个字段：后端书、本地文件书、本地网络书都能转过来。
struct GroupRuleSubject {
    var bookUrl: String
    var originName: String
    var durChapterIndex: Int
    var durChapterPos: Int
    var totalChapterNum: Int

    /// 未读：在第 0 章且位置为 0；已读完：读到最后一章；其余在读。
    var progressState: String {
        if durChapterIndex == 0 && durChapterPos == 0 { return "未读" }
        if totalChapterNum > 0 && durChapterIndex >= totalChapterNum - 1 { return "已读完" }
        return "在读"
    }
}

extension Book {
    var ruleSubject: GroupRuleSubject {
        GroupRuleSubject(
            bookUrl: bookUrl,
            originName: originName,
            durChapterIndex: durChapterIndex,
            durChapterPos: durChapterPos,
            totalChapterNum: totalChapterNum
        )
    }
}

extension LocalBook {
    var ruleSubject: GroupRuleSubject {
        GroupRuleSubject(
            // 与 ShelfBridge.url(for:) 同值（"local://" + id），这里不用 ShelfBridge，
            // 避免非隔离代码调 @MainActor 的 ShelfBridge。
            bookUrl: "local://" + id,
            originName: "本地书库",
            durChapterIndex: progressIndex,
            durChapterPos: progressChars,
            totalChapterNum: chapters.count
        )
    }
}

extension LocalSourceBook {
    var ruleSubject: GroupRuleSubject {
        GroupRuleSubject(
            bookUrl: bookUrl,
            originName: sourceName,
            durChapterIndex: progressIndex,
            durChapterPos: progressParagraph ?? 0,
            totalChapterNum: chapterCount
        )
    }
}

/// 自动分组规则的本机存取：规则 + 手动分组记录（bookUrl 集合）都按作用域存。
@MainActor
final class ShelfGroupRuleStore: ObservableObject {
    static let shared = ShelfGroupRuleStore()

    static let progressStates = ["未读", "在读", "已读完"]

    @Published private(set) var rules: [ShelfGroupRule] = []

    private var scope = "local"
    private var loadedScope: String?
    private var manualBookUrls: Set<String> = []
    private var seeded = false

    private func rulesKey(_ scope: String) -> String { "shelf.groupRules." + scope }
    private func manualKey(_ scope: String) -> String { "shelf.manualGroupedBooks." + scope }
    private func seededKey(_ scope: String) -> String { "shelf.groupRulesSeeded." + scope }

    /// 切到某个作用域读回规则与手动分组记录；同一作用域重复调用不重复读盘。
    func use(scope: String) {
        guard loadedScope != scope else { return }
        self.scope = scope
        loadedScope = scope
        if let data = UserDefaults.standard.data(forKey: rulesKey(scope)),
           let list = try? JSONDecoder().decode([ShelfGroupRule].self, from: data) {
            rules = list
        } else {
            rules = []
        }
        let saved = UserDefaults.standard.stringArray(forKey: manualKey(scope)) ?? []
        manualBookUrls = Set(saved)
        seeded = UserDefaults.standard.bool(forKey: seededKey(scope))
    }

    private func saveRules() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        UserDefaults.standard.set(data, forKey: rulesKey(scope))
    }

    private func saveManual() {
        UserDefaults.standard.set(Array(manualBookUrls), forKey: manualKey(scope))
    }

    func add(_ rule: ShelfGroupRule) {
        rules.append(rule)
        saveRules()
    }

    func setEnabled(_ enabled: Bool, for rule: ShelfGroupRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index].enabled = enabled
        saveRules()
    }

    func delete(at offsets: IndexSet) {
        rules.remove(atOffsets: offsets)
        saveRules()
    }

    func delete(_ rule: ShelfGroupRule) {
        rules.removeAll { $0.id == rule.id }
        saveRules()
    }

    /// 用户手动移过分组（含移回未分组）：记下来，自动分组永远不再动这本书。
    func markManual(bookUrl: String, scope: String) {
        use(scope: scope)
        guard !bookUrl.isEmpty else { return }
        manualBookUrls.insert(bookUrl)
        saveManual()
    }

    func isManual(bookUrl: String, scope: String) -> Bool {
        use(scope: scope)
        return manualBookUrls.contains(bookUrl)
    }

    /// 首次整理时，把当前已在分组里的书都记成“手动分组”——这个版本之前没有
    /// 自动分组，已在分组里的书必然是手动移的；避免第一次整理就把它们挪走。
    func ensureSeeded(books: [Book], scope: String) {
        use(scope: scope)
        guard !seeded else { return }
        seeded = true
        UserDefaults.standard.set(true, forKey: seededKey(scope))
        for book in books where book.group != 0 {
            manualBookUrls.insert(book.bookUrl)
        }
        saveManual()
    }

    private func matchTarget(for subject: GroupRuleSubject, groups: [String],
                             respectManual: Bool, scope: String) -> String? {
        if respectManual, isManual(bookUrl: subject.bookUrl, scope: scope) { return nil }
        for rule in rules where rule.enabled {
            let matched: Bool
            switch rule.kind {
            case .source:
                let needle = rule.match.trimmingCharacters(in: .whitespacesAndNewlines)
                matched = !needle.isEmpty
                    && subject.originName.localizedCaseInsensitiveContains(needle)
            case .progress:
                matched = subject.progressState == rule.match
            }
            if matched, groups.contains(rule.targetGroupName) {
                return rule.targetGroupName
            }
        }
        return nil
    }

    /// 第一条启用的、匹配且目标分组存在的规则；手动移过的书返回 nil。
    func targetGroupName(for subject: GroupRuleSubject, groups: [String], scope: String) -> String? {
        use(scope: scope)
        return matchTarget(for: subject, groups: groups, respectManual: true, scope: scope)
    }

    /// 手动整理：对全部非手动书重算规则。
    /// 返回（要移动的书与目标分组，命中规则却被手动挡住的本数）。
    func plan(for books: [Book], groups: [String], scope: String)
        -> (apply: [(book: Book, group: String)], skippedManual: Int) {
        use(scope: scope)
        ensureSeeded(books: books, scope: scope)
        var apply: [(Book, String)] = []
        var skipped = 0
        for book in books {
            if isManual(bookUrl: book.bookUrl, scope: scope) {
                // 只有命中规则的才算“未动”，没命中规则的书本来就不用动。
                if matchTarget(for: book.ruleSubject, groups: groups,
                               respectManual: false, scope: scope) != nil {
                    skipped += 1
                }
                continue
            }
            if let name = matchTarget(for: book.ruleSubject, groups: groups,
                                      respectManual: true, scope: scope) {
                apply.append((book, name))
            }
        }
        return (apply, skipped)
    }
}
