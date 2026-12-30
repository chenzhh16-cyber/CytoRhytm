import Foundation
import CoreGraphics
import Metal

// A permutation depends only on N. The full parent, sampled map and projection
// can alternate on different queues. Never retain any sample data in this cache.
final class MapDrawOrder {
    let rows: [UInt32]
    private init(_ count:Int) {
        var order = Array(0..<UInt32(count))
        var state:UInt64 = 42
        for i in stride(from:count-1,through:1,by:-1) {
            state = 6364136223846793005 &* state &+ 1442695040888963407
            order.swapAt(i,Int((state >> 32) % UInt64(i+1)))
        }
        rows = order
    }
    private static let cache: NSCache<NSNumber,MapDrawOrder> = {
        let cache = NSCache<NSNumber,MapDrawOrder>()
        cache.countLimit = 6
        cache.totalCostLimit = 64*1024*1024
        return cache
    }()
    static func get(_ n:Int) -> MapDrawOrder {
        let key = NSNumber(value:n)
        if let hit = cache.object(forKey:key) {return hit}
        let order = MapDrawOrder(n)
        if n <= 8_000_000 {cache.setObject(order,forKey:key,cost:8*n)}
        return order
    }
    private let lock = NSLock()
    private var upload:MTLBuffer?
    func buffer(_ device:MTLDevice) -> MTLBuffer? {
        lock.lock(); defer {lock.unlock()}
        if upload == nil {
            guard let inverse = device.makeBuffer(length:rows.count*4,options:.storageModeShared) else {return nil}
            // Read events in source order on the GPU. Nearby lanes then visit
            // neighboring assignment rows and take similar binary-search paths.
            let rank = inverse.contents().assumingMemoryBound(to:UInt32.self)
            for i in rows.indices {rank[Int(rows[i])] = UInt32(i)}
            upload = inverse
        }
        return upload
    }
}

// The only shared Metal state is immutable. Each submission owns its counters,
// pixel ranks, and output until completion, including concurrent layout exports.
final class MapMetal {
    static let shared = MapMetal()
    private let device:MTLDevice
    private let queue:MTLCommandQueue
    private let mapRows, populationRows, projectionRows, resolve, brushRows, brushProjection:MTLComputePipelineState

    private init?() {
        guard let gpu = MTLCreateSystemDefaultDevice(), let q = gpu.makeCommandQueue() else {return nil}
        device = gpu; queue = q
        do {
            let options = MTLCompileOptions()
            // Dot placement and intensity cutoffs must use the same individual
            // Float operations as Swift, even on exact pixel boundaries.
            if #available(macOS 15.0, *) {options.mathMode = .safe}
            else {options.fastMathEnabled = false}
            let library = try gpu.makeLibrary(source:Self.source,options:options)
            func pipeline(_ name:String) throws -> MTLComputePipelineState {
                guard let fn = library.makeFunction(name:name) else {throw Failure(name)}
                return try gpu.makeComputePipelineState(function:fn)
            }
            mapRows = try pipeline("mapRows")
            populationRows = try pipeline("populationRows")
            projectionRows = try pipeline("projectionRows")
            resolve = try pipeline("resolveDots")
            brushRows = try pipeline("brushRows")
            brushProjection = try pipeline("brushProjection")
        } catch {NSLog("Map Metal: %@",error.localizedDescription);return nil}
    }

    private func buffer(_ bytes:UnsafeRawBufferPointer) -> MTLBuffer? {
        guard !bytes.isEmpty else {return device.makeBuffer(length:16,options:.storageModeShared)}
        guard bytes.count <= device.maxBufferLength else {return nil}
        return device.makeBuffer(bytes:bytes.baseAddress!,length:bytes.count,options:.storageModeShared)
    }
    private func upload<T>(_ a:[T]) -> MTLBuffer? {a.withUnsafeBytes(buffer)}
    private func upload(_ data:Data) -> MTLBuffer? {data.withUnsafeBytes(buffer)}
    private func dispatch(_ cmd:MTLCommandBuffer,_ fn:MTLComputePipelineState,_ n:Int,
                          _ inputs:[MTLBuffer?]) -> Bool {
        guard !inputs.contains(where:{$0 == nil}),let e = cmd.makeComputeCommandEncoder() else {return false}
        e.setComputePipelineState(fn)
        for (i,b) in inputs.enumerated() {e.setBuffer(b,offset:0,index:i)}
        e.dispatchThreads(MTLSize(width:n,height:1,depth:1),
                          threadsPerThreadgroup:MTLSize(width:min(256,fn.maxTotalThreadsPerThreadgroup),height:1,depth:1))
        e.endEncoding()
        return true
    }

