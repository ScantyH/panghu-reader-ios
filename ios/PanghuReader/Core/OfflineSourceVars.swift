import Foundation

/// 离线书源的变量（key、cookie、did 等）：WebView 源的 getVariable/cache 与规则源的 @get 共用。
enum OfflineSourceVars {
    static func storageKey(_ sourceURL: String) -> String {
        "offline.vars.\(sourceURL)"
    }

    static func load(_ sourceURL: String) -> [String: String] {
        UserDefaults.standard.dictionary(forKey: storageKey(sourceURL)) as? [String: String] ?? [:]
    }

    static func save(_ sourceURL: String, _ vars: [String: String]) {
        UserDefaults.standard.set(vars, forKey: storageKey(sourceURL))
    }

    static func key(for sourceURL: String) -> String {
        let vars = load(sourceURL)
        return (vars["密钥"] ?? vars["key"] ?? vars["pyqdKey"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func value(_ sourceURL: String, _ key: String) -> String {
        load(sourceURL)[key] ?? ""
    }
}
