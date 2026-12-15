import Foundation
import CryptoKit

/// 后端模式全本地直连的书源同步：只从后端拉书源和密钥保存在本地，
/// 后续搜索/目录/正文/段评/本章说/作者说/热评全部 App 本地直连书源，
/// 与本地模式同一套 OfflineSourceStore runtime，阅读器一套共用。
///
/// 落盘口径：
/// - 书源 raw（后端 sanitize 后本就不含密钥，本地再剔一遍
///   `_runtime.key`）整批存 ApplicationSupport/BackendSources/
///   sources.json，与用户本地导入的书源文件分开；OfflineSourceStore
///   只在后端模式合并这一批（同 URL 后端批次优先），本地模式不混入。
/// - 密钥走 getBookSourceKey 单独拉，只写 OfflineSourceVars
///   （Keychain），永不进书源文件/日志。
/// - 后端停用的源同步关本地 enabled、后端已删的源从批次移除；
///   单源 raw 拉失败时保留本地旧副本，不因一次网络抖动丢源。
/// - 内容没变不 reload（reload 会 dispose 全部 runtime）。
@MainActor
final class BackendSourceSync {
    static let shared = BackendSourceSync()

    struct Result {
        var total = 0
        var synced = 0
        var failed = 0
        var keys = 0
        var changed = false
    }

    private var inFlight: Task<Result, Never>?
    private var lastSyncAt: Date?
    private var scheduledSync: Task<Void, Never>?