    struct Paint {
        let images:[CGImage]
        let stats:[Int]
    }
    private func paint(_ fn:MTLComputePipelineState,_ n:Int,_ planes:Int,_ counters:Int,
                       _ inputs:[MTLBuffer?]) -> Paint? {
        let side = LinkedMap.size, pixels = side*side*planes
        guard n > 0, n <= Int(Int32.max), 4*n <= device.maxBufferLength,
              let order = fn === projectionRows ? device.makeBuffer(length:4,options:[]) : MapDrawOrder.get(n).buffer(device),
              let cmd = queue.makeCommandBuffer(),
              let ranks = device.makeBuffer(length:pixels*4,options:.storageModePrivate),
              let colors = device.makeBuffer(length:4*n,options:.storageModePrivate),
              let out = device.makeBuffer(length:4*pixels,options:.storageModeShared),
              let counts = device.makeBuffer(length:4*counters,options:.storageModeShared),
              let clear = cmd.makeBlitCommandEncoder() else {return nil}
        clear.fill(buffer:ranks,range:0..<ranks.length,value:0)
        clear.fill(buffer:counts,range:0..<counts.length,value:0)
        clear.endEncoding()
        guard dispatch(cmd,fn,n,[order,ranks,colors,counts]+inputs),
              dispatch(cmd,resolve,pixels,[ranks,colors,out]) else {return nil}
        cmd.commit();cmd.waitUntilCompleted()
        guard cmd.status == .completed else {return nil}
        let stats = UnsafeBufferPointer(start:counts.contents().assumingMemoryBound(to:UInt32.self),count:counters)
        var images = [CGImage]()
        for i in 0..<planes {
            let pixels = out.contents().advanced(by:i*side*side*4)
            guard let image = try? LinkedMap.bitmap(Data(bytes:pixels,count:side*side*4)) else {return nil}
            images.append(image)
        }
        return Paint(images:images,stats:stats.map(Int.init))
    }

    // Tube and cluster palette entries store the RGB value and a mask. Column
    // zero of the cluster table is reserved for unassigned events.
    static let labels = 65 // validated projects have at most 64 clusters
    func map(keys:Data,points:[SIMD2<Float>],source:Data?,clusters:[Int],selection:Data?,
             filter:MapFilter,groups:Set<Int>?,tubeColors:[UInt32],allowed:[Bool],bright:[Bool],
             brightClusters:Set<Int>?,minimum:Float?) -> Paint? {
        let n = points.count
        guard keys.count == n*8, source == nil || source?.count == n*16,
              selection == nil || selection?.count == n, clusters.isEmpty || clusters.count == n,
              source != nil || groups != nil else {return nil}
        let byCluster = filter.color == MapFilter.byCluster && !clusters.isEmpty
        let intensity = !byCluster && filter.color != MapFilter.byGroup && !filter.color.isEmpty
        let tubes = tubeColors.indices.map { i -> SIMD2<UInt32> in
            let color = filter.color.isEmpty ? LinkedMap.tubes[i % LinkedMap.tubes.count] : tubeColors[i]
            return SIMD2(color,(allowed[i] ? 1 : 0) | (bright[i] ? 2 : 0))
        }
        let labels = (0..<Self.labels).map { i -> SIMD2<UInt32> in
            let selected:UInt32 = groups?.contains(i-1) == true ? 1 : 0
            return SIMD2(LinkedMap.clusterColor(i),selected | (brightClusters?.contains(i) == false ? 0 : 2))
        }
        let highlight = groups.map{!$0.isEmpty} ?? (filter.gate != nil || selection != nil)
        // With a literal white custom color the legacy painter allows a later
        // dim dot to paint the white pixel. Preserve that special case on CPU.
        if filter.color == MapFilter.byGroup && tubeColors.contains(0xffffff) &&
            (highlight || filter.emphasis != nil) {return nil}
        let config:[UInt32] = [UInt32(tubes.count), clusters.isEmpty ? 0 : 1, groups == nil ? 0 : 1,
            filter.gate == nil ? 0 : 1, selection == nil ? 0 : 1, highlight ? 1 : 0,
            (minimum ?? -Float.infinity).bitPattern, byCluster ? 1 : intensity ? 2 : 0,source == nil ? 0 : 1]
        return paint(mapRows,n,source == nil ? 1 : 2,2*(tubes.count+Self.labels)+1,
                     [upload(keys),upload(points),upload(source ?? Data()),upload(clusters),upload(selection ?? Data()),
                      upload(tubes),upload(labels),upload(LinkedMap.gradient),upload(config)])
    }

