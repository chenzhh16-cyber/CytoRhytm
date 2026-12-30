import Foundation
import CoreGraphics

extension Project {
    var groupPalette:[String:UInt32] {
        var colors = LinkedMap.groupColors(groupNames)
        if let saved = sampleGroupColors {colors.merge(saved) { _,new in new }}
        return colors
    }

    var nextGroupColor:UInt32 {
        let used = Set(groupPalette.values)
        var i = 1
        while used.contains(LinkedMap.clusterColor(i)) {i += 1}
        return LinkedMap.clusterColor(i)
    }
}

struct LinkedMap {
    static let tubes: [UInt32] = [0x008874,0xd77a29,0x4763b6,0xb45c92,0x80a32c,0x945ccd,0x2486bf,0xc45540]
    static let gradient: [UInt32] = [0x303563,0x3259a3,0x3685a2,0x189e90,0x25b57b,0x9ace56,0xf5d544,0xf18d2b,0xda5439]
    let index: Int
    let filter: MapFilter
    let rows: LinkedRows
    var source: Data { rows.points }
    let normalized: [SIMD2<Float>]
    let left, right: CGImage
    let counts, totals: [Int:Int]
    let sampleGroups:[String]
    let groupPalette:[String:UInt32]
    func includes(_ tube:Int) -> Bool {filter.includes(tube,names:sampleGroups)}
    static func groupColors(_ names:[String]) -> [String:UInt32] {
        var colors:[String:UInt32] = ["":0x89959e]
        for name in Set(names).sorted() where !name.isEmpty {colors[name] = clusterColor(colors.count)}
        return colors
    }
    func groupCounts(for name:String, visibleOnly:Bool = false) -> (selected:Int, fitted:Int) {
        var selected = 0, fitted = 0
        for i in totals.keys where sampleGroups[i] == name && (!visibleOnly || includes(i)) {
            selected += counts[i] ?? 0
            fitted += totals[i] ?? 0
        }
        return (selected,fitted)
    }
    let highlighting: Bool
    let outside: Int
    let clusterIDs: [Int]
    let groupCounts, groupTotals: [Int:Int]
    static func clusterColor(_ id: Int) -> UInt32 {
        guard id > 0 else { return 0xb7bfc2 }
        if id <= tubes.count {return tubes[id-1]}
        let hue = Double(id) * 0.61803398875
        func channel(_ offset: Double) -> UInt32 {
            UInt32(132+94*cos((hue+offset)*2*Double.pi))
        }
        return (channel(0) << 16) | (channel(-1.0/3) << 8) | channel(1.0/3)
    }
    // Both lists are sorted by source tube and original row. Zero = not clustered.
    static func match(_ run: Embedding, _ labels: Data?) -> [Int] {
        match(keys:run.keys,labels)
    }
    static func match(keys data:Data,_ labels:Data?) -> [Int] {
        guard let labels, !data.isEmpty else {return []}
        var result = [Int](repeating:0,count:data.count/8)
        data.withUnsafeBytes { raw in
            let keys = raw.bindMemory(to:UInt32.self)
            labels.withUnsafeBytes { ids in
                let assignments = ids.bindMemory(to:UInt32.self)
                // A gate projection can start at a late tube in a large
                // parent. Skip all preceding tubes before the sorted merge.
                var lo = 0, hi = assignments.count/3
                while lo < hi {
                    let mid = (lo+hi)/2
                    if assignments[3*mid] < keys[0] {lo = mid+1} else {hi = mid}
                }
                var j = lo*3
                for i in result.indices {
                    let tube = keys[2*i], row = keys[2*i+1]
                    while j < assignments.count && (assignments[j] < tube ||
                        (assignments[j] == tube && assignments[j+1] < row)) {j += 3}
                    if j == assignments.count {break}
                    if assignments[j] == tube && assignments[j+1] == row {
                        result[i] = Int(assignments[j+2])+1
                    }
                }
            }
        }
        return result
    }

