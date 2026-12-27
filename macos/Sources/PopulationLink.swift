import Foundation
import CoreGraphics

struct PopulationFilter: Equatable {
    var x, y, marker: String
    var tube: Int?
    var groups = Set<Int>()
    var gate: String?
    private(set) var anchor:Int?

    mutating func selectGroups(_ selection:Set<Int>) {
        groups = selection
        anchor = nil
    }
    mutating func select(_ group:Int, order:[Int], shift:Bool, command:Bool = false, marker:String? = nil) {
        if let marker {self.marker = marker}
        if shift, let anchor, let a = order.firstIndex(of:anchor), let b = order.firstIndex(of:group) {
            let range = order[min(a,b)...max(a,b)]
            groups = command ? groups.union(range) : Set(range)
            return
        }
        anchor = group
        if marker != nil && !command {
            if !groups.contains(group) {groups = [group]}
        } else if !groups.insert(group).inserted {groups.remove(group)}
    }
}

// All counts and original channels use the full parent. Only the UMAP image is sampled.
struct PopulationLink {
    let id: UUID, filter: PopulationFilter
    let heatmap:PhenotypeHeatmap
    let source: Data
    let scatter, embedding: CGImage?
    let counts, hits, comparable, preview: [Int]
    let totalReference, mapped, highlighted: Int
    let parentHistogram, histogram: [Int]