    func population(data:Data,source:Data,filter:PopulationFilter,allowed:[Bool],tubeColors:[UInt32],
                    colors:[UInt32],reference:Data,ref:ClusterReference?) -> Paint? {
        let n = data.count/12
        guard data.count == n*12, source.count == n*16, reference.count%12 == 0,
              n <= Int(UInt32.max)/3, reference.count/12 <= Int(UInt32.max)/3,
              !colors.isEmpty else {return nil}
        if filter.bySampleGroup && !filter.groups.isEmpty && tubeColors.contains(0xffffff) {return nil}
        let tubes = allowed.indices.map { SIMD2<UInt32>(tubeColors[$0],allowed[$0] ? 1 : 0) }
        let labels = colors.indices.map { SIMD2<UInt32>(colors[$0],filter.groups.contains($0) ? 1 : 0) }
        let compare = filter.gate == nil && ref != nil && !reference.isEmpty
        let selected:[UInt32] = (0..<Self.labels).map {ref?.groups.contains($0) == true ? 1 : 0}
        let config:[UInt32] = [UInt32(colors.count), filter.groups.isEmpty ? 0 : 1, filter.bySampleGroup ? 1 : 0,
                               filter.gate == nil ? 0 : 1, compare ? UInt32(reference.count/12) : 0]
        return paint(populationRows,n,1,3*colors.count+128,
                     [upload(data),upload(source),upload(tubes),upload(labels),upload(compare ? reference : Data()),
                      upload(selected),upload(config)])
    }

    func projection(_ points:[GateProjection.Point],tube:Int,clustered:Bool) -> CGImage? {
        let palette = (0..<Self.labels).map { clustered ? LinkedMap.clusterColor($0) : LinkedMap.tubes[tube % LinkedMap.tubes.count] }
        return paint(projectionRows,points.count,1,1,[upload(points),upload(palette)])?.images.first
    }

    func brush(keys:Data,positions:[SIMD2<Float>],original:Data?,allowed:[Bool],bounds:SIMD4<Float>) -> Data? {
        let n = positions.count
        guard n > 0, n <= Int(UInt32.max)/4, keys.count == n*8,original == nil || original?.count == n*16,
              let cmd = queue.makeCommandBuffer(),let out = device.makeBuffer(length:n,options:.storageModeShared),
              dispatch(cmd,brushRows,n,[upload(keys),original.map(upload) ?? upload(positions),
                      upload(allowed.map{UInt32($0 ? 1 : 0)}),upload([bounds]),upload([UInt32(original == nil ? 2 : 4)]),out])
        else {return nil}
        cmd.commit();cmd.waitUntilCompleted()
        return cmd.status == .completed ? Data(bytes:out.contents(),count:n) : nil
    }