    /// 书源库管理写操作后防抖重同步：本地直连副本跟上后端书源库，
    /// 管理页改了不用等下次进搜索/阅读才生效。
    func scheduleSync(client: APIClient) {
        scheduledSync?.cancel()
        scheduledSync = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await self?.sync(client: client, force: true)
        }
    }
    private var lastSyncIdentity = ""
    /// 节流：同一实例同一账号 5 分钟内不重复全量同步；
    /// 缺源/强制/换实例换账号不受节流。
    private let throttleSeconds: TimeInterval = 300

    private var folder: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("BackendSources", isDirectory: true)
    }

    var sourcesFile: URL { folder.appendingPathComponent("sources.json") }

    private init() {}

    /// 本地是否已有这份书源（后端批次或本地导入都算）。
    func hasLocalSource(url: String) -> Bool {
        OfflineSourceStore.shared.sources.contains { $0.bookSourceUrl == url }
    }

    /// 同步后端书源+密钥到本地。force 跳过节流（书源管理改动后、
    /// 搜索/阅读缺源时用）；onlyURLs 非空时只补拉这几份并合并进批次。
    @discardableResult
    func sync(client: APIClient, force: Bool = false,
              onlyURLs: [String]? = nil) async -> Result {
        if let inFlight { return await inFlight.value }
        let identity = client.baseURL.absoluteString + "|"
            + (UserDefaults.standard.string(forKey: "username") ?? "")
        if !force, onlyURLs == nil,
           identity == lastSyncIdentity,
           let last = lastSyncAt,
           Date().timeIntervalSince(last) < throttleSeconds,
           !OfflineSourceStore.shared.sources.isEmpty {
            return Result(total: OfflineSourceStore.shared.sources.count,
                          synced: OfflineSourceStore.shared.sources.count)
        }
        let task = Task { await performSync(client: client, onlyURLs: onlyURLs) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        if result.failed == 0 || result.synced > 0 {
            lastSyncAt = Date()
            lastSyncIdentity = identity
        }
        return result
    }

    /// 阅读/搜索前确保某份书源已在本地：已有且密钥不缺直接返回；
    /// 缺源强制补拉这一份，密钥缺失/过期走既有 refreshSourceKey。
    func ensureSource(client: APIClient, url: String) async {
        guard !url.isEmpty, !url.hasPrefix("local://") else { return }
        if !hasLocalSource(url: url) {
            _ = await sync(client: client, force: true, onlyURLs: [url])
        }
        if OfflineSourceVars.keyNeedsRefresh(sourceURL: url) {
            _ = await OfflineSourceStore.shared.refreshSourceKey(sourceURL: url)
        }
    }

    private func performSync(client: APIClient, onlyURLs: [String]?) async -> Result {
        var result = Result()
        let rows: [BookSourceRow]
        do {
            rows = try await client.sourceList()
        } catch {
            Diagnostics.shared.record(
                "SOURCE", "后端书源列表拉取失败，继续用本地副本：\(error.localizedDescription)")
            result.failed = 1
            return result
        }
        let wanted = onlyURLs.map(Set.init)
        let targets = rows.filter { wanted?.contains($0.bookSourceUrl) ?? true }
        result.total = targets.count

        // 逐源拉 raw（并发 4）：sanitize 后无密钥，本地再剔一遍。
        var fetched: [String: [String: Any]] = [:]
        var failedURLs: [String] = []
        let chunkSize = 4
        var cursor = 0
        while cursor < targets.count {
            let chunk = Array(targets[cursor..<min(cursor + chunkSize, targets.count)])
            cursor += chunk.count
            await withTaskGroup(of: (String, [String: Any]?).self) { group in
                for row in chunk {
                    group.addTask { @MainActor in
                        guard let raw = try? await client.bookSourceRaw(
                            url: row.bookSourceUrl),
                              var dict = raw as? [String: Any] else {
                            return (row.bookSourceUrl, nil)
                        }
                        if var runtime = dict["_runtime"] as? [String: Any] {
                            runtime.removeValue(forKey: "key")
                            dict["_runtime"] = runtime
                        }
                        dict.removeValue(forKey: "keyHint")
                        return (row.bookSourceUrl, dict)
                    }
                }
                for await (url, dict) in group {
                    if let dict {
                        fetched[url] = dict
                    } else {
                        failedURLs.append(url)
                    }
                }
            }
        }
        result.synced = fetched.count
        result.failed = failedURLs.count

        // 合并落盘：全量同步以本批为准（后端删源随之移除），
        // 失败的源保留本地旧副本；onlyURLs 补拉只合并这几份。
        var merged = loadStoredObjects()
        if onlyURLs == nil {
            let keep = Set(targets.map(\.bookSourceUrl))
            merged = merged.filter { keep.contains($0.url) }
        }
        var byURL = Dictionary(merged.map { ($0.url, $0.dict) },
                               uniquingKeysWith: { _, last in last })
        for (url, dict) in fetched { byURL[url] = dict }
        // 顺序与后端列表一致，补拉的旧源排在后面。
        var ordered: [[String: Any]] = []
        var placed = Set<String>()
        for row in rows {
            if let dict = byURL[row.bookSourceUrl] {
                ordered.append(dict)
                placed.insert(row.bookSourceUrl)
            }
        }
        for (url, dict) in byURL where !placed.contains(url) {
            ordered.append(dict)
        }
        result.changed = writeStoredObjects(ordered)

        // enabled 与 seen 先落 defaults，再 reload，避免 load()
        // 把后端停用的源当新导入自动启用。
        applyEnabled(rows: rows, onlyURLs: onlyURLs)

        // 后端选定的线路只在本地还没选过时带过来；之后本地切线为准，
        // 不被每次同步覆盖回去。
        for row in targets {
            guard let dict = fetched[row.bookSourceUrl],
                  let line = (dict["_line"] as? [String: Any])?["url"] as? String,
                  !line.isEmpty,
                  OfflineSourceVars.loadCache(row.bookSourceUrl)["qdBaseOverride"] == nil
            else { continue }
            OfflineSourceVars.setCacheValue(
                line, forKey: "qdBaseOverride", sourceURL: row.bookSourceUrl)
        }

        if result.changed {
            OfflineSourceStore.shared.reload()
        }

        // 密钥：有钥/需钥的源逐份拉（并发 4），只进 Keychain vars。
        let keyTargets = targets.filter { $0.hasKey || $0.requiresKey }
        var keyCursor = 0
        while keyCursor < keyTargets.count {
            let chunk = Array(
                keyTargets[keyCursor..<min(keyCursor + chunkSize, keyTargets.count)])
            keyCursor += chunk.count
            await withTaskGroup(of: Bool.self) { group in
                for row in chunk {
                    group.addTask { @MainActor in
                        await self.pullKey(client: client, url: row.bookSourceUrl)
                    }
                }
                for await ok in group where ok { result.keys += 1 }
            }
        }
        await syncReplaceRules(client: client)
        Diagnostics.shared.record(
            "SOURCE",
            "后端书源同步完成：共 \(result.total) 份，落盘 \(result.synced)，"
                + "失败保留旧副本 \(result.failed)，密钥 \(result.keys)，"
                + "内容\(result.changed ? "有变化已重载" : "无变化")")
        return result
    }

    // MARK: - 替换规则（用户数据同步，本地应用）

    private static let replaceRulesKey = "backend.replaceRules"

    /// 替换规则从后端拉到本地存一份，正文本地直连后在本机应用，
    /// 与原后端 getBookContent 应用口径一致（默认正则，isRegex
    /// 显式 false 按纯文本，坏规则跳过）。
    private func syncReplaceRules(client: APIClient) async {
        guard let rules = try? await client.replaceRules() else { return }
        let dicts: [[String: Any]] = rules.map {
            ["name": $0.name, "pattern": $0.pattern,
             "replacement": $0.replacement, "isRegex": $0.isRegex]
        }
        if let data = try? JSONSerialization.data(withJSONObject: dicts) {
            UserDefaults.standard.set(data, forKey: Self.replaceRulesKey)
        }
    }

    static func applyReplaceRules(_ text: String) -> String {
        guard let data = UserDefaults.standard.data(forKey: replaceRulesKey),
              let rules = try? JSONSerialization.jsonObject(with: data)
                as? [[String: Any]], !rules.isEmpty else { return text }
        var result = text
        for rule in rules {
            let pattern = rule["pattern"] as? String ?? ""
            guard !pattern.isEmpty else { continue }
            let replacement = rule["replacement"] as? String ?? ""
            if (rule["isRegex"] as? Bool) == false {
                result = result.replacingOccurrences(
                    of: pattern, with: replacement)
            } else if let regex = try? NSRegularExpression(pattern: pattern) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(location: 0,
                                   length: (result as NSString).length),
                    withTemplate: replacement)
            }
        }
        return result
    }

    private func pullKey(client: APIClient, url: String) async -> Bool {
        guard let keyResult = try? await client.bookSourceKey(url: url),
              keyResult.hasKey, !keyResult.key.isEmpty else { return false }
        let oldKey = OfflineSourceVars.key(for: url)
        OfflineSourceVars.update(sourceURL: url) { vars in
            vars["密钥"] = keyResult.key
            vars["key"] = keyResult.key
        }
        OfflineSourceVars.noteKeyRefreshed(sourceURL: url)
        if keyResult.key != oldKey, !oldKey.isEmpty {
            OfflineSourceStore.shared.resetRuntime(url)
        }
        return true
    }

    private func applyEnabled(rows: [BookSourceRow], onlyURLs: [String]?) {
        let defaults = UserDefaults.standard
        var enabled = Set(defaults.array(forKey: "offline.enabledSources") as? [String] ?? [])
        var seen = Set(defaults.array(forKey: "offline.seenSources") as? [String] ?? [])
        let wanted = onlyURLs.map(Set.init)
        for row in rows where wanted?.contains(row.bookSourceUrl) ?? true {
            seen.insert(row.bookSourceUrl)
            if row.enabled {
                enabled.insert(row.bookSourceUrl)
            } else {
                enabled.remove(row.bookSourceUrl)
            }
        }
        defaults.set(Array(enabled), forKey: "offline.enabledSources")
        defaults.set(Array(seen), forKey: "offline.seenSources")
    }

    private func loadStoredObjects() -> [(url: String, dict: [String: Any])] {
        guard let data = try? Data(contentsOf: sourcesFile),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return list.compactMap { dict in
            let url = dict["bookSourceUrl"] as? String ?? ""
            return url.isEmpty ? nil : (url, dict)
        }
    }

    /// 内容哈希没变不写盘、不 reload；返回是否真的变了。
    private func writeStoredObjects(_ objects: [[String: Any]]) -> Bool {
        guard let data = try? JSONSerialization.data(
            withJSONObject: objects, options: [.sortedKeys]) else { return false }
        let old = try? Data(contentsOf: sourcesFile)
        if let old,
           SHA256.hash(data: old) == SHA256.hash(data: data) {
            return false
        }
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        do {
            try data.write(to: sourcesFile, options: .atomic)
            return true
        } catch {
            Diagnostics.shared.record(
                "SOURCE", "后端书源落盘失败：\(error.localizedDescription)")
            return false
        }
    }
}
