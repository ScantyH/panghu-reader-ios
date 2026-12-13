import Foundation
import Security

extension Notification.Name {
    /// 书源密钥为空/过期/被标记失效，需要上层重拉（userInfo["sourceURL"]）。
    /// OfflineSourceStore 自己也监听并尝试重拉；广播给其它持有 APIClient
    /// 的上层（如后端模式 provider）做兜底，两边都靠单飞+冷却防重复拉。
    static let phSourceKeyNeedsRefresh = Notification.Name("ph.sourceKeyNeedsRefresh")
}

/// 离线书源的共享变量与缓存（key、cookie、did 等）：同一书源的全部 lane
/// （content/markers/panel/hot/author/preload）共用同一份持久存储，
/// WebView 源的 getVariable/cache 与规则源的 @get 也共用。
///
/// 一致性口径：所有读-改-写都走同一把串行锁，且写入一律逐键合并
/// （update / setValue / setCacheValue），不再拿某个 lane 的旧快照整表覆盖，
/// 避免组间并行时互相抹掉对方刚写的 key/token。
/// 注意：JS 堆里的状态（如段落 key 映射）不在这里，它只活在各自 lane 的
/// WKWebView 里、不跨组共享；这里共享的只有 vars/cache/Cookie/登录态。
///
/// 安全口径（目标7）：书源密钥类键（密钥/key/pyqdKey/qdAuthKey）只存
/// Keychain，不再进 UserDefaults 明文表；load 时合并回字典供 JS 使用，
/// 落盘的 UserDefaults 表里永远剔除这些键。旧版本已写进 UserDefaults 的
/// 密钥在首次 load 时迁移进 Keychain 并删旧值；Keychain 写失败则保留
/// 旧值不丢，下次 load 再迁。
///
/// 非标量口径（目标7）：JS 写入的对象/数组/数字/布尔走独立的 JSON 表
/// （offline.varsJSON.*，值是 JSON 文本），与字符串表同锁逐键合并；
/// 同一键写标量清 JSON、写 JSON 清标量，后写为准。
enum OfflineSourceVars {
    /// 串行锁：UserDefaults 本身线程安全，但“读整表→改一键→写回”不是原子的，
    /// 多 lane 并发写会丢更新，必须整段加锁。
    private static let lock = NSLock()

    /// 密钥类键名：这些键的值只进 Keychain。别名各自独立存（JS 可能只删
    /// pyqdKey 缓存，不应连带删掉用户填的 key），key(for:) 按优先级取。
    static let sensitiveKeys: Set<String> = ["密钥", "key", "pyqdKey", "qdAuthKey"]

    static func storageKey(_ sourceURL: String) -> String {
        "offline.vars.\(sourceURL)"
    }

    static func cacheStorageKey(_ sourceURL: String) -> String {
        "offline.cache.\(sourceURL)"
    }

    private static func jsonStorageKey(_ sourceURL: String) -> String {
        "offline.varsJSON.\(sourceURL)"
    }

    private static func jsonCacheStorageKey(_ sourceURL: String) -> String {
        "offline.cacheJSON.\(sourceURL)"
    }

    private static func keyMetaKey(_ sourceURL: String) -> String {
        "offline.keyMeta.\(sourceURL)"
    }

    // MARK: - vars

    static func load(_ sourceURL: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(sourceURL)
    }

    /// 整表覆盖，仅保留给旧调用方（如密钥同步先 load 再 save）；
    /// 新代码一律用 update/setValue 逐键合并，整表覆盖会抹掉其它 lane 的并发写入。
    /// 密钥类键仍只进 Keychain，UserDefaults 表里剔除。
    static func save(_ sourceURL: String, _ vars: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        persistVarsLocked(sourceURL, vars)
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
        let before = vars
        mutate(&vars)
        persistVarsLocked(sourceURL, vars)
        // 标量写入覆盖同名 JSON 变量（后写为准）；只清本次真正改动的键，
        // 不能因为整表里带着旧标量就把其它 lane 刚写的 JSON 变量抹掉。
        var json = loadJSONTextLocked(jsonStorageKey(sourceURL))
        var jsonChanged = false
        for (key, value) in vars where before[key] != value {
            if json.removeValue(forKey: key) != nil { jsonChanged = true }
        }
        if jsonChanged {
            UserDefaults.standard.set(json, forKey: jsonStorageKey(sourceURL))
        }
        return vars
    }

