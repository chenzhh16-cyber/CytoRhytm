import Foundation
import CoreGraphics

struct PopulationFilter: Equatable {
    var x, y, marker: String
    var tube: Int?
    var sampleGroup: String?
    var bySampleGroup = false
    var groups = Set<Int>()
    var gate: String?
    var extent: MapExtent = .automatic
    private(set) var anchor:Int?

    func includes(_ i:Int, names:[String]) -> Bool {
        if let tube {return tube == i}
        return sampleGroup == nil || names[i] == sampleGroup
    }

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
        if !command {groups = [group]}
        else if !groups.insert(group).inserted {groups.remove(group)}
    }
}

// All counts and original channels use the full parent. Only the UMAP image is sampled.
struct PopulationLink {
    let id: UUID
    private(set) var filter: PopulationFilter
    let heatmap:PhenotypeHeatmap
    let source: Data
    // A run ID fixes the assignments, but a live comparison gate and the
    // preparation metadata can change independently of a cluster run.
    private struct RowInputs:Equatable {
        let paths,fingerprints:[String]
        let mode:String
        let residual:Adjustment?
        let matrices:[String:Adjustment]?
        let tubeModes:[String:String]?
        let time:[String:WSPTimeAxis]?
        let exclusions:[String:AcquisitionFilter]?
        let gates:[[Gate]]
        init(_ plane:Project,indices:[Int]) {
            paths = plane.paths; fingerprints = plane.fingerprints
            mode = plane.mode; residual = plane.residual
            matrices = plane.wspMatrices; tubeModes = plane.tubeModes; time = plane.wspTime
            exclusions = plane.exclusions
            gates = plane.focus == "All" ? [] : indices.map{plane.ancestry(plane.focus,$0)}
        }
    }
    private let rowInputs:RowInputs
    let scatter: CGImage?
    let counts, hits, comparable: [Int]
    let totalReference: Int
    private let map: Embedding?
    let mapGroups: [Int]
    private(set) var normalized = [SIMD2<Float>]()
    let sampleGroups:[String]
    let groupPalette:[String:UInt32]
    private(set) var embedding: CGImage?
    private(set) var preview = [Int]()
    private(set) var mapped = 0, highlighted = 0, outside = 0
    let parentHistogram, histogram: [Int]

    private func matchesRows(_ data:Data,in doc:Project,run:ClusterRun) -> Bool {
        guard let old = doc.clusterRuns?.first(where:{$0.id == id}), old.current(doc), run.current(doc),
              let prior = old.result.assignments, prior.count == data.count else {return false}
        return data.withUnsafeBytes { a in
            prior.withUnsafeBytes { b in
                let lhs = a.bindMemory(to:UInt32.self), rhs = b.bindMemory(to:UInt32.self)
                for j in stride(from:0,to:lhs.count,by:3) {
                    if lhs[j] != rhs[j] || lhs[j+1] != rhs[j+1] {return false}
                }
                return true
            }
        }
    }

    static func make(_ doc: Project, filter f: PopulationFilter, previous: PopulationLink?,
                     bridge: Bridge, token: Int) throws -> Self {
        guard let run = doc.cluster, let data = run.result.assignments else { throw Failure("Missing cluster data") }
        let names = doc.groupNames
        let allowed = names.indices.map {f.includes($0,names:names)}
        let palette = doc.groupPalette
        let tubeColors = names.map {palette[$0]!}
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
        // Membership comes from the saved row keys. Keep the parent path on
        // the first link so the training worker can reuse its loaded samples.
        plane.residual = run.residual
        plane.tubeModes = run.tubeModes
        plane.exclusions = run.exclusions
        // Different versions can share channel values only when the ordered
        // sample and event keys match. Labels, colors and counts are rebuilt.
        let inputs = RowInputs(plane,indices:run.options.indices)
        if let p = previous, p.rowInputs == inputs,
                  p.filter.x == f.x, p.filter.y == f.y,
                  p.filter.gate == f.gate, p.filter.marker == f.marker,
                  p.id == run.id || p.matchesRows(data,in:doc,run:run) {
            source = p.source
        } else {
            source = try bridge.linkPopulation(plane,assignments:data,color:f.marker,token:token)
        }
        let ref = doc.clusterReference
        let saved = doc.clusterRuns?.first{$0.id == ref?.run}
        let reference = saved?.result.assignments ?? Data()
        let colors = (1...run.options.k).map(LinkedMap.clusterColor)
        let full = try summarize(data:data,source:source,filter:f,allowed:allowed,tubeColors:tubeColors,
                                 colors:colors,reference:reference,ref:ref)
        let active = doc.embeddingIndex.flatMap {doc.embeddings?[$0]}
        let groups: [Int]
        if let previous, previous.id == run.id, previous.map?.keys == active?.keys {
            groups = previous.mapGroups
        } else {
            groups = active.map {LinkedMap.match($0,data)} ?? []
        }
        var link = Self(id:run.id,filter:f,heatmap:heatmap,source:source,rowInputs:inputs,scatter:full.scatter,
                        counts:full.counts,hits:full.hits,comparable:full.comparable,totalReference:full.hits.reduce(0,+),
                        map:active,mapGroups:groups,sampleGroups:names,groupPalette:palette,parentHistogram:full.background,histogram:full.bins)
        // A refit may keep the embedding ID. Compare coordinates, not just the ID.
        if let previous, previous.filter.extent == f.extent, previous.map?.xy == active?.xy {
            link.normalized = previous.normalized
        }
        try link.reframe(f.extent)
        return link
    }

