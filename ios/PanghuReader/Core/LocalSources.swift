import Foundation

struct LocalSourceFile: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var kind: String        // "书源" / "订阅" / "备份"
    var count: Int
    var file: String
    var importedAt: Double
}

struct LocalSourceBackup: Codable {
    var file: LocalSourceFile
    var data: Data
}

/// 无后端模式下导入的书源 / 订阅文件：原样保存，连接服务器后可再导入。
@MainActor
final class LocalSourcesStore: ObservableObject {
    static let shared = LocalSourcesStore()

    @Published private(set) var files: [LocalSourceFile] = []

    private let folderName = "LocalSources"
    private var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(folderName, isDirectory: true)
    }
    private var indexFile: URL { root.appendingPathComponent("index.json") }

    private init() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexFile),
           let list = try? JSONDecoder().decode([LocalSourceFile].self, from: data) {
            files = list
        }
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(files) {
            try? data.write(to: indexFile, options: .atomic)
        }
    }

    func fileURL(for item: LocalSourceFile) -> URL {
        root.appendingPathComponent(item.file)
    }

    @discardableResult
    func importFile(url: URL) throws -> LocalSourceFile {
        let needsStop = url.startAccessingSecurityScopedResource()
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return try store(data: data, name: url.lastPathComponent)
    }

    func importRemote(urlString: String) async throws -> LocalSourceFile {
        let (data, name) = try await fetchRemoteData(urlString: urlString)
        return try store(data: data, name: name)
    }

    /// 下载订阅文件但不落盘，供导入预检使用。
    func fetchRemoteData(urlString: String) async throws -> (Data, String) {
        var text = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else {
            throw LocalLibraryError.message("订阅地址不合法")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, _) = try await SourceHTTP.fetch(request, cacheTTL: 0)
        return (data, url.lastPathComponent.isEmpty ? "订阅.json" : url.lastPathComponent)
    }

    /// 从粘贴的 JSON 文本导入，绕过 iCloud 文件选择器置灰的问题。
    func importText(_ text: String, name: String = "粘贴的书源.json") throws -> LocalSourceFile {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalLibraryError.message("粘贴内容为空")
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw LocalLibraryError.message("文本编码不支持")
        }
        return try store(data: data, name: name)
    }

    /// 导入预检后，只保存用户勾选的书源对象。
    func importObjects(_ items: [Any], name: String = "导入的书源.json") throws -> LocalSourceFile {
        guard !items.isEmpty else {
            throw LocalLibraryError.message("没有选择书源")
        }
        let data = try JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys])
        return try store(data: data, name: name)
    }

    private func store(data: Data, name: String) throws -> LocalSourceFile {
        guard let normalized = SourceImportSupport.normalized(data),
              let json = try? JSONSerialization.jsonObject(with: normalized) else {
            throw LocalLibraryError.message("不是有效的 JSON 文件")
        }
        let objects = SourceImportSupport.objects(json)
        guard !objects.isEmpty else {
            throw LocalLibraryError.message("文件里没有可导入的书源")
        }
        let count = objects.count
        let kind = "书源"
        let fileName = UUID().uuidString + ".json"
        let arrayData = try JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted, .sortedKeys])
        try arrayData.write(to: root.appendingPathComponent(fileName), options: .atomic)
        let item = LocalSourceFile(
            id: UUID().uuidString,
            name: name,
            kind: kind,
            count: count,
            file: fileName,
            importedAt: Date().timeIntervalSince1970
        )
        files.insert(item, at: 0)
        saveIndex()
        return item
    }

    /// 把若干批次合并进目标批次（按 bookSourceUrl 去重），再删掉来源批次。
    func merge(_ items: [LocalSourceFile], into target: LocalSourceFile) {
        var merged: [[String: Any]] = []
        var seen = Set<String>()
        for item in [target] + items where item.id != target.id {
            guard let data = try? Data(contentsOf: fileURL(for: item)),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            for object in SourceImportSupport.objects(json) {
                guard let dict = object as? [String: Any] else { continue }
                let url = (dict["bookSourceUrl"] as? String) ?? UUID().uuidString
                if seen.contains(url) { continue }
                seen.insert(url)
                merged.append(dict)
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: fileURL(for: target), options: .atomic)
        for item in items where item.id != target.id {
            try? FileManager.default.removeItem(at: fileURL(for: item))
            files.removeAll { $0.id == item.id }
        }
        if let index = files.firstIndex(where: { $0.id == target.id }) {
            files[index].count = merged.count
        }
        saveIndex()
    }
    func delete(_ item: LocalSourceFile) {
        try? FileManager.default.removeItem(at: fileURL(for: item))
        files.removeAll { $0.id == item.id }
        saveIndex()
    }

    /// 修改单本书源所在 JSON 文件；group 为 nil 时只删除。
    private func mutateSource(url: String, group: String?) throws -> Bool {
        for index in files.indices {
            let target = fileURL(for: files[index])
            guard let data = try? Data(contentsOf: target),
                  let object = try? JSONSerialization.jsonObject(with: data) else { continue }
            var list: [Any]
            if let array = object as? [Any] {
                list = array
            } else if let dict = object as? [String: Any],
                      let array = (dict["sources"] ?? dict["subscriptions"]) as? [Any] {
                list = array
            } else if object is [String: Any] {
                list = [object]
            } else {
                continue
            }
            guard let position = list.firstIndex(where: {
                guard let dict = $0 as? [String: Any] else { return false }
                return Self.string(dict["bookSourceUrl"]) == url
            }) else { continue }

            if let group {
                guard var dict = list[position] as? [String: Any] else { continue }
                dict["bookSourceGroup"] = group
                list[position] = dict
            } else {
                list.remove(at: position)
            }

            if list.isEmpty {
                try? FileManager.default.removeItem(at: target)
                files.remove(at: index)
            } else {
                let newData = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys])
                try newData.write(to: target, options: .atomic)
                files[index].count = list.count
            }
            saveIndex()
            return true
        }
        return false
    }

    /// 用编辑后的 JSON 覆盖单本书源；不允许改 bookSourceUrl。
    func updateSourceJSON(url: String, json: String) throws {
        guard let data = json.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalLibraryError.message("不是有效的书源 JSON 对象")
        }
        guard Self.string(object["bookSourceUrl"]) == url else {
            throw LocalLibraryError.message("bookSourceUrl 不能修改；如要换地址请删除后重新导入")
        }
        for index in files.indices {
            let target = fileURL(for: files[index])
            guard let fileData = try? Data(contentsOf: target),
                  let root = try? JSONSerialization.jsonObject(with: fileData) else { continue }
            var list: [Any]
            if let array = root as? [Any] {
                list = array
            } else if let dict = root as? [String: Any],
                      let array = (dict["sources"] ?? dict["subscriptions"]) as? [Any] {
                list = array
            } else if root is [String: Any] {
                list = [root]
            } else {
                continue
            }
            guard let position = list.firstIndex(where: {
                guard let dict = $0 as? [String: Any] else { return false }
                return Self.string(dict["bookSourceUrl"]) == url
            }) else { continue }
            list[position] = object
            let newData = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys])
            try newData.write(to: target, options: .atomic)
            files[index].count = list.count
            saveIndex()
            return
        }
        throw LocalLibraryError.message("没有找到这个书源")
    }

    func renameFile(id: String, to newName: String) {
        let value = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let index = files.firstIndex(where: { $0.id == id }) else { return }
        files[index].name = value
        saveIndex()
    }

    func renameSource(url: String, to newName: String) throws {
        let value = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        for index in files.indices {
            let target = fileURL(for: files[index])
            guard let data = try? Data(contentsOf: target),
                  let root = try? JSONSerialization.jsonObject(with: data) else { continue }
            var list: [Any]
            if let array = root as? [Any] {
                list = array
            } else if let dict = root as? [String: Any],
                      let array = (dict["sources"] ?? dict["subscriptions"]) as? [Any] {
                list = array
            } else if root is [String: Any] {
                list = [root]
            } else {
                continue
            }
            guard let position = list.firstIndex(where: {
                guard let dict = $0 as? [String: Any] else { return false }
                return Self.string(dict["bookSourceUrl"]) == url
            }) else { continue }
            guard var dict = list[position] as? [String: Any] else { continue }
            dict["bookSourceName"] = value
            list[position] = dict
            let newData = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys])
            try newData.write(to: target, options: .atomic)
            return
        }
        throw LocalLibraryError.message("没有找到这个书源")
    }

    func deleteSource(url: String) throws {
        guard try mutateSource(url: url, group: nil) else {
            throw LocalLibraryError.message("没有找到这个书源")
        }
    }

    func moveSource(url: String, to group: String) throws {
        guard try mutateSource(url: url, group: group) else {
            throw LocalLibraryError.message("没有找到这个书源")
        }
    }

    private static func string(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    func backup() -> [LocalSourceBackup] {
        files.compactMap { item in
            guard let data = try? Data(contentsOf: fileURL(for: item)) else { return nil }
            return LocalSourceBackup(file: item, data: data)
        }
    }

    func restore(_ backups: [LocalSourceBackup]) {
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in urls where url.lastPathComponent != "index.json" {
                try? FileManager.default.removeItem(at: url)
            }
        }
        var restored: [LocalSourceFile] = []
        for backup in backups {
            let target = root.appendingPathComponent(backup.file.file)
            do {
                try backup.data.write(to: target, options: .atomic)
                restored.append(backup.file)
            } catch {
                continue
            }
        }
        files = restored
        saveIndex()
    }
}