    /// 单键写入（value 为 nil 表示删键），与其它 lane 的写入逐键合并、不互相覆盖。
    static func setValue(_ value: String?, forKey key: String, sourceURL: String) {
        lock.lock()
        defer { lock.unlock() }
        var vars = loadLocked(sourceURL)
        if let value {
            vars[key] = value
        } else {
            vars.removeValue(forKey: key)
        }
        persistVarsLocked(sourceURL, vars)
        // 标量后写为准：清掉同名 JSON 变量，避免读的时候两边打架。
        var json = loadJSONTextLocked(jsonStorageKey(sourceURL))
        if json.removeValue(forKey: key) != nil {
            UserDefaults.standard.set(json, forKey: jsonStorageKey(sourceURL))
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

    // MARK: - 非标量变量（JSON 对象/数组/数字/布尔）

    /// 写入任意 JSON 值（对象/数组/数字/布尔/字符串）；value 为 nil 或
    /// NSNull 表示删键。无法 JSON 序列化的值直接忽略，不写坏表。
    static func setJSONValue(_ value: Any?, forKey key: String, sourceURL: String) {
        guard let value, !(value is NSNull) else {
            setValue(nil, forKey: key, sourceURL: sourceURL)
            return
        }
        if let text = value as? String {
            setValue(text, forKey: key, sourceURL: sourceURL)
            return
        }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value]),
              let wrapped = String(data: data, encoding: .utf8),
              wrapped.count >= 2 else { return }
        setJSONText(String(wrapped.dropFirst().dropLast()), forKey: key, sourceURL: sourceURL)
    }

    /// 直接写入 JSON 文本（规则源回写时用）。文本必须是 [value] 包裹形式
    /// （与 setJSONValue 同口径），这样数字/布尔等片段也能无歧义解析。
    static func setJSONText(_ jsonText: String?, forKey key: String, sourceURL: String) {
        lock.lock()
        defer { lock.unlock() }
        var json = loadJSONTextLocked(jsonStorageKey(sourceURL))
        if let jsonText, !jsonText.isEmpty {
            json[key] = jsonText
        } else {
            json.removeValue(forKey: key)
        }
        UserDefaults.standard.set(json, forKey: jsonStorageKey(sourceURL))
        // JSON 后写为准：清掉同名标量（密钥类键不走 JSON 表，见下方守卫）。
        if jsonText != nil, !sensitiveKeys.contains(key) {
            var vars = loadLocked(sourceURL)
            if vars.removeValue(forKey: key) != nil {
                persistVarsLocked(sourceURL, vars)
            }
        }
    }

    /// 读单个 JSON 变量（已解析成 Foundation 对象）；不存在返回 nil。
    static func jsonValue(_ sourceURL: String, _ key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        guard let text = loadJSONTextLocked(jsonStorageKey(sourceURL))[key] else { return nil }
        return Self.parseJSONText(text)
    }