    func projectionSelection(_ points:[GateProjection.Point],n:Int,bounds:SIMD4<Float>) -> (Data,Int)? {
        let bytes = (n+31)/32*4
        guard !points.isEmpty, n > 0,n <= Int(UInt32.max),let cmd = queue.makeCommandBuffer(),
              let out = device.makeBuffer(length:bytes+4,options:.storageModeShared),
              let clear = cmd.makeBlitCommandEncoder() else {return nil}
        clear.fill(buffer:out,range:0..<out.length,value:0)
        clear.endEncoding()
        guard dispatch(cmd,brushProjection,points.count,[upload(points),upload([bounds]),upload([UInt32(n)]),out]) else {return nil}
        cmd.commit();cmd.waitUntilCompleted()
        guard cmd.status == .completed else {return nil}
        let count = out.contents().load(as:UInt32.self)
        return (Data(bytes:out.contents().advanced(by:4),count:(n+7)/8),Int(count))
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    constant uint side = \(LinkedMap.size);
    constant uint labelCount = \(MapMetal.labels);
    constant uint dimRGB = \(LinkedMap.dimColor);

    // Max over centers followed by a 3x3 max is exactly the ordered square
    // footprint. Rank 0 is empty, 1 is grey, all brighter ranks beat grey.
    inline void dotCenter(device atomic_uint *ranks, float2 p, uint rank) {
        uint x = uint(clamp(p.x*float(side),2.f,float(side-3)));
        uint y = uint(clamp((1.f-p.y)*float(side),2.f,float(side-3)));
        atomic_fetch_max_explicit(ranks+y*side+x,rank,memory_order_relaxed);
    }
    kernel void resolveDots(device const uint *ranks, device const uint *colors, device uint *out,
                            uint i [[thread_position_in_grid]]) {
        uint x = i%side, y = (i/side)%side, top = 0;
        if (x && y && x+1<side && y+1<side) {
            for (int j=-1;j<=1;++j) {
                uint k = i + j*int(side);
                top = max(top,max(max(ranks[k-1],ranks[k]),ranks[k+1]));
            }
        }
        out[i] = top == 0 ? 0xffffffu : top == 1 ? dimRGB : colors[top-2];
    }
    inline void add(device atomic_uint *p) { atomic_fetch_add_explicit(p,1,memory_order_relaxed); }
    kernel void mapRows(device const uint *order, device atomic_uint *ranks, device uint *colors,
                        device atomic_uint *counts, device const uint2 *keys, device const float2 *xy,
                        device const float4 *rows, device const uint2 *labels, device const uchar *selection,
                        device const uint2 *tubes, device const uint2 *groups, device const uint *gradient,
                        constant uint *c, uint i [[thread_position_in_grid]]) {
        uint j = i, t = keys[j].x;
        // Labels are Swift Ints (little-endian 64 bit). Index zero is unassigned.
        uint g = c[1] ? labels[j].x : 0;
        if (c[2] && !g) return;
        float4 row = c[8] ? rows[j] : float4(0);
        uint2 group = groups[g], tube = tubes[t];
        bool selected = c[2] ? (group.y&1u)!=0 : c[3] ? row.w == 1.f : (c[4] && selection[j]==1);
        add(counts+t);
        if (selected) add(counts+c[0]+t);
        if (!(tube.y&1u)) return;
        device atomic_uint *clusters = counts+2*c[0];
        if (c[1]) {
            add(clusters+g);
            if (selected) add(clusters+labelCount+g);
        }
        bool dim = (c[5] && !selected) || !(tube.y&2u) || (c[1] && !(group.y&2u)) || row.z < as_type<float>(c[6]);
        uint rank = dim ? 1 : order[i]+2;
        if (!dim) {
            colors[rank-2] = c[7]==1 ? group.x : c[7]==2 ? gradient[uint(clamp(row.z*9.f,0.f,8.f))] : tube.x;
        }
        float2 p = xy[j];
        if (all(p>=0.f) && all(p<=1.f)) dotCenter(ranks,p,rank);
        else add(clusters+2*labelCount);
        if (c[8]) dotCenter(ranks+side*side,row.xy,rank);
    }
    kernel void populationRows(device const uint *order, device atomic_uint *ranks, device uint *colors,
                               device atomic_uint *counts, device const uint *data, device const float4 *rows,
                               device const uint2 *tubes, device const uint2 *groups, device const uint *reference,
                               device const uint *refSelected, constant uint *c, uint i [[thread_position_in_grid]]) {
        uint j = i, t = data[3*j], g = data[3*j+2], k = c[0];
        uint2 tube = tubes[t];
        if (!tube.y) return;
        float4 row = rows[j];
        uint2 group = groups[g];
        add(counts+g);
        if (c[3]) {
            add(counts+2*k+g);
            if (row.w == 1.f) add(counts+k+g);
        } else if (c[4]) {
            uint a=0, b=c[4], event=data[3*j+1];
            while (a<b) {
                uint mid = a+(b-a)/2, sample=reference[3*mid];
                if (sample<t || (sample==t && reference[3*mid+1]<event)) a=mid+1;
                else b=mid;
            }
            if (a<c[4] && reference[3*a]==t && reference[3*a+1]==event) {
                add(counts+2*k+g);
                if (refSelected[reference[3*a+2]]) add(counts+k+g);
            }
        }
        uint bin = uint(clamp(row.z*64.f,0.f,63.f));
        add(counts+3*k+bin);
        if (group.y) add(counts+3*k+64+bin);
        bool dim = c[1] && !group.y;
        if (!dim) colors[order[i]] = c[2] ? tube.x : group.x;
        dotCenter(ranks,row.xy,dim ? 1 : order[i]+2);
    }
    struct Projection {float2 p; uint row; uint group;};
    // Already compacted in relative draw order when collecting original rows.
    kernel void projectionRows(device const uint *order, device atomic_uint *ranks, device uint *colors,
                               device atomic_uint *counts, device const Projection *points,
                               device const uint *palette, uint i [[thread_position_in_grid]]) {
        colors[i] = palette[points[i].group];
        dotCenter(ranks,points[i].p,i+2);
    }
    kernel void brushRows(device const uint2 *keys, device const float *xy, device const uint *allowed,
                          constant float4 &bounds, constant uint &stride, device uchar *out,
                          uint i [[thread_position_in_grid]]) {
        float2 p = float2(xy[stride*i],xy[stride*i+1]);
        out[i] = allowed[keys[i].x] && all(p>=bounds.xy) && all(p<=bounds.zw);
    }
    kernel void brushProjection(device const Projection *points, constant float4 &bounds, constant uint &n,
                                device atomic_uint *out, uint i [[thread_position_in_grid]]) {
        Projection item = points[i];
        if (item.row<n && all(item.p>=bounds.xy) && all(item.p<=bounds.zw)) {
            add(out);
            atomic_fetch_or_explicit(out+1+item.row/32,1u<<(item.row%32),memory_order_relaxed);
        }
    }
    """
}
