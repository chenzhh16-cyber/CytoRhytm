import Foundation
import CryptoKit

/// Record only locations and content identifiers. No sample data or gate trees.
extension ResultStore {
    struct Record: Codable {
        let path: String
        let ids: Set<String>
        let maps, clusters: Int
        let bookmark: Data?
    }

    private var catalog: URL { root.appendingPathComponent(".projects") }
    static let transaction = NSRecursiveLock()

    func remember(_ url: URL, ids: Set<String>, maps: Int, clusters: Int) throws {
        let path = url.standardizedFileURL.path
        let key = SHA256.hash(data:Data(path.utf8)).map { String(format:"%02x",$0) }.joined()
        let file = catalog.appendingPathComponent(key + ".json")
        let fm = FileManager.default
        guard !ids.isEmpty || fm.fileExists(atPath:file.path) else { return }
        let record = Record(path:path,ids:ids,maps:maps,clusters:clusters,
                            bookmark:try? url.bookmarkData(options:.minimalBookmark))
        try fm.createDirectory(at:catalog,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(record).write(to:file,options:.atomic)
    }

    /// Explicitly register an older or moved project without opening FCS files.
    func register(_ url: URL) throws {
        Self.transaction.lock(); defer { Self.transaction.unlock() }
        let bytes = try Data(contentsOf:url,options:.mappedIfSafe)
        guard url.pathExtension.lowercased() == "cytorhytm",
              let object = try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              object["schema"] as? Int == 8, object["portable"] as? Bool == false,
              let doc = object["project"] as? [String:Any], doc["paths"] is [String] else {
            throw InventoryError.notLocal
        }
        var ids = Set<String>()
        func visit(_ value: Any) {
            if let dict = value as? [String:Any] {
                if let hash = dict["sha256"] as? String, dict["bytes"] is Int { ids.insert(hash) }
                else { dict.values.forEach(visit) }
            } else if let items = value as? [Any] { items.forEach(visit) }
        }
        visit(doc)
        guard !ids.isEmpty else { throw InventoryError.notLocal }
        try remember(url,ids:ids,maps:(doc["embeddings"] as? [Any])?.count ?? 0,
                     clusters:(doc["clusterRuns"] as? [Any])?.count ?? 0)
    }

    enum InventoryError: Error { case notLocal, changed, invalidFolder }

    private func files(in folder: URL) throws -> [URL] {
        let fm = FileManager.default
        do {
            let attrs = try fm.attributesOfItem(atPath:folder.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory else {throw InventoryError.invalidFolder}
            return try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.isRegularFileKey,.fileSizeKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    private func locate(_ record: Record) -> (URL,Bool) {
        let original = URL(fileURLWithPath:record.path)
        // Access denied or a transient I/O failure does not establish absence.
        do {
            _ = try FileManager.default.attributesOfItem(atPath:original.path)
            return (original,true)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            var stale = false
            if let bookmark = record.bookmark,
               let moved = try? URL(resolvingBookmarkData:bookmark,options:[.withoutUI,.withoutMounting],
                                    relativeTo:nil,bookmarkDataIsStale:&stale),
               !moved.pathComponents.contains(".Trash"), !moved.pathComponents.contains(".Trashes"),
               FileManager.default.fileExists(atPath:moved.path) { return (moved,true) }
            return (original,false)
        } catch { return (original,true) }
    }

    func inventory(active: Set<String>, cacheRoot: URL?) throws -> DataInventory {
        Self.transaction.lock(); defer { Self.transaction.unlock() }
        var result = DataInventory()
        let fm = FileManager.default
        for file in try files(in:root) where file.pathExtension == "bin" {
            let id = file.deletingPathExtension().lastPathComponent
            guard id.utf8.count == 64, id.allSatisfy({ $0.isHexDigit }),
                  file.lastPathComponent == id + ".bin",
                  let attrs = try? fm.attributesOfItem(atPath:file.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? Int else { continue }
            result.sizes[id] = size
        }
        var untracked = Set(result.sizes.keys)
        result.protected = active.intersection(untracked)
        for file in try files(in:catalog) where file.pathExtension == "json" {
            let entry = try JSONDecoder().decode(Record.self,from:Data(contentsOf:file))
            let ids = entry.ids.intersection(result.sizes.keys)
            guard !ids.isEmpty else {continue}
            let (url,found) = locate(entry)
            untracked.subtract(ids)
            if found { result.protected.formUnion(ids) }
            result.rows.append(.init(id:file.lastPathComponent,url:url,ids:ids,found:found,
                                     maps:entry.maps,clusters:entry.clusters))
        }
        result.rows.sort { a,b in
            if a.found != b.found { return !a.found }
            return a.url!.path.localizedStandardCompare(b.url!.path) == .orderedAscending
        }
        if !untracked.isEmpty {
            result.rows.append(.init(id:"untracked",url:nil,ids:untracked,found:false,maps:0,clusters:0))
        }
        if let cacheRoot {
            for file in try files(in:cacheRoot) where ["plot","masks"].contains(file.pathExtension) {
                let attrs = try? fm.attributesOfItem(atPath:file.path)
                if attrs?[.type] as? FileAttributeType == .typeRegular, let size = attrs?[.size] as? Int {
                    result.cache[file] = size
                }
            }
        }
        return result
    }

    /// Recheck after the confirmation dialog. Never broaden a confirmed selection.
    func moveResults(_ expected: Set<String>, selected: Set<String>, active: Set<String>,
                     move: (URL) throws -> Void = { try FileManager.default.trashItem(at:$0,resultingItemURL:nil) }) throws {
        Self.transaction.lock(); defer { Self.transaction.unlock() }
        let current = try inventory(active:active,cacheRoot:nil)
        guard !expected.isEmpty, current.removable(selected) == expected else { throw InventoryError.changed }
        for id in expected.sorted() {
            try move(root.appendingPathComponent(id + ".bin"))
        }
    }
}

struct DataInventory {
    struct Row: Identifiable {
        let id: String
        let url: URL?
        let ids: Set<String>
        let found: Bool
        let maps, clusters: Int
    }
    var rows = [Row]()
    var sizes = [String:Int]()
    var protected = Set<String>()
    var cache = [URL:Int]()
    var cacheBytes: Int { cache.values.reduce(0,+) }
    var resultBytes: Int { sizes.values.reduce(0,+) }
    func bytes(_ ids: Set<String>) -> Int { ids.reduce(0) { $0 + (sizes[$1] ?? 0) } }
    func removable(_ selected: Set<String>) -> Set<String> {
        var available = Set<String>(), excluded = protected
        for row in rows {
            if selected.contains(row.id) && !row.found { available.formUnion(row.ids) }
            else { excluded.formUnion(row.ids) }
        }
        return available.subtracting(excluded)
    }
}

extension Project {
    /// Includes unsaved results and frozen membership gates in the current document.
    func activeResultIDs() throws -> Set<String> {
        var ids = Set<String>()
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { bytes, output in
            let ref = ResultStore.Reference(bytes)
            ids.insert(ref.sha256)
            try ref.encode(to:output)
        }
        _ = try encoder.encode(self)
        return ids
    }
}