    static func make(_ doc: Project, filter f: PopulationFilter, previous: PopulationLink?,
                     bridge: Bridge, token: Int) throws -> Self {
        guard let run = doc.cluster, let data = run.result.assignments else { throw Failure("Missing cluster data") }
        let heatmap:PhenotypeHeatmap
        if let previous, previous.id == run.id {heatmap = previous.heatmap}
        else {
            let summary = try bridge.markerSummary(doc,run:run,token:token)
            heatmap = PhenotypeHeatmap(medians:summary.medians,percentiles:summary.percentiles)
        }
        var plane = doc
        plane.x = f.x; plane.y = f.y; plane.focus = f.gate ?? "All"
        plane.selected = run.options.indices[0]
        let source: Data
        if run.residual != doc.residual {
            source = Data()
        } else if let p = previous, p.id == run.id, p.filter.x == f.x, p.filter.y == f.y,
                  p.filter.gate == f.gate, p.filter.marker == f.marker {
            source = p.source
        } else {
            var keys = Data(count:data.count/12*8)
            data.withUnsafeBytes { raw in
                let ids = raw.bindMemory(to:UInt32.self)
                keys.withUnsafeMutableBytes { buffer in
                    let pairs = buffer.bindMemory(to:UInt32.self)
                    for j in 0..<(data.count/12) {
                        pairs[2*j] = ids[3*j]; pairs[2*j+1] = ids[3*j+1]
                    }
                }
            }
            source = try bridge.linkRows(plane,keys,f.marker,token)
        }
        let ref = doc.clusterReference
        let saved = doc.clusterRuns?.first{$0.id == ref?.run}
        let reference = saved?.result.assignments ?? Data()
        let colors = (1...run.options.k).map(LinkedMap.clusterColor)
        let side = LinkedMap.size
        var pixels = Array(repeating:UInt32(0xffffff),count:side*side)
        var counts = Array(repeating:0,count:colors.count), hits = counts, comparable = counts, preview = counts
        var background = Array(repeating:0,count:64), bins = background
        var totalReference = 0, mapped = 0, highlighted = 0
        data.withUnsafeBytes { raw in
            let a = raw.bindMemory(to:UInt32.self)
            source.withUnsafeBytes { values in
                let v = values.bindMemory(to:Float.self)
                reference.withUnsafeBytes { buffer in
                    let b = buffer.bindMemory(to:UInt32.self)
                    var r = 0
                    // Sorted sample/row keys. Compare only events observed in both runs.
                    for i in 0..<(a.count/3) {
                        let tube = a[3*i], row = a[3*i+1], g = Int(a[3*i+2])
                        if let only = f.tube, Int(tube) != only {continue}
                        counts[g] += 1
                        if f.gate != nil && !v.isEmpty {
                            comparable[g] += 1
                            if v[4*i+3] == 1 {hits[g] += 1; totalReference += 1}
                        } else if let ref {
                            while r < b.count && (b[r] < tube || (b[r] == tube && b[r+1] < row)) {r += 3}
                            if r < b.count && b[r] == tube && b[r+1] == row {
                                comparable[g] += 1
                                if ref.groups.contains(Int(b[r+2])) {hits[g] += 1; totalReference += 1}
                            }
                        }
                        if !v.isEmpty {
                            let bin = min(63,max(0,Int(v[4*i+2]*64)))
                            background[bin] += 1
                            if f.groups.contains(g) { bins[bin] += 1 }
                        }
                    }
                }
                if !v.isEmpty {
                    for i in LinkedMap.drawOrder(a.count/3) {
                        if let only = f.tube, Int(a[3*i]) != only {continue}
                        let g = Int(a[3*i+2]), p = SIMD2(v[4*i],v[4*i+1])
                        let dim = !f.groups.isEmpty && !f.groups.contains(g)
                        LinkedMap.dot(&pixels,p,dim ? 0xdce2e4 : colors[g],dim)
                    }
                }
            }
        }
        let scatter = source.isEmpty ? nil : try LinkedMap.bitmap(pixels)
        var embedding: CGImage?
        if let index = doc.embeddingIndex, let map = doc.embeddings?[index], map.current(doc), run.residual == doc.residual {
            let groups = try LinkedMap.currentLabels(map,doc,bridge:bridge,token:token)
            let coords = try LinkedMap.normalize(map,zoomed:false)
            pixels = Array(repeating:0xffffff,count:side*side)
            map.keys.withUnsafeBytes { raw in
                let ids = raw.bindMemory(to:UInt32.self)
                for i in LinkedMap.drawOrder(groups.count) where groups[i] > 0 {
                    if let only = f.tube, Int(ids[2*i]) != only {continue}
                    let g = groups[i]-1, dim = !f.groups.isEmpty && !f.groups.contains(g)
                    mapped += 1
                    preview[g] += 1
                    if f.groups.contains(g) { highlighted += 1 }
                    LinkedMap.dot(&pixels,coords[i],dim ? 0xdce2e4 : colors[g],dim)
                }
            }
            if mapped > 0 { embedding = try LinkedMap.bitmap(pixels) }
        }
        return Self(id:run.id,filter:f,heatmap:heatmap,source:source,scatter:scatter,embedding:embedding,
                    counts:counts,hits:hits,comparable:comparable,preview:preview,totalReference:totalReference,
                    mapped:mapped,highlighted:highlighted,parentHistogram:background,histogram:bins)
    }
}

extension ClusterRun {
    func membership(_ name:String, groups:Set<Int>, doc:Project, frame:Frame) throws -> Gate {
        guard current(doc), !groups.isEmpty, let data = result.assignments else { throw Failure("Invalid selection") }
        var members = [String:Data]()
        try data.withUnsafeBytes { raw in
            let labels = raw.bindMemory(to:UInt32.self)
            var pos = 0
            for row in result.rows {
                let count = frame.samples[row.index].acquired ?? frame.samples[row.index].stats.first(where:{$0.id == "All"})?.count ?? 0
                var bits = Data(count:(count+7)/8)
                for _ in 0..<row.count {
                    let event = Int(labels[pos+1])
                    guard event < count else { throw Failure("Invalid source event") }
                    if groups.contains(Int(labels[pos+2])) { bits[event/8] |= 1 << (event%8) }
                    pos += 3
                }
                members[doc.fingerprints[row.index]] = bits
            }
        }
        let origin = id.uuidString + "/" + groups.sorted().map(options.group).joined(separator:",")
        return Gate(id:name,parent:options.parent,kind:"membership",x:doc.x,y:doc.y,members:members,origin:origin)
    }
}
