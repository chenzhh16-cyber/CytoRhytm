import Foundation
import CryptoKit

/// Immutable, content-addressed analysis data. This directory has no eviction
/// policy. A different project, a previous save or a backup can share any blob.
struct ResultStore {
    let root: URL
    private let fm = FileManager.default

    static func local(for project: URL) -> Self {
        #if MAPTEST || UITEST || BRIDGETEST
        return Self(root:project.deletingLastPathComponent().appendingPathComponent(".test-local-results"))
        #else
        return Self(root:URL.applicationSupportDirectory.appendingPathComponent("org.cytorhytm.desktop/Results-v1"))
        #endif
    }

    struct Reference: Codable, Hashable {
        let sha256: String
        let bytes: Int
        init(_ data: Data) {
            sha256 = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
            bytes = data.count
        }
        var valid: Bool {
            bytes >= 0 && sha256.utf8.count == 64 && sha256.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
    }

    struct Unavailable: LocalizedError {
        var errorDescription: String? { "本地结果缺失或损坏。请从迁移包的 Results 文件夹恢复。" }
    }

    private func file(_ ref: Reference) -> URL {
        root.appendingPathComponent(ref.sha256 + ".bin")
    }

    func read(_ ref: Reference) -> Data? {
        guard ref.valid else { return nil }
        let url = file(ref)
        guard let attributes = try? fm.attributesOfItem(atPath:url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.size] as? Int == ref.bytes,
              let data = try? Data(contentsOf:url,options:.mappedIfSafe),
              Reference(data) == ref else { return nil }
        return data
    }

    // The caller has already hashed these bytes. Publish the project last so
    // a failed write cannot invalidate the preceding saved version.
    fileprivate func put(_ data: Data, as ref: Reference) throws {
        if read(ref) != nil { return }
        try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try data.write(to:file(ref),options:.atomic)
    }
}

extension Project {
    private struct Header: Decodable { let schema: Int; var portable: Bool? }
    private struct Manifest: Codable {
        let schema: Int
        let portable: Bool
        let project: Project
    }
    struct Opened {
        var project: Project
        let portable: Bool
        let incomplete: Bool
    }

    static func open(_ url: URL, store: ResultStore? = nil) throws -> Project {
        try loadProject(url,store:store).project
    }