    struct Summary {
        let scatter:CGImage?
        let counts,hits,comparable,background,bins:[Int]
    }
    static func summarize(data:Data,source:Data,filter f:PopulationFilter,allowed:[Bool],tubeColors:[UInt32],
                          colors:[UInt32],reference:Data,ref:ClusterReference?,metal:MapMetal? = .shared) throws -> Summary {
        if let output = metal?.population(data:data,source:source,filter:f,allowed:allowed,tubeColors:tubeColors,
                                          colors:colors,reference:reference,ref:ref) {
            let stats = output.stats, k = colors.count
            return Summary(scatter:output.images[0],counts:Array(stats[0..<k]),hits:Array(stats[k..<2*k]),
                           comparable:Array(stats[2*k..<3*k]),background:Array(stats[3*k..<3*k+64]),
                           bins:Array(stats[3*k+64..<3*k+128]))
        }
        let side = LinkedMap.size
        var pixels = Array(repeating:UInt32(0xffffff),count:side*side)
        var counts = Array(repeating:0,count:colors.count), hits = counts, comparable = counts
        var background = Array(repeating:0,count:64), bins = background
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
                        if !allowed[Int(tube)] {continue}
                        counts[g] += 1
                        if f.gate != nil && !v.isEmpty {
                            comparable[g] += 1
                            if v[4*i+3] == 1 {hits[g] += 1}
                        } else if let ref {
                            while r < b.count && (b[r] < tube || (b[r] == tube && b[r+1] < row)) {r += 3}
                            if r < b.count && b[r] == tube && b[r+1] == row {
                                comparable[g] += 1
                                if ref.groups.contains(Int(b[r+2])) {hits[g] += 1}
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
                        let tube = Int(a[3*i])
                        if !allowed[tube] {continue}
                        let g = Int(a[3*i+2]), p = SIMD2(v[4*i],v[4*i+1])
                        let dim = !f.groups.isEmpty && !f.groups.contains(g)
                        let color = f.bySampleGroup ? tubeColors[tube] : colors[g]
                        LinkedMap.dot(&pixels,p,dim ? 0xdce2e4 : color,dim)
                    }
                }
            }
        }
        let scatter = source.isEmpty ? nil : try LinkedMap.bitmap(pixels)
        return Summary(scatter:scatter,counts:counts,hits:hits,comparable:comparable,background:background,bins:bins)
    }

    // View changes only visit the embedded rows, even for a multi-million-event
    // clustering. Count matched rows before clipping so UMAP N remains stable.
    mutating func reframe(_ extent:MapExtent,metal:MapMetal? = .shared) throws {
        guard let map else {return}
        if normalized.isEmpty || filter.extent != extent {
            normalized = try LinkedMap.normalize(map,extent:extent)
        }
        filter.extent = extent
        let colors = (1...counts.count).map(LinkedMap.clusterColor)
        let allowed = sampleGroups.indices.map {filter.includes($0,names:sampleGroups)}
        let tubeColors = sampleGroups.map {groupPalette[$0]!}
        mapped = 0; highlighted = 0; outside = 0
        preview = Array(repeating:0,count:counts.count)
        let style = MapFilter(x:filter.x,y:filter.y,color:filter.bySampleGroup ? MapFilter.byGroup : MapFilter.byCluster)
        if let output = metal?.map(keys:map.keys,points:normalized,source:nil,clusters:mapGroups,selection:nil,
                                   filter:style,groups:filter.groups,tubeColors:tubeColors,allowed:allowed,
                                   bright:Array(repeating:true,count:allowed.count),brightClusters:nil,minimum:nil) {
            let start = 2*allowed.count+1
            preview = Array(output.stats[start..<start+counts.count])
            mapped = preview.reduce(0,+)
            highlighted = preview.indices.reduce(0){$0+(filter.groups.contains($1) ? preview[$1] : 0)}
            outside = output.stats[2*(allowed.count+MapMetal.labels)]
            embedding = mapped > 0 ? output.images[0] : nil
            return
        }
        var pixels = Array(repeating:UInt32(0xffffff),count:LinkedMap.size * LinkedMap.size)
        map.keys.withUnsafeBytes { raw in
            let ids = raw.bindMemory(to:UInt32.self)
            for i in LinkedMap.drawOrder(mapGroups.count) where mapGroups[i] > 0 {
                let tube = Int(ids[2*i])
                if !allowed[tube] {continue}
                let g = mapGroups[i]-1, selected = filter.groups.contains(g)
                mapped += 1
                preview[g] += 1
                if selected {highlighted += 1}
                let p = normalized[i]
                guard p.x >= 0, p.y >= 0, p.x <= 1, p.y <= 1 else {outside += 1; continue}
                let dim = !filter.groups.isEmpty && !selected
                let color = filter.bySampleGroup ? tubeColors[tube] : colors[g]
                LinkedMap.dot(&pixels,p,dim ? 0xdce2e4 : color,dim)
            }
        }
        embedding = mapped > 0 ? try LinkedMap.bitmap(pixels) : nil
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
