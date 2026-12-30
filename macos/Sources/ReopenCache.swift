import Foundation
import CryptoKit

/// Disposable, local to this user. Only the packed masks and the saved plot
/// cross launches. Never persist the workspace's raw FCS column snapshots.
struct ReopenCache {
    // Bump the directory version whenever preparation, gating or XY semantics change.
    static let standardRoot = FileManager.default.urls(for:.cachesDirectory, in:.userDomainMask)
        .first?.appendingPathComponent("org.cytorhytm.desktop/reopen-v1")
    private let root: URL
    private let workspace: URL
    private let prefix: String
    private let fm = FileManager.default
    private let maxPlot = 64 << 20
    private var plotURL: URL { root.appendingPathComponent(prefix + ".plot") }

    init?(_ projectURL: URL, workspace: URL, root: URL? = standardRoot) {
        guard let root else { return nil }
        self.root = root
        self.workspace = workspace
        prefix = SHA256.hash(data:Data(projectURL.standardizedFileURL.path.utf8))
            .map { String(format:"%02x",$0) }.joined()
    }

    // The engine checks the checksum and the dependency chain of every gate
    // after verifying the FCS. Both sides publish by rename, never in place.
    private func transferMasks(_ doc: Project, restoring: Bool) {
        let destination = restoring ? workspace : root
        try? fm.createDirectory(at:destination,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        for (i,sha) in doc.fingerprints.enumerated() {
            guard sha.utf8.count == 64, sha.allSatisfy(\.isHexDigit),
                  !doc.gatesFor(i).isEmpty || doc.exclusions?[sha] != nil else { continue }
            let local = workspace.appendingPathComponent(sha + ".masks")
            let cached = root.appendingPathComponent(prefix + "-" + sha + ".masks")
            let source = restoring ? cached : local, target = restoring ? local : cached
            guard let attributes = try? fm.attributesOfItem(atPath:source.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? Int, size <= 128 << 20 else { continue }
            if !restoring, let current = try? fm.attributesOfItem(atPath:target.path),
               let inode = attributes[.systemFileNumber] as? NSNumber,
               inode == current[.systemFileNumber] as? NSNumber,
               attributes[.systemNumber] as? NSNumber == current[.systemNumber] as? NSNumber { continue }
            let temp = destination.appendingPathComponent(UUID().uuidString + ".tmp")
            defer { try? fm.removeItem(at:temp) }
            do {
                do { try fm.linkItem(at:source,to:temp) }
                catch { try fm.copyItem(at:source,to:temp) }
                if rename(temp.path,target.path) == 0 && restoring {
                    try? fm.setAttributes([.modificationDate:Date()],ofItemAtPath:cached.path)
                }
            } catch { continue }
        }
    }

    // Every tube contributes to the shared viewport. Gate edits in other
    // tubes and display styles still do not affect this plane.
    private func plotKey(_ doc: Project) throws -> Data {
        var inputs = Project()
        inputs.fingerprints = doc.fingerprints
        inputs.selected = doc.selected
        inputs.mode = doc.mode
        inputs.tubeModes = doc.tubeModes
        if doc.mode == "auto" || doc.tubeModes != nil { inputs.paths = doc.paths }
        inputs.residual = doc.residual
        inputs.wspMatrices = doc.wspMatrices
        inputs.wspTime = doc.wspTime
        inputs.exclusions = doc.exclusions
        inputs.gates = doc.ancestry(doc.focus,doc.selected)
        for i in inputs.gates.indices { inputs.gates[i].freezeAxes(doc.scales) }
        inputs.focus = doc.focus
        inputs.x = doc.x; inputs.y = doc.y; inputs.scales = doc.scales
        inputs.fitGate = doc.fitGate; inputs.fullRange = doc.fullRange; inputs.ranges = doc.ranges
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(inputs)
    }

    private struct Plot: Codable {
        var frame: Frame
        let points: Data
    }
    private func checksum(_ doc: Project,_ bytes: Data) throws -> Data {
        var hash = SHA256()
        // Invalidate clipped XY and edge bins without evicting compatible masks.
        hash.update(data:Data("panel-axis-v4".utf8))
        hash.update(data:try plotKey(doc))
        hash.update(data:bytes)
        return Data(hash.finalize())
    }
    private func readPlot(_ doc: Project) -> Frame? {
        guard let info = try? fm.attributesOfItem(atPath:plotURL.path),
              info[.type] as? FileAttributeType == .typeRegular,
              let size = info[.size] as? Int, size > 32, size <= maxPlot,
              let data = try? Data(contentsOf:plotURL,options:.mappedIfSafe),
              (try? checksum(doc,data.dropFirst(32))) == data.prefix(32),
              let plot = try? PropertyListDecoder().decode(Plot.self,from:data.dropFirst(32)),
              plot.frame.axes.count == 2, plot.frame.histogram.count == 256,
              plot.frame.x == doc.x, plot.frame.y == doc.y, plot.frame.scales == doc.scales,
              plot.frame.pointToken == nil, (0...maxPlot/8).contains(plot.frame.count),
              plot.frame.count == plot.frame.pointCount, plot.points.count == 8 * plot.frame.count
        else { return nil }
        var frame = plot.frame
        frame.points = plot.points
        return frame
    }

    /// Called on the bridge queue. A hit still goes through the real engine
    /// for source validation, mask recovery and up-to-date sample summaries.
    func reopen(_ doc: Project, bridge: Bridge, token: Int) throws -> Frame {
        transferMasks(doc,restoring:true)
        if var frame = readPlot(doc) {
            frame.samples = try bridge.summaries(doc,token)
            if frame.samples[doc.selected].stats.first(where:{$0.id == doc.focus})?.count == frame.count {
                try? fm.setAttributes([.modificationDate:Date()],ofItemAtPath:plotURL.path)
                store(doc,frame:frame,writePlot:false)
                return frame
            }
        }
        let frame = try bridge.render(doc,token)
        store(frame.applying(to:doc),frame:frame)
        return frame
    }

    func store(_ doc: Project, frame: Frame, writePlot: Bool = true) {
        transferMasks(doc,restoring:false)
        defer { trim() }
        guard writePlot, !frame.needsAxisRefresh, frame.points.count < maxPlot, frame.x == doc.x, frame.y == doc.y,
              doc.fingerprints.indices.contains(doc.selected),
              frame.scales == doc.scales, frame.samples.map(\.sha) == doc.fingerprints else { return }
        var plot = Plot(frame:frame,points:frame.points)
        // The point token belongs to a live Python process only.
        plot.frame.samples = []; plot.frame.pointToken = nil
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let bytes = try? encoder.encode(plot), bytes.count + 32 <= maxPlot,
              var file = try? checksum(doc,bytes) else { return }
        file.append(bytes)
        try? file.write(to:plotURL,options:.atomic)
    }

    func trim(budget: Int = 5 << 30) {
        let keys: Set<URLResourceKey> = [.fileSizeKey,.contentModificationDateKey,.isRegularFileKey]
        guard let files = try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:Array(keys)) else { return }
        var entries = [(URL,Date,Int)](), total = 0
        for url in files where ["plot","masks"].contains(url.pathExtension) {
            guard let info = try? url.resourceValues(forKeys:keys), info.isRegularFile == true,
                  let size = info.fileSize, let date = info.contentModificationDate else { continue }
            entries.append((url,date,size)); total += size
        }
        guard total > budget else { return }
        for (url,_,size) in entries.sorted(by:{$0.1 < $1.1}) {
            if total <= budget { break }
            do { try fm.removeItem(at:url); total -= size } catch { continue }
        }
    }
}
