import Foundation

/// `.cay` 书源的落盘与索引（非隔离，供主界面导入链路与 CaySourceStore 共用）。
/// 位置：Application Support/CaySources/<id>.cay（原始字节），索引存 UserDefaults。
enum CaySourceFiles {

    static let indexKey = "cay.sources.index"
    static let contextPrefix = "cay.context."

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("CaySources", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func fileURL(for id: String) -> URL {
        let safe = id.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return directory.appendingPathComponent(safe + ".cay")
    }

    /// 快速判定：JSON 顶层（或数组首项）带 `cay` 字段即视为 Cay Source v1。
    static func looksLikeCay(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return false
        }
        if let dict = object as? [String: Any] { return dict["cay"] != nil }
        if let array = object as? [Any], let first = array.first as? [String: Any] {
            return first["cay"] != nil
        }
        if let wrapper = object as? [String: Any], let list = wrapper["sources"] as? [Any],
           let first = list.first as? [String: Any] {
            return first["cay"] != nil
        }
        return false
    }

    static func looksLikeCayText(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8) else { return false }
        return looksLikeCay(data)
    }

    /// 导入：同 ID 覆盖定义并保留启用状态；原文件字节整体落盘（未知字段不丢）。
    @discardableResult
    static func importData(_ data: Data) throws -> [CayBookSource] {
        let decoded = try CayBookSource.decodeList(data: data)
        let defaults = UserDefaults.standard
        var index = defaults.stringArray(forKey: indexKey) ?? []
        for source in decoded {
            let existing = index.firstIndex(of: source.id)
            if existing == nil { index.append(source.id) }
            try? data.write(to: fileURL(for: source.id), options: .atomic)
        }
        defaults.set(index, forKey: indexKey)
        return decoded
    }

    static func loadAll() -> [CayBookSource] {
        let index = UserDefaults.standard.stringArray(forKey: indexKey) ?? []
        var loaded: [CayBookSource] = []
        for id in index {
            guard let data = try? Data(contentsOf: fileURL(for: id)),
                  let list = try? CayBookSource.decodeList(data: data),
                  let first = list.first else { continue }
            loaded.append(first)
        }
        return loaded
    }

    static func remove(id: String) {
        var index = UserDefaults.standard.stringArray(forKey: indexKey) ?? []
        index.removeAll { $0 == id }
        UserDefaults.standard.set(index, forKey: indexKey)
        try? FileManager.default.removeItem(at: fileURL(for: id))
        UserDefaults.standard.removeObject(forKey: contextPrefix + id)
    }

    static func setEnabled(_ enabled: Bool, id: String) {
        guard let data = try? Data(contentsOf: fileURL(for: id)),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        object["enabled"] = enabled
        if let updated = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]) {
            try? updated.write(to: fileURL(for: id), options: .atomic)
        }
    }

    static func source(id: String) -> CayBookSource? {
        loadAll().first { $0.id == id }
    }

    // MARK: - 登录值 / 选项 / 密钥（与 CaySourceEngine 的 UserDefaults 键一致）

    static func context(for sourceId: String) -> [String: Any] {
        (UserDefaults.standard.dictionary(forKey: contextPrefix + sourceId)) ?? [:]
    }

    static func loginValues(for sourceId: String) -> [String: String] {
        (context(for: sourceId)["login"] as? [String: String]) ?? [:]
    }

    static func setLoginValue(_ value: String, key: String, sourceId: String) {
        var values = context(for: sourceId)
        var login = (values["login"] as? [String: String]) ?? [:]
        login[key] = value
        values["login"] = login
        UserDefaults.standard.set(values, forKey: contextPrefix + sourceId)
    }

    static func setLoginValues(_ values: [String: String], sourceId: String) {
        var stored = context(for: sourceId)
        var login = (stored["login"] as? [String: String]) ?? [:]
        for (key, value) in values { login[key] = value }
        stored["login"] = login
        UserDefaults.standard.set(stored, forKey: contextPrefix + sourceId)
    }

    static func setOptionValue(_ value: String, key: String, sourceId: String) {
        var stored = context(for: sourceId)
        var options = (stored["options"] as? [String: String]) ?? [:]
        options[key] = value
        stored["options"] = options
        UserDefaults.standard.set(stored, forKey: contextPrefix + sourceId)
    }
}
