import SwiftUI

/// Both axes run from 0 to 1 in display space. Extra width is margin, never stretch.
struct PlotLayout {
    let plot: CGRect
    let inset: CGRect

    init(size: CGSize, hasParent: Bool, zoom: Double = 1, tools: Bool = false) {
        let w = size.width, h = size.height
        let thumb = floor(min(128,max(110,w*0.14)))
        let right = hasParent ? thumb+34 : 20
        let left: CGFloat = tools ? 144 : 78
        let side = max(1,floor(min(h-61,w-left-right)*zoom))
        let x = floor(max(left,min((w-side)/2+5,w-side-right)))
        let y = floor((h-side-61)/2)+9
        plot = CGRect(x:x,y:y,width:side,height:side)
        inset = CGRect(x:floor(w-thumb-14),y:y,width:thumb,height:thumb)
    }
}

/// Project a rule in its own transformed axes. Main plot and overview share the
/// same shapes and quadrant convention, including gates that extend off screen.
struct GateOutline {
    let path: Path
    let anchor: CGPoint
    let area: Path

    // Place quadrant captions inside their own quadrant. Resolve collisions in
    // document order so the canvas and pointer surface agree on the same boxes.
    private var quadrantLabel: Bool
    func labelRect(_ text: String, size: CGSize, avoiding used: [CGRect] = [], fontSize: CGFloat = 12) -> CGRect {
        let font = NSFont.systemFont(ofSize:fontSize,weight:.semibold)
        let height = ceil(fontSize * 1.45) + 2
        let width = min(max(1,size.width-8),ceil((text as NSString).size(withAttributes:[.font:font]).width)+16)
        let x = min(size.width-width-4,max(4,anchor.x+(quadrantLabel ? 2 : 10)))
        let y = min(size.height-height-4,max(4,anchor.y+(quadrantLabel ? 2 : -(height+12))))
        let initial = CGRect(x:x,y:y,width:width,height:height)
        guard !used.isEmpty else {return initial}
        let stepHeight = Int(height + 2)
        for column in [x, x + width + 6, x - width - 6] where column >= 3 && column+width <= size.width-3 {
            for step in 0...max(0,Int(size.height)/max(1,stepHeight)) {
                for direction:CGFloat in [1,-1] {
                    let box = CGRect(x:column,y:y+direction*CGFloat(step*stepHeight),width:width,height:height)
                    guard box.minY >= 3, box.maxY <= size.height-3 else {continue}
                    if !used.contains(where:{ $0.intersects(box) }) {return box}
                }
            }
        }
        return initial
    }

    init(_ gate: Gate, axes: [Domain], size: CGSize, quadrant: Int? = nil) {
        quadrantLabel = gate.cuts != nil
        let a = axes[0], b = axes[1], w = size.width, h = size.height
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x:w*a.fraction(x), y:h*(1-b.fraction(y)))
        }
        var line = Path(), tag = CGPoint.zero
        if let u = gate.bounds, u.count == 2 {
            let rect: CGRect
            if gate.kind == "rangeX" {
                rect = CGRect(x:w*a.fraction(u[0]),y:0,width:w*(u[1]-u[0])/(a.high-a.low),height:h)
            } else {
                rect = CGRect(x:0,y:h*(1-b.fraction(u[1])),width:w,height:h*(u[1]-u[0])/(b.high-b.low))
            }
            line.addRect(rect); tag = rect.origin
        } else if let u = gate.bounds, u.count == 4 {
            tag = point(u[0],u[3])
            let end = point(u[1],u[2])
            let box = CGRect(x:tag.x,y:tag.y,width:end.x-tag.x,height:end.y-tag.y)
            if gate.kind == "ellipse" { line.addEllipse(in:box) }
            else { line.addRect(box) }
        } else if let vertices = gate.vertices, let first = vertices.first {
            tag = point(first[0],first[1])
            line.move(to:tag)
            for v in vertices.dropFirst() { line.addLine(to:point(v[0],v[1])) }
            line.closeSubpath()
        } else if let c = gate.cuts, c.count == 2 {
            let p = point(c[0],c[1])
            line.move(to:CGPoint(x:p.x,y:0)); line.addLine(to:CGPoint(x:p.x,y:h))
            line.move(to:CGPoint(x:0,y:p.y)); line.addLine(to:CGPoint(x:w,y:p.y))
            let q = quadrant ?? (["Q1","Q2","Q3","Q4"].firstIndex(of:gate.region ?? "") ?? 1)
            let right = q == 1 || q == 2, top = q < 2
            let rect = CGRect(x:right ? p.x : 0, y:top ? 0 : p.y,
                              width:right ? w-p.x : p.x, height:top ? p.y : h-p.y)
            let clipped = rect.intersection(CGRect(origin:.zero,size:size))
            area = clipped.isNull ? Path() : Path(clipped)
            anchor = CGPoint(x:right ? p.x+3 : 3, y:top ? 3 : p.y+3)
            path = line
            return
        }
        anchor = tag
        path = line
        area = line
    }
}