    static func loadProject(_ url: URL, store: ResultStore? = nil, recovery: URL? = nil,
                            allowIncomplete: Bool = false) throws -> Opened {
        ResultStore.transaction.lock(); defer { ResultStore.transaction.unlock() }
        let bytes = try Data(contentsOf:url,options:.mappedIfSafe)
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self,from:bytes)
        guard header.schema == 8 else {
            let project = try validated(decoder.decode(Project.self,from:bytes))
            return Opened(project:project,portable:false,incomplete:false)
        }
        let local = store ?? ResultStore.local(for:url)
        let portable = header.portable == true
        let source = recovery ?? (portable ? url.deletingLastPathComponent().appendingPathComponent("Results") : nil)
        let backup = source.map { ResultStore(root:$0) }
        var referenced = Set<String>()
        var loaded = [ResultStore.Reference:Data]()
        var imports = Set<ResultStore.Reference>()
        var missingMaps = Set<Int>(), missingRuns = Set<Int>(), missingGates = false
        decoder.dataDecodingStrategy = .custom { input in
            let ref = try ResultStore.Reference(from:input)
            guard ref.valid else { throw Failure("Invalid result reference") }
            referenced.insert(ref.sha256)
            if let data = loaded[ref] { return data }
            if let data = local.read(ref) {
                loaded[ref] = data
                return data
            }
            if let data = backup?.read(ref) {
                loaded[ref] = data
                imports.insert(ref)
                return data
            }
            guard allowIncomplete else { throw ResultStore.Unavailable() }
            // Missing byte arrays are never used as empty selections. Discard
            // the entire affected run or gate before validating the copy.
            let path = input.codingPath.dropFirst()
            switch path.first?.stringValue {
            case "embeddings":
                guard let i = path.dropFirst().first?.intValue else { throw ResultStore.Unavailable() }
                missingMaps.insert(i)
            case "clusterRuns":
                guard let i = path.dropFirst().first?.intValue else { throw ResultStore.Unavailable() }
                missingRuns.insert(i)
            case "gates", "tubeGates": missingGates = true
            default: throw ResultStore.Unavailable()
            }
            return Data()
        }
        var doc = try decoder.decode(Manifest.self,from:bytes).project
        let incomplete = missingGates || !missingMaps.isEmpty || !missingRuns.isEmpty
        if incomplete {
            for i in missingMaps.sorted(by:>) { doc.embeddings?.remove(at:i) }
            for i in missingRuns.sorted(by:>) { doc.clusterRuns?.remove(at:i) }
            if doc.embeddings?.contains(where:{$0.id == doc.selectedEmbedding}) != true { doc.selectedEmbedding = nil }
            if doc.clusterRuns?.contains(where:{$0.id == doc.selectedCluster}) != true { doc.selectedCluster = nil }
            if doc.clusterRuns?.contains(where:{$0.id == doc.clusterReference?.run}) != true { doc.clusterReference = nil }
            if missingGates {
                func available(_ tree: [Gate]) -> [Gate] {
                    var removed = Set<String>()
                    return tree.filter { gate in
                        if removed.contains(gate.parent) || gate.members?.values.contains(where:{$0.isEmpty}) == true {
                            removed.insert(gate.id)
                            return false
                        }
                        return true
                    }
                }
                doc.gates = available(doc.gates)
                doc.tubeGates = doc.tubeGates?.mapValues { strategy in
                    var kept = strategy
                    kept.gates = available(strategy.gates)
                    return kept
                }
            }
        }
        doc = try validated(doc)
        if incomplete { doc.restoreFocus() }
        for ref in imports {
            if let data = loaded[ref] { try local.put(data,as:ref) }
        }
        if !portable {
            try? local.remember(url,ids:referenced,maps:doc.embeddings?.count ?? 0,clusters:doc.clusterRuns?.count ?? 0)
        }
        return Opened(project:doc,portable:portable,incomplete:incomplete)
    }

    func save(_ url: URL, store: ResultStore? = nil) throws {
        ResultStore.transaction.lock(); defer { ResultStore.transaction.unlock() }
        try writeProject(url,to:store ?? ResultStore.local(for:url),portable:false)
    }

    private func writeProject(_ url: URL, to store: ResultStore, portable: Bool) throws {
        guard url.pathExtension.lowercased() == "cytorhytm", !paths.contains(url.path) else {
            throw Failure("请保存为 .cytorhytm 项目文件")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        // Only document persistence uses references. Worker requests and older
        // self-contained files continue to use their existing JSON encoding.
        var written = Set<ResultStore.Reference>()
        encoder.dataEncodingStrategy = .custom { data, output in
            let ref = ResultStore.Reference(data)
            if written.insert(ref).inserted { try store.put(data,as:ref) }
            try ref.encode(to:output)
        }
        let manifest = try encoder.encode(Manifest(schema:8,portable:portable,project:self))
        // Keep result-free documents readable by earlier versions.
        let file = written.isEmpty && !portable ? try encoder.encode(self) : manifest
        try file.write(to:url,options:.atomic)
        if !portable {
            try? store.remember(url,ids:Set(written.map(\.sha256)),maps:embeddings?.count ?? 0,clusters:clusterRuns?.count ?? 0)
        }
    }

    /// Export a new, self-contained set of derived results, never the raw tubes.
    func package(in parent: URL, name: String) throws -> URL {
        let fm = FileManager.default
        let tag = UUID().uuidString
        let staging = parent.appendingPathComponent(".cytorhytm-" + tag)
        let target = parent.appendingPathComponent(name + "-" + tag.prefix(8))
        try fm.createDirectory(at:staging,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        do {
            let store = ResultStore(root:staging.appendingPathComponent("Results"))
            try writeProject(staging.appendingPathComponent("Project.cytorhytm"),to:store,portable:true)
            try fm.moveItem(at:staging,to:target)
            return target
        } catch {
            try? fm.removeItem(at:staging)
            throw error
        }
    }
}
