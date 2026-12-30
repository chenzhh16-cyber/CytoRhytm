import Metal
import CoreGraphics

/// The image is disposable. Neither pixels nor bins participate in gate counts.
final class Raster {
    private let device = MTLCreateSystemDefaultDevice()
    private var bin, shade: MTLComputePipelineState?
    private var queue: MTLCommandQueue?
    // Submit and collect on the owning serial queue. GPU writes to the private
    // histogram are ordered by the Metal queue. CPU uploads must additionally
    // avoid overwriting a source still in use by a preceding command.
    private var sourceBuffer, histogramBuffer: MTLBuffer?
    private var sourceReader: MTLCommandBuffer?
    private var sourceToken: String?
    private var binKey:(token:String,width:Int)?
    private var sequence = 0
    private var images: [(token:String, width:Int, density:Bool, radius:Double, image:CGImage, backend:String)] = []
    private(set) var backend = "CPU"
    // Identical color stops for Metal, CPU and the legend.
    static let ramp: [SIMD4<Float>] = [
        [103,111,186,0], [54,77,166,0], [19,116,173,0], [8,172,177,0],
        [106,218,193,0], [255,205,99,0]
    ]
    private let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void accumulate(device const float2* points [[buffer(0)]],
                           device atomic_uint* hist [[buffer(1)]],
                           constant uint4& info [[buffer(2)]], uint i [[thread_position_in_grid]]) {
        if (i >= info.z) return;
        float2 p = points[i];
        if (!all(p >= 0.0f) || !all(p <= 1.0f)) return;
        uint x = uint(p.x * (info.x - 1) + 0.5f);
        uint y = uint((1.0f-p.y) * (info.y - 1) + 0.5f);
        atomic_fetch_add_explicit(hist + y*info.x + x, 1, memory_order_relaxed);
    }
    kernel void paint(device const uint* hist [[buffer(0)]],
                      device uchar4* out [[buffer(1)]],
                      constant uint4& info [[buffer(2)]], constant float4* ramp [[buffer(3)]], uint2 px [[thread_position_in_grid]]) {
        if (px.x >= info.x || px.y >= info.y) return;
        int w = info.x, h = info.y;
        bool density = (info.w & 1u) != 0;
        float radius = float(info.w >> 1u)*.01f;
        // Point coverage controls opacity. Neighbourhood density only controls color.
        float coverage = 0, mass = 0;
        int r = density ? 5 : int(1.67f*radius);
        for(int j=-r; j<=r; j++)
        for(int i=-r; i<=r; i++) {
            int x=int(px.x)+i, y=int(px.y)+j;
            if(x<0 || x>=w || y<0 || y>=h) continue;
            float n = float(hist[y*w+x]);
            float d = float(i*i+j*j);
            coverage += n * max(0.f,1.f-d*.36f/(radius*radius));
            if (density) mass += n * fast::exp(-d*.16f);
        }
        float3 col;
        if(density) {
            float scale = float(w)/1024.f;
            float value = 1.f + max(0.f,mass-1.f)*scale*scale;
            float t = clamp(log(value)/log(max(28.f,float(info.z)*.0045f)),0.f,1.f)*5.f;
            int k = min(4,int(t));
            col = mix(ramp[k].rgb,ramp[k+1].rgb,t-float(k));
        } else {
            col = mix(float3(46,129,175),float3(20,56,98),min(1.f,coverage*.28f));
        }
        float alpha = 1.f-fast::exp(-coverage*(density ? .87f : .70f));
        out[px.y*info.x+px.x]=uchar4(float4(col*alpha,alpha*255.f)+.5f);
    }
    """
    init() {
        guard let gpu = device else { return }
        do {
            let library = try gpu.makeLibrary(source: source, options: nil)
            bin = try gpu.makeComputePipelineState(function: library.makeFunction(name: "accumulate")!)
            shade = try gpu.makeComputePipelineState(function: library.makeFunction(name: "paint")!)
            queue = gpu.makeCommandQueue()
        } catch { NSLog("Metal: %@", error.localizedDescription) }
    }

    func image(_ frame: Frame, density: Bool, thumbnail: Bool = false, pointSize: Double = 1) -> CGImage? {
        beginImage(frame,density:density,thumbnail:thumbnail,pointSize:pointSize)()
    }

    // Submission is separate from collection so a second bridge read, parent
    // preview or gate projection can overlap this command. Only collect once.
    func beginImage(_ frame: Frame, density: Bool, thumbnail: Bool = false, pointSize: Double = 1) -> () -> CGImage? {
        let w = thumbnail ? 512 : (density ? 1024 : 1408), h = w
        guard frame.visibleCount(histogram:false) > 0 else { return { self.backend = "CPU"; return nil } }
        if let key = frame.pointToken, let index = images.lastIndex(where: {
            $0.token == key && $0.width == w && $0.density == density && $0.radius == pointSize
        }) {
            let hit = images.remove(at: index)
            images.append(hit)
            return { self.backend = hit.backend; return hit.image }
        }
        let finish = metal(frame,w,h,density,Float(pointSize))
        return {
            self.collect(frame,w,h,density,pointSize,finish?())
        }
    }

    func beginTile(_ frame:Frame,_ doc:Project,large:Bool) -> () -> BoardTile {
        let histogram = doc.isHistogram
        let finish = histogram ? nil : beginImage(frame,density:doc.density,thumbnail:!large,pointSize:doc.dotSize)
        return {
            BoardTile(image:finish?(),bins:histogram ? frame.histogram : nil,axes:frame.axes,count:frame.count,
                      visible:frame.visibleCount(histogram:histogram),piled:frame.outsideCount(histogram:histogram))
        }
    }

    private func collect(_ frame:Frame,_ w:Int,_ h:Int,_ density:Bool,_ pointSize:Double,_ data:Data?) -> CGImage? {
        let rgba: Data
        if let data {
            backend = "Metal"; rgba = data
        } else {
            backend = "CPU"; rgba = fallback(frame, w, h, density, Float(pointSize))
        }
        let result = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: w*4, space: CGColorSpace(name:CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: rgba as CFData)!, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
        if let key = frame.pointToken, let result {
            images.append((key,w,density,pointSize,result,backend))
            // Match the bridge's six planes for density plots, keeping the
            // previous worst-case byte budget of four full scatter images.
            while images.count > 6 || images.reduce(0, { $0 + $1.image.bytesPerRow * $1.image.height }) > 4 * 1408 * 1408 * 4 {
                images.removeFirst()
            }
        }
        return result
    }
    private func metal(_ f: Frame, _ w: Int, _ h: Int, _ density: Bool, _ radius: Float) -> (() -> Data?)? {
        guard let gpu = device, let bin, let shade, let cmd = queue?.makeCommandBuffer() else { return nil }
        let pixels = w*h*4
        guard f.points.count <= gpu.maxBufferLength, f.pointCount > 0 else {return nil}
        sequence &+= 1
        let reuse = binKey?.token == f.pointToken && f.pointToken != nil && binKey?.width == w
        if (histogramBuffer?.length ?? 0) < pixels {
            histogramBuffer = gpu.makeBuffer(length:pixels,options:.storageModePrivate)
            binKey = nil
        }
        guard let hist = histogramBuffer,
              let output = gpu.makeBuffer(length:pixels,options:.storageModeShared) else {return nil}
        if !reuse {
            if sourceToken == nil || sourceToken != f.pointToken {
                if (sourceBuffer?.length ?? 0) < f.points.count || sourceReader?.status != .completed {
                    sourceBuffer = gpu.makeBuffer(length:f.points.count,options:.storageModeShared)
                }
                guard let src = sourceBuffer else {sourceToken = nil; return nil}
                f.points.copyBytes(to:src.contents().assumingMemoryBound(to:UInt8.self),count:f.points.count)
                sourceToken = f.pointToken
            }
            guard let clear = cmd.makeBlitCommandEncoder() else {return nil}
            clear.fill(buffer:hist,range:0..<pixels,value:0)
            clear.endEncoding()
        }
        var params = SIMD4<UInt32>(UInt32(w), UInt32(h), UInt32(f.pointCount), UInt32((radius*100).rounded())*2 + (density ? 1 : 0))
        for i in (reuse ? 1 : 0)...1 {
            // Dispatch every original row, but normalize density by visible events.
            if i == 1 { params.z = UInt32(f.visibleCount(histogram:false)) }
            guard let e = cmd.makeComputeCommandEncoder() else { return nil }
            e.setComputePipelineState(i == 0 ? bin : shade)
            e.setBuffer(i == 0 ? sourceBuffer : hist, offset: 0, index: 0)
            e.setBuffer(i == 0 ? hist : output, offset: 0, index: 1)
            e.setBytes(&params, length: 16, index: 2)
            if i == 1 {
                Self.ramp.withUnsafeBytes { e.setBytes($0.baseAddress!,length:$0.count,index:3) }
            }
            e.dispatchThreads(MTLSize(width:i == 0 ? f.pointCount : w,height:i == 0 ? 1 : h,depth:1),
                              threadsPerThreadgroup: MTLSize(width:32,height:i == 0 ? 1 : 8,depth:1))
            e.endEncoding()
        }
        if !reuse {sourceReader = cmd; binKey = nil}
        let ticket = sequence, token = f.pointToken
        cmd.commit()
        return {
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else {return nil}
            // Only the latest submission owns the current histogram. Resize
            // previews with unchanged coordinates need just the paint pass.
            if ticket == self.sequence, let token {self.binKey = (token,w)}
            // The provider retains this immutable output, never a scratch
            // buffer that could change under an old tile or an export.
            return Data(bytesNoCopy:output.contents(),count:pixels,deallocator:.custom { [output] _,_ in
                withExtendedLifetime(output) {}
            })
        }
    }
    private func fallback(_ f: Frame, _ w: Int, _ h: Int, _ density: Bool, _ radius: Float) -> Data {
        var coverage = Array(repeating: Float.zero, count:w*h)
        var mass = Array(repeating: Float.zero, count:w*h)
        let r = density ? 5 : Int(1.67*radius)
        let weights = (0...2*r*r).map { exp(-Float($0)*0.16) }
        f.points.withUnsafeBytes { bytes in
            for p in bytes.bindMemory(to: SIMD2<Float>.self) {
                guard p.x >= 0, p.x <= 1, p.y >= 0, p.y <= 1 else { continue }
                let x = Int((p.x * Float(w-1)).rounded()), y = Int(((1-p.y)*Float(h-1)).rounded())
                for j in -r...r where (0..<h).contains(y+j) {
                    for i in -r...r where (0..<w).contains(x+i) {
                        let d = i*i+j*j, index = (y+j)*w+x+i
                        coverage[index] += max(0,1-Float(d)*0.36/(radius*radius))
                        if density { mass[index] += weights[d] }
                    }
                }
            }
        }
        let scale = Float(w)/1024
        let maximum = log(max(28, Float(f.visibleCount(histogram:false))*0.0045))
        var data = Data(count:w*h*4)
        data.withUnsafeMutableBytes { bytes in
            let pixels = bytes.bindMemory(to: UInt8.self)
            for i in coverage.indices where coverage[i] > 0 {
                let alpha = 1-exp(-coverage[i]*(density ? 0.87 : 0.70))
                let c: SIMD4<Float>
                if density {
                    let value = 1+max(0,mass[i]-1)*scale*scale
                    let t = min(1,log(value)/maximum)*5
                    let k = min(4,Int(t))
                    c = Self.ramp[k]+(Self.ramp[k+1]-Self.ramp[k])*(t-Float(k))
                } else {
                    c = SIMD4<Float>(46,129,175,0) + SIMD4<Float>(-26,-73,-77,0) * min(1,coverage[i]*0.28)
                }
                for j in 0..<3 { pixels[i*4+j] = UInt8((c[j]*alpha).rounded()) }
                pixels[i*4+3] = UInt8((alpha*255).rounded())
            }
        }
        return data
    }
}
