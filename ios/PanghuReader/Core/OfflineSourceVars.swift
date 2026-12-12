import Foundation

/// 离线书源的共享变量与缓存（key、cookie、did 等）：同一书源的全部 lane
/// （content/markers/panel/hot/author/preload）共用同一份持久存储，
/// WebView 源的 getVariable/cache 与规则源的 @get 也共用。
///
/// 一致性口径：所有读-改-写都走同一把串行锁，且写入一律逐键合并
/// （update / setValue / setCacheValue），不再拿某个 lane 的旧快照整表覆盖，
/// 避免组间并行时互相抹掉对方刚写的 key/token。
/// 注意：JS 堆里的状态（如段落 key 映射）不在这里，它只活在各自 lane 的
/// WKWebView 里、不跨组共享；这里共享的只有 vars/cache/Cookie/登录态。
enum OfflineSourceVars {
    /// 串行锁：UserDefaults 本身线程安全，但“读整表→改一键→写回”不是原子的，
    /// 多 lane 并发写会丢更新，必须整段加锁。
    private static let lock = NSLock()

    static func storageKey(_ sourceURL: String) -> String {
        "offline.vars.\(sourceURL)"
    }

    static func cacheStorageKey(_ sourceURL: String) -> String {
        "offline.cache.\(sourceURL)"
    }

    // MARK: - vars

    static func load(_ sourceURL: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(sourceURL)
    }

    /// 整表覆盖，仅保留给旧调用方（如密钥同步先 load 再 save）；
    /// 新代码一律用 update/setValue 逐键合并，整表覆盖会抹掉其它 lane 的并发写入。
    static func save(_ sourceURL: String, _ vars: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        UserDefaults.standard.set(vars, forKey: storageKey(sourceURL))
    }

    /// 逐键合并更新：锁内读最新整表、只改 mutate 触及的键、再写回。
    /// mutate 闭包里不要再调用本枚举的其它方法（NSLock 不可重入，会死锁）。
    @discardableResult
    static func update(
        sourceURL: String,
        _ mutate: (inout [String: String]) -> Void
    ) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        var vars = loadLocked(sourceURL)
        mutate(&vars)
        UserDefaults.standard.set(vars, forKey: storageKey(sourceURL))
        return vars
    }

    /// 单键写入（value 为 nil 表示删键），与其它 lane 的写入逐键合并、不互相覆盖。
    static func setValue(_ value: String?, forKey key: String, sourceURL: String) {
        update(sourceURL: sourceURL) { vars in
            if let value {
                vars[key] = value
            } else {
                vars.removeValue(forKey: key)
            }
        }
    }

    static func key(for sourceURL: String) -> String {
        let vars = load(sourceURL)
        return (vars["密钥"] ?? vars["key"] ?? vars["pyqdKey"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func value(_ sourceURL: String, _ key: String) -> String {
        load(sourceURL)[key] ?? ""
    }

    // MARK: - cache（与 vars 同一把锁、同一套逐键合并口径）

    static func loadCache(_ sourceURL: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadCacheLocked(sourceURL)
    }

    /// 逐键合并更新 cache，语义同 update(sourceURL:_:)。
    @discardableResult
    static func updateCache(
        sourceURL: String,
        _ mutate: (inout [String: String]) -> Void
    ) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        var cache = loadCacheLocked(sourceURL)
        mutate(&cache)
        UserDefaults.standard.set(cache, forKey: cacheStorageKey(sourceURL))
        return cache
    }

    /// 单键写入 cache（value 为 nil 表示删键）。
    static func setCacheValue(_ value: String?, forKey key: String, sourceURL: String) {
        updateCache(sourceURL: sourceURL) { cache in
            if let value {
                cache[key] = value
            } else {
                cache.removeValue(forKey: key)
            }
        }
    }

    static func cacheValue(_ sourceURL: String, _ key: String) -> String {
        loadCache(sourceURL)[key] ?? ""
    }

    // MARK: - deviceID 单飞

    /// 设备 ID 在共享 cache 里只生成一次：多 lane 并发首次取用时，
    /// 锁保证只有一个生成并落盘，其余 lane 读到同一个值，不再各生成各的。
    static func deviceID(sourceURL: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        var cache = loadCacheLocked(sourceURL)
        if let existing = cache["pyqdDid"], !existing.isEmpty {
            return existing
        }
        let generated = "ios-" + UUID().uuidString.lowercased()
        cache["pyqdDid"] = generated
        UserDefaults.standard.set(cache, forKey: cacheStorageKey(sourceURL))
        return generated
    }

    // MARK: - 锁内实现（调用方必须已持锁）

    private static func loadLocked(_ sourceURL: String) -> [String: String] {
        UserDefaults.standard.dictionary(forKey: storageKey(sourceURL)) as? [String: String] ?? [:]
    }

    private static func loadCacheLocked(_ sourceURL: String) -> [String: String] {
        UserDefaults.standard.dictionary(forKey: cacheStorageKey(sourceURL)) as? [String: String] ?? [:]
    }
}