    /// 全部 JSON 变量（键 → 已解析对象），注入 JS vars 时与标量表合并。
    static func loadJSONValues(_ sourceURL: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: Any] = [:]
        for (key, text) in loadJSONTextLocked(jsonStorageKey(sourceURL)) {
            if let value = Self.parseJSONText(text) { out[key] = value }
        }
        return out
    }

    /// 全部 JSON 变量的原文（键 → JSON 文本），规则源 diff 回写时比对用。
    static func loadJSONTexts(_ sourceURL: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadJSONTextLocked(jsonStorageKey(sourceURL))
    }

    /// 标量 + JSON 合并后的全部变量（供 source.getVariable() 无参返回整表）。
    static func allVariables(_ sourceURL: String) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in load(sourceURL) { out[key] = value }
        for (key, value) in loadJSONValues(sourceURL) { out[key] = value }
        return out
    }

    private static func parseJSONText(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8),
              let wrapped = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let first = wrapped.first else {
            // 兼容直接存对象/数组原文的情况（非 [value] 包裹）。
            guard let data = text.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
        return first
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
        persistCacheLocked(sourceURL, cache)
        return cache
    }

    /// 单键写入 cache（value 为 nil 表示删键）。
    static func setCacheValue(_ value: String?, forKey key: String, sourceURL: String) {
        lock.lock()
        defer { lock.unlock() }
        var cache = loadCacheLocked(sourceURL)
        if let value {
            cache[key] = value
        } else {
            cache.removeValue(forKey: key)
        }
        persistCacheLocked(sourceURL, cache)
        var json = loadJSONTextLocked(jsonCacheStorageKey(sourceURL))
        if json.removeValue(forKey: key) != nil {
            UserDefaults.standard.set(json, forKey: jsonCacheStorageKey(sourceURL))
        }
    }

    /// cache 的非标量写入（对象/数组），语义同 setJSONValue。
    static func setCacheJSONValue(_ value: Any?, forKey key: String, sourceURL: String) {
        guard let value, !(value is NSNull) else {
            setCacheValue(nil, forKey: key, sourceURL: sourceURL)
            return
        }
        if let text = value as? String {
            setCacheValue(text, forKey: key, sourceURL: sourceURL)
            return
        }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value]),
              let wrapped = String(data: data, encoding: .utf8),
              wrapped.count >= 2 else { return }
        lock.lock()
        defer { lock.unlock() }
        var json = loadJSONTextLocked(jsonCacheStorageKey(sourceURL))
        json[key] = String(wrapped.dropFirst().dropLast())
        UserDefaults.standard.set(json, forKey: jsonCacheStorageKey(sourceURL))
        if !sensitiveKeys.contains(key) {
            var cache = loadCacheLocked(sourceURL)
            if cache.removeValue(forKey: key) != nil {
                persistCacheLocked(sourceURL, cache)
            }
        }
    }

    static func cacheValue(_ sourceURL: String, _ key: String) -> String {
        loadCache(sourceURL)[key] ?? ""
    }

    static func cacheJSONValue(_ sourceURL: String, _ key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        guard let text = loadJSONTextLocked(jsonCacheStorageKey(sourceURL))[key] else { return nil }
        return Self.parseJSONText(text)
    }

    // MARK: - 密钥轮换状态（目标10）

    /// 密钥默认有效期：后端没给过期时间，7 天主动重拉一次防轮换后旧钥失效；
    /// 重拉拿到同值只是刷新时间戳，不重置运行时。
    static let keyMaxAgeSeconds: Double = 7 * 24 * 3600

    /// 是否需要重拉密钥：为空、从未记录更新时间且已超龄、或被标记失效
    /// （401/密钥占位页触发 markKeyInvalid 后，失效时间晚于更新时间）。
    static func keyNeedsRefresh(sourceURL: String, maxAge: Double = keyMaxAgeSeconds) -> Bool {
        if key(for: sourceURL).isEmpty { return true }
        lock.lock()
        defer { lock.unlock() }
        let meta = loadKeyMetaLocked(sourceURL)
        let updatedAt = meta["updatedAt"] ?? 0
        let invalidatedAt = meta["invalidatedAt"] ?? 0
        if invalidatedAt > updatedAt { return true }
        // 老版本迁移进来的密钥没有 updatedAt：给一个宽限期（首次见到就记时），
        // 避免升级后全部书源同时重拉；宽限期后按正常超龄口径走。
        if updatedAt <= 0 {
            var next = meta
            next["updatedAt"] = Date().timeIntervalSince1970
            UserDefaults.standard.set(next, forKey: keyMetaKey(sourceURL))
            return false
        }
        return Date().timeIntervalSince1970 - updatedAt > maxAge
    }

    /// 标记密钥失效（401/密钥占位/签名失败）：下次取 runtime 或上层监听
    /// 广播后重拉。只记时间不删旧钥，重拉失败时旧钥还能兜底。
    static func markKeyInvalid(sourceURL: String) {
        lock.lock()
        var meta = loadKeyMetaLocked(sourceURL)
        meta["invalidatedAt"] = Date().timeIntervalSince1970
        UserDefaults.standard.set(meta, forKey: keyMetaKey(sourceURL))
        lock.unlock()
        NotificationCenter.default.post(
            name: .phSourceKeyNeedsRefresh, object: nil,
            userInfo: ["sourceURL": sourceURL])
    }

    /// 重拉成功后清失效标记并记更新时间（写密钥本身走 update/setValue，
    /// 那里也会记 updatedAt，这里负责清 invalidatedAt）。
    static func noteKeyRefreshed(sourceURL: String) {
        lock.lock()
        defer { lock.unlock() }
        var meta = loadKeyMetaLocked(sourceURL)
        meta["updatedAt"] = Date().timeIntervalSince1970
        meta["invalidatedAt"] = 0
        UserDefaults.standard.set(meta, forKey: keyMetaKey(sourceURL))
    }

    private static func loadKeyMetaLocked(_ sourceURL: String) -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: keyMetaKey(sourceURL)) as? [String: Double] ?? [:]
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
        persistCacheLocked(sourceURL, cache)
        return generated
    }

    // MARK: - 锁内实现（调用方必须已持锁）

    private static func loadLocked(_ sourceURL: String) -> [String: String] {
        var vars = UserDefaults.standard.dictionary(forKey: storageKey(sourceURL)) as? [String: String] ?? [:]
        vars = migrateSensitiveLocked(sourceURL, vars, storage: storageKey(sourceURL))
        // 合并 Keychain 里的密钥供调用方/JS 使用（落盘表里没有它们）。
        for name in sensitiveKeys {
            if let secret = keychainRead(sourceURL: sourceURL, name: name), !secret.isEmpty {
                vars[name] = secret
            }
        }
        return vars
    }

    private static func loadCacheLocked(_ sourceURL: String) -> [String: String] {
        var cache = UserDefaults.standard.dictionary(forKey: cacheStorageKey(sourceURL)) as? [String: String] ?? [:]
        cache = migrateSensitiveLocked(sourceURL, cache, storage: cacheStorageKey(sourceURL))
        for name in sensitiveKeys {
            if let secret = keychainRead(sourceURL: sourceURL, name: name), !secret.isEmpty,
               cache[name] == nil {
                cache[name] = secret
            }
        }
        return cache
    }

    /// 旧值迁移：UserDefaults 表里残留的密钥类键迁入 Keychain 后从表里删掉。
    /// Keychain 已有值时以 Keychain 为准、直接删旧明文；迁入失败保留旧值
    /// （宁可明文多留一轮，也不丢密钥），下次 load 再试。
    private static func migrateSensitiveLocked(
        _ sourceURL: String, _ table: [String: String], storage: String
    ) -> [String: String] {
        var table = table
        var changed = false
        for name in sensitiveKeys {
            guard let legacy = table[name] else { continue }
            if keychainRead(sourceURL: sourceURL, name: name) != nil {
                table.removeValue(forKey: name)
                changed = true
            } else if !legacy.isEmpty, keychainWrite(legacy, sourceURL: sourceURL, name: name) {
                table.removeValue(forKey: name)
                changed = true
            } else if legacy.isEmpty {
                table.removeValue(forKey: name)
                changed = true
            }
            // 写失败且旧值非空：保留在表里返回，调用方照常能用。
        }
        if changed {
            UserDefaults.standard.set(table, forKey: storage)
        }
        return table
    }

    /// 落盘 vars：密钥类键写 Keychain 并从 UserDefaults 表剔除；
    /// Keychain 写失败时该键暂留明文表兜底（不丢钥），下次 load 再迁。
    /// 表里缺失的密钥类键视为删除（整表覆盖语义），同步删 Keychain。
    private static func persistVarsLocked(_ sourceURL: String, _ vars: [String: String]) {
        var table = vars
        for name in sensitiveKeys {
            if let secret = table.removeValue(forKey: name) {
                if secret.isEmpty {
                    keychainDelete(sourceURL: sourceURL, name: name)
                } else if keychainRead(sourceURL: sourceURL, name: name) == secret {
                    // 值没变（整表回写带回来的旧钥）：不刷新 updatedAt，
                    // 否则任何 vars 更新都会把密钥过期时间无限顺延。
                } else if keychainWrite(secret, sourceURL: sourceURL, name: name) {
                    noteKeyWrittenLocked(sourceURL)
                } else {
                    table[name] = secret
                }
            } else {
                keychainDelete(sourceURL: sourceURL, name: name)
            }
        }
        UserDefaults.standard.set(table, forKey: storageKey(sourceURL))
    }

    /// 落盘 cache：同 persistVarsLocked，但 cache 里没有密钥类键时不删
    /// Keychain——cache 只是缓存，密钥本体在 vars/Keychain，删 cache
    /// 的 pyqdKey 不能连带删掉用户填的 key。
    private static func persistCacheLocked(_ sourceURL: String, _ cache: [String: String]) {
        var table = cache
        for name in sensitiveKeys {
            if let secret = table.removeValue(forKey: name), !secret.isEmpty {
                if !keychainWrite(secret, sourceURL: sourceURL, name: name) {
                    table[name] = secret
                }
            }
        }
        UserDefaults.standard.set(table, forKey: cacheStorageKey(sourceURL))
    }

    private static func noteKeyWrittenLocked(_ sourceURL: String) {
        var meta = loadKeyMetaLocked(sourceURL)
        meta["updatedAt"] = Date().timeIntervalSince1970
        UserDefaults.standard.set(meta, forKey: keyMetaKey(sourceURL))
    }

    private static func loadJSONTextLocked(_ storage: String) -> [String: String] {
        UserDefaults.standard.dictionary(forKey: storage) as? [String: String] ?? [:]
    }

    // MARK: - Keychain（自带 SecItem，不依赖 Session 的 Keychain 类型）

    private static let keychainService = "com.panghu.reader.sourceKey"

    private static func keychainAccount(sourceURL: String, name: String) -> String {
        "\(sourceURL)|\(name)"
    }

    private static func keychainRead(sourceURL: String, name: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount(sourceURL: sourceURL, name: name),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private static func keychainWrite(_ value: String, sourceURL: String, name: String) -> Bool {
        let account = keychainAccount(sourceURL: sourceURL, name: name)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            // 本机解锁后可用、不进 iCloud 钥匙串同步（书源密钥只属本机）。
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var insert = query
        for (key, attribute) in attributes { insert[key] = attribute }
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    private static func keychainDelete(sourceURL: String, name: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount(sourceURL: sourceURL, name: name),
        ]
        SecItemDelete(query as CFDictionary)
    }
}