    static func normalize(_ run: Embedding, extent: MapExtent) throws -> [SIMD2<Float>] {
        try coordinates(run,extent:extent).points
    }
    static func coordinates(_ run:Embedding,extent:MapExtent,range:Range<Int>? = nil) throws -> (points:[SIMD2<Float>],axes:[Domain]) {
        try run.xy.withUnsafeBytes { raw in
            let pts = raw.bindMemory(to:SIMD2<Float>.self)
            var lo = pts[0], hi = pts[0]
            for p in pts {
                lo.x = min(lo.x,p.x); lo.y = min(lo.y,p.y)
                hi.x = max(hi.x,p.x); hi.y = max(hi.y,p.y)
            }
            if extent != .full {
                let x = pts.map(\.x).sorted(), y = pts.map(\.y).sorted()
                let divisors: [Int]
                switch extent {
                case .automatic: divisors = [1000,100,40]
                case .central998: divisors = [1000]
                case .central98: divisors = [100]
                case .central95: divisors = [40]
                case .full: divisors = []
                }
                // Use a tighter range only if the outer points cost at least
                // a third of the plot width. Keep joint, isotropic coordinates.
                for divisor in divisors {
                    let i = pts.count / divisor, j = pts.count - 1 - i
                    guard i > 0, x[j] > x[i], y[j] > y[i] else {continue}
                    let width = max(x[j]-x[i], y[j]-y[i])
                    if extent != .automatic || max(hi.x-lo.x, hi.y-lo.y) > 1.5 * width {
                        lo = SIMD2(x[i],y[i]); hi = SIMD2(x[j],y[j])
                    }
                }
            }
            let span = max(hi.x-lo.x,hi.y-lo.y)*1.08
            guard span > 0, span.isFinite else { throw Failure("Invalid UMAP range") }
            let margin = (SIMD2<Float>(repeating:1)-(hi-lo)/span)*0.5
            let minimum = lo - margin*span
            let axes = [minimum.x,minimum.y].map { start in
                let low = Double(start), width = Double(span)
                let unit = pow(10.0,floor(log10(width/4)))
                let step = ([1.0,2,5,10].first{$0*unit >= width/6} ?? 10)*unit
                let ticks = stride(from:ceil(low/step)*step,through:low+width,by:step).map { value in
                    Tick(label:String(format:"%.4g",abs(value) < step*1e-6 ? 0 : value),position:(value-low)/width)
                }
                return Domain(low:low,high:low+width,minimum:low,maximum:low+width,ticks:ticks)
            }
            return (pts[range ?? pts.indices].map { ($0-lo)/span + margin },axes)
        }
    }
    func brush(_ rect: CGRect, original: Bool, run: Embedding, metal:MapMetal? = .shared) -> Data {
        let x = Float(rect.minX)...Float(rect.maxX)
        let y = Float(1-rect.maxY)...Float(1-rect.minY)
        if let result = metal?.brush(keys:run.keys,positions:normalized,original:original ? source : nil,
                                    allowed:sampleGroups.indices.map(includes),
                                    bounds:SIMD4(x.lowerBound,y.lowerBound,x.upperBound,y.upperBound)) {return result}
        var bits = Data(count:run.details.count)
        bits.withUnsafeMutableBytes { buffer in
            let marked = buffer.bindMemory(to:UInt8.self)
            run.keys.withUnsafeBytes { keys in
                let ids = keys.bindMemory(to:UInt32.self)
                source.withUnsafeBytes { raw in
                    let v = raw.bindMemory(to:Float.self)
                    for i in normalized.indices {
                        if !includes(Int(ids[2*i])) { continue }
                        let p = original ? SIMD2<Float>(v[4*i],v[4*i+1]) : normalized[i]
                        if x.contains(p.x), y.contains(p.y) { marked[i] = 1 }
                    }
                }
            }
        }
        return bits
    }
    static let dimColor:UInt32 = 0xdce2e4
    static let size = 900
    // Source keys are grouped by tube. Shuffle only the paint order so the last
    // tube does not always obscure the others in dense regions.
    static func drawOrder(_ count:Int) -> LazyMapSequence<[UInt32],Int> {
        MapDrawOrder.get(count).rows.lazy.map(Int.init)
    }
    static func bitmap(_ pixels: [UInt32]) throws -> CGImage {
        try bitmap(pixels.withUnsafeBytes { Data($0) })
    }
    static func bitmap(_ data:Data) throws -> CGImage {
        guard let provider = CGDataProvider(data:data as CFData),
              let image = CGImage(width:size,height:size,bitsPerComponent:8,bitsPerPixel:32,
                bytesPerRow:4*size,space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:[.byteOrder32Little,CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipFirst.rawValue)],
                provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
        else { throw Failure("Cannot render UMAP") }
        return image
    }
    static func dot(_ pixels: inout [UInt32], _ p: SIMD2<Float>, _ color: UInt32, _ dim: Bool) {
        let x = min(size-3,max(2,Int(p.x*Float(size))))
        let y = min(size-3,max(2,Int((1-p.y)*Float(size))))
        let index = size*y+x
        for offset in [-size-1,-size,-size+1,-1,0,1,size-1,size,size+1] {
            if !dim || pixels[index+offset] == 0xffffff { pixels[index+offset] = color }
        }
    }
    static func render(index: Int, run: Embedding, filter: MapFilter, rows: LinkedRows, clusters: [Int],
                       normalized: [SIMD2<Float>], groups:Set<Int>? = nil, sampleGroups:[String],
                       colors:[String:UInt32], metal:MapMetal? = .shared) throws -> LinkedMap {
        let tubeColors = sampleGroups.map{colors[$0]!}
        // Emphasis changes paint only. Brush membership and gate statistics
        // continue to use the full visible scope, including grey points.
        var bright = Array(repeating:true,count:sampleGroups.count)
        var brightClusters:Set<Int>?
        var minimum:Float?
        switch filter.emphasis {
        case .groups(let selected): bright = sampleGroups.map(selected.contains)
        case .samples(let selected): bright = sampleGroups.indices.map(selected.contains)
        case .clusters(let selected): brightClusters = selected
        case .intensity(let tick):
            if let scale = rows.colorScale, scale.values.count == 5, (1...3).contains(tick) {
                minimum = Float(scale.inset + (1-2*scale.inset)*Double(tick)/4)
            }
        case nil: break
        }
        var counts = [Int:Int](), totals = [Int:Int]()
        var groupCounts = [Int:Int](), groupTotals = [Int:Int]()
        var outside = 0
        let highlight = groups.map{!$0.isEmpty} ?? (filter.gate != nil || run.selection != nil)
        let allowed = sampleGroups.indices.map{filter.includes($0,names:sampleGroups)}
        func result(_ left:CGImage,_ right:CGImage) -> LinkedMap {
            LinkedMap(index:index,filter:filter,rows:rows,normalized:normalized,
                      left:left,right:right,counts:counts,totals:totals,
                      sampleGroups:sampleGroups,groupPalette:colors,highlighting:highlight,outside:outside,
                      clusterIDs:clusters,groupCounts:groupCounts,groupTotals:groupTotals)
        }
        if let output = metal?.map(keys:run.keys,points:normalized,source:rows.points,clusters:clusters,
                                   selection:run.selection,filter:filter,groups:groups,tubeColors:tubeColors,
                                   allowed:allowed,bright:bright,brightClusters:brightClusters,minimum:minimum) {
            let stats = output.stats, n = sampleGroups.count
            for t in 0..<n {
                if stats[t] > 0 { totals[t] = stats[t] }
                if stats[n+t] > 0 { counts[t] = stats[n+t] }
            }
            for g in 0..<MapMetal.labels {
                let j = 2*n+g
                if stats[j] > 0 { groupTotals[g] = stats[j] }
                if stats[j+MapMetal.labels] > 0 { groupCounts[g] = stats[j+MapMetal.labels] }
            }
            outside = stats[2*(n+MapMetal.labels)]
            return result(output.images[0],output.images[1])
        }
        var a = [UInt32](repeating:0xffffff,count:size*size), b = a
        run.keys.withUnsafeBytes { keys in
            let ids = keys.bindMemory(to:UInt32.self)
            rows.points.withUnsafeBytes { raw in
                let v = raw.bindMemory(to:Float.self)
                for i in drawOrder(normalized.count) {
                    let tube = Int(ids[2*i])
                    if groups != nil && (clusters.isEmpty || clusters[i] == 0) { continue }
                    let selected = groups.map{$0.contains(clusters[i]-1)} ??
                        (filter.gate == nil ? run.selection?[i] == 1 : v[4*i+3] == 1)
                    totals[tube,default:0] += 1
                    if selected { counts[tube,default:0] += 1 }
                    if !allowed[tube] { continue }
                    if !clusters.isEmpty {
                        groupTotals[clusters[i],default:0] += 1
                        if selected {groupCounts[clusters[i],default:0] += 1}
                    }
                    let dim = (highlight && !selected) || !bright[tube] ||
                        (!clusters.isEmpty && brightClusters?.contains(clusters[i]) == false) ||
                        (minimum.map {v[4*i+2] < $0} ?? false)
                    let color: UInt32
                    if dim { color = dimColor }
                    else if filter.color == MapFilter.byCluster, !clusters.isEmpty {color = clusterColor(clusters[i])}
                    else if filter.color == MapFilter.byGroup {color = tubeColors[tube]}
                    else if filter.color.isEmpty { color = tubes[tube % tubes.count] }
                    else { color = gradient[min(gradient.count-1,max(0,Int(v[4*i+2]*Float(gradient.count))))] }
                    let p = normalized[i]
                    if p.x >= 0, p.y >= 0, p.x <= 1, p.y <= 1 {
                        dot(&a,p,color,dim)
                    } else { outside += 1 }
                    dot(&b,SIMD2(v[4*i],v[4*i+1]),color,dim)
                }
            }
        }
        return try result(bitmap(a),bitmap(b))
    }
}
