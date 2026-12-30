import Foundation
import CoreGraphics
import Metal
import ImageIO

// Build separately with -D MAPTEST and macos/Sources/*.swift. No FCS files,
// windows, worker process or project mutations. Require a real Metal device.
@main enum RenderingParity {
    static func bytes<T>(_ values:[T]) -> Data {values.withUnsafeBytes{Data($0)}}
    static func pixels(_ image:CGImage?) -> Data {image!.dataProvider!.data! as Data}
    static func png(_ image:CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data,"public.png" as CFString,1,nil)
        else {throw Failure("PNG writer")}
        CGImageDestinationAddImage(dest,image,nil)
        guard CGImageDestinationFinalize(dest) else {throw Failure("PNG export")}
        return data as Data
    }
    static func main() throws {
        guard let metal = MapMetal.shared else {throw Failure("Metal device and kernels required")}
        print("Testing",MTLCreateSystemDefaultDevice()!.name)
        let n = 6147, names = ["one","two","one"], colors = LinkedMap.groupColors(names)
        let order = MapDrawOrder.get(n)
        precondition(order === MapDrawOrder.get(n))
        var baseline = Array(0..<n), seed:UInt64 = 42
        for i in stride(from:n-1,through:1,by:-1) {
            seed = 6364136223846793005 &* seed &+ 1442695040888963407
            baseline.swapAt(i,Int((seed >> 32) % UInt64(i+1)))
        }
        precondition(baseline == Array(LinkedMap.drawOrder(n)))
        let edges:[Float] = [-1,-0.01,0,0.125,0.25,Float(0.5).nextDown,0.5,Float(0.5).nextUp,0.99,1,1.01,2]
        var keys = [UInt32](), labels = [Int](), xy = [SIMD2<Float>](), original = [SIMD4<Float>]()
        var assignments = [UInt32](), ref = [UInt32](), marked = Data()
        for i in 0..<n {
            let tube = UInt32(i/(n/3)), event = UInt32(i*3)
            keys += [tube,event]
            labels.append(i%65)
            let a = edges[i%edges.count], b = edges[(i/edges.count)%edges.count]
            let p = i%3 == 0 ? SIMD2(a,b) : SIMD2(Float(i%900)/900,Float((i*11)%900)/900)
            xy.append(p)
            original.append(SIMD4(b,p.x,Float((i%69)-2)/64,i%5 == 1 ? 1 : 0))
            assignments += [tube,event,UInt32(i%6)]
            if i%3 != 0 {ref += [tube,event,UInt32(i%7)]}
            marked.append(i%11 == 1 ? 1 : 0)
        }
        let opts = FitOptions(indices:[0,1,2],features:["X","Y"],limit:n,parent:"All")
        let details = FitDetails(count:n,available:n,epochs:1,neighbors:15,seed:42,seconds:0,minDist:0.1,preprocessing:"test")
        var run = Embedding(id:UUID(),options:opts,details:details,fingerprints:names,gates:[],xy:bytes(xy),keys:bytes(keys))
        let range = (n/3)..<(2*n/3)
        let plane = try LinkedMap.coordinates(run,extent:.full,range:range)
        let full = try LinkedMap.normalize(run,extent:.full)
        let slice = run.keys.subdata(in:range.lowerBound*8..<range.upperBound*8)
        guard plane.points == Array(full[range]),
              LinkedMap.match(keys:slice,bytes(ref)) == Array(LinkedMap.match(run,bytes(ref))[range]) else {
            throw Failure("Tube projection changed joint extent or label matching")
        }
        let scale = MapColorScale(channel:"Z",scale:"linear",values:[0,1,2,3,4],inset:0)
        let rows = LinkedRows(points:bytes(original),colorScale:scale)
        let palette = names.map{colors[$0]!}, all = [true,true,true]
        guard metal.map(keys:run.keys,points:xy,source:rows.points,clusters:labels,selection:marked,
                        filter:MapFilter(x:"X",y:"Y"),groups:nil,tubeColors:palette,allowed:all,bright:all,
                        brightClusters:nil,minimum:nil) != nil else {throw Failure("Map dispatch failed")}
        for mode in 0...9 {
            var f = MapFilter(x:"X",y:"Y")
            var groups:Set<Int>?
            run.selection = nil
            switch mode {
            case 1: f.emphasis = .samples([2])
            case 2: f.color = MapFilter.byGroup; f.emphasis = .groups(["two"])
            case 3: f.color = MapFilter.byCluster; f.emphasis = .clusters([0,1,64]); f.group = "one"
            case 4: f.color = "Z"; f.emphasis = .intensity(2)
            case 5: f.gate = "gate"; f.color = "Z"; f.tube = 1
            case 6: run.selection = marked; f.color = MapFilter.byCluster
            case 7: groups = []; f.color = MapFilter.byCluster
            case 8: groups = [0,2,63]; f.color = MapFilter.byGroup
            case 9: f.color = "Z"; f.tube = 2; f.group = "two"
            default: break
            }
            func render(_ device:MapMetal?) throws -> LinkedMap {
                try LinkedMap.render(index:0,run:run,filter:f,rows:rows,clusters:mode < 3 ? [] : labels,
                                     normalized:xy,groups:groups,sampleGroups:names,colors:colors,metal:device)
            }
            let cpu = try render(nil), gpu = try render(metal)
            guard cpu.counts == gpu.counts, cpu.totals == gpu.totals, cpu.groupCounts == gpu.groupCounts,
                  cpu.groupTotals == gpu.groupTotals, cpu.outside == gpu.outside, cpu.highlighting == gpu.highlighting,
                  pixels(cpu.left) == pixels(gpu.left),pixels(cpu.right) == pixels(gpu.right)
            else {throw Failure("Map result mismatch in mode \(mode)")}
            if mode == 6 {
                guard try png(cpu.left) == png(gpu.left), try png(cpu.right) == png(gpu.right)
                else {throw Failure("PNG export differs")}
            }
            if groups != nil {
                let preview = metal.map(keys:run.keys,points:xy,source:nil,clusters:labels,selection:nil,
                                        filter:f,groups:groups,tubeColors:palette,allowed:all,bright:all,brightClusters:nil,minimum:nil)
                guard let preview, pixels(preview.images.first) == pixels(cpu.left),
                      preview.stats.last == cpu.outside else {throw Failure("Population preview mismatch")}
            }
            for source in [false,true] {
                let rect = CGRect(x:0.125,y:0.5,width:0.375,height:0.5)
                let mask = cpu.brush(rect,original:source,run:run,metal:nil)
                guard let raw = metal.brush(keys:run.keys,positions:xy,original:source ? rows.points : nil,
                                            allowed:names.indices.map(cpu.includes),bounds:[0.125,0,0.5,0.5]),
                      raw == mask, mask == gpu.brush(rect,original:source,run:run,metal:metal)
                else {throw Failure("Brush mismatch in mode \(mode)")}
            }
        }
        print("Map pixels, order, clipping, counts, emphasis, preview and brush OK")
        let reference = ClusterReference(run:UUID(),groups:[0,1,5])
        let clusterColors = (1...6).map(LinkedMap.clusterColor)
        let data = bytes(assignments), saved = bytes(ref)
        for mode in 0...3 {
            var f = PopulationFilter(x:"X",y:"Y",marker:"Z")
            if mode > 0 {f.selectGroups([0,4])}
            if mode == 2 {f.bySampleGroup = true}
            if mode == 3 {f.gate = "live"}
            let allowed = [true,mode != 1,true]
            func summarize(_ device:MapMetal?) throws -> PopulationLink.Summary {
                try PopulationLink.summarize(data:data,source:rows.points,filter:f,allowed:allowed,tubeColors:palette,
                                         colors:clusterColors,reference:saved,ref:reference,metal:device)
            }
            let cpu = try summarize(nil), gpu = try summarize(metal)
            guard let raw = metal.population(data:data,source:rows.points,filter:f,allowed:allowed,tubeColors:palette,
                                             colors:clusterColors,reference:saved,ref:reference),
                  pixels(raw.images.first) == pixels(cpu.scatter),pixels(gpu.scatter) == pixels(cpu.scatter),
                  cpu.counts == gpu.counts, cpu.hits == gpu.hits, cpu.comparable == gpu.comparable,
                  cpu.background == gpu.background,cpu.bins == gpu.bins
            else {throw Failure("Population mismatch in mode \(mode)")}
        }
        print("Full population, sorted-key comparison, live gates and 64-bin histograms OK")
        let points = xy.indices.compactMap { i -> GateProjection.Point? in
            let p = xy[i]
            guard (0...1).contains(p.x), (0...1).contains(p.y) else {return nil}
            return GateProjection.Point(position:p,row:UInt32(i),group:UInt32(labels[i]))
        }
        for clustered in [true,false] {
            let cpu = try GateProjection.image(points,tube:1,clustered:clustered,metal:nil)
            guard let gpu = metal.projection(points,tube:1,clustered:clustered), pixels(gpu) == pixels(cpu)
            else {throw Failure("Gate projection mismatch")}
        }
        for x in [0.0,0.125,0.125.nextDown,0.125.nextUp,0.5] {
            let r = CGRect(x:x,y:x,width:0.5,height:0.5)
            let cpu = GateProjection.selection(points,r,n:n-4,metal:nil)
            let gpu = GateProjection.selection(points,r,n:n-4,metal:metal)
            guard cpu == gpu else {throw Failure("Projection membership mismatch at \(x)")}
        }
        print("Gate projection, half-open boundary and packed membership OK")
        try raster(xy)
    }

    static func raster(_ xy:[SIMD2<Float>]) throws {
        var bins = [Int](repeating:0,count:256)
        bins[0] = 1; bins[127] = xy.count-2; bins[255] = 1
        let first = Frame(histogram:bins,pointCount:xy.count,axes:[],count:xy.count,samples:[],channels:[],
                          x:"X",y:"Y",scales:[:],pointToken:"first",points:bytes(xy))
        var second = first
        second.pointToken = "second"
        second.points = bytes(xy.map{SIMD2($0.y,1-$0.x)})
        let serial = Raster(), piped = Raster()
        let left = serial.image(first,density:true), right = serial.image(second,density:false)
        let resized = serial.image(second,density:false,pointSize:1.5)
        let a = piped.beginImage(first,density:true)
        let b = piped.beginImage(second,density:false)
        let y = b(), x = a()
        let z = piped.image(second,density:false,pointSize:1.5)
        guard piped.backend == "Metal",serial.backend == "Metal",pixels(left) == pixels(x),
              pixels(right) == pixels(y),pixels(resized) == pixels(z),
              piped.image(first,density:true) === x else {throw Failure("Asynchronous image reuse")}
        let fresh = Raster()
        guard pixels(fresh.image(second,density:false,pointSize:1.5)) == pixels(z)
        else {throw Failure("Stale bins after resize")}
        var doc = Project()
        doc.isHistogram = true
        let tile = piped.beginTile(first,doc,large:true)()
        guard tile.image == nil,tile.bins == bins else {throw Failure("Lost exact histogram")}
        for i in 0..<9 {
            var frame = i%2 == 0 ? first : second
            frame.pointToken = nil
            let thumb = piped.image(frame,density:false,thumbnail:true)
            guard thumb?.width == 512 else {throw Failure("Thumbnail")}
        }
        guard pixels(left) == pixels(x),pixels(right) == pixels(y) else {throw Failure("Export image mutated")}
        print("Out-of-order draws, cached bins, exact histogram, thumbnails and immutable exports OK")
    }
}
